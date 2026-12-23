defmodule Deniro.ModelServer do
  @moduledoc """
  A collection in memory, served through the `Req.Test` stub of `Deniro.Server`, for
  properties. Its state is in the test's process, where `Req.Test` runs the stub.

  An object is `%{id:, type:, modified:, spec_version:, date_added:}`, where `modified` is
  a `DateTime` and `date_added` is in microseconds after `base/0`. Its optional `fields` are
  sent too, such as those that make it valid STIX.

  Options of `start/2`:

    * `:page_size` - the most objects of a page, whatever the `limit`
    * `:style` - `:next`, to page with `next` tokens, or `:added_after`, to send `more`
      without `next`, as some servers do
    * `:additions` - a map from a request number (1, 2, …) to the objects to add after it
  """

  alias Deniro.Server

  @base ~U[2026-01-01 00:00:00.000000Z]

  def base, do: @base

  def start(objects, options) do
    state = %{
      objects: objects,
      page_size: Keyword.fetch!(options, :page_size),
      style: Keyword.fetch!(options, :style),
      additions: Keyword.get(options, :additions, %{}),
      queries: []
    }

    Process.put(__MODULE__, state)
    Req.Test.stub(Server, &handle/1)
  end

  @doc "The query strings of the requests so far, as maps, oldest first."
  def queries, do: Enum.reverse(Process.get(__MODULE__).queries)

  @doc "The objects now in the collection."
  def objects, do: Process.get(__MODULE__).objects

  @doc "Adds objects, as another client would."
  def add(objects),
    do: Process.put(__MODULE__, Map.update!(Process.get(__MODULE__), :objects, &(&1 ++ objects)))

  @doc "What identifies an object: its id and version."
  def key(%{id: id, modified: modified}), do: {id, DateTime.to_iso8601(modified)}
  def key(%{"id" => id, "modified" => modified}), do: {id, modified}

  def date(date_added), do: DateTime.add(@base, date_added, :microsecond)

  @doc """
  The objects that a filter selects, oldest first. Versions are chosen among all those of
  an object, then the other fields filter them.
  """
  def select(objects, filter) do
    versions = select_versions(objects, filter.versions)

    objects
    |> Enum.filter(fn object ->
      object in versions and
        within?(object.type, filter.types) and within?(object.id, filter.ids) and
        within?(object.spec_version, filter.spec_versions) and
        (filter.added_after == nil or
           DateTime.after?(date(object.date_added), filter.added_after))
    end)
    |> Enum.sort_by(& &1.date_added)
  end

  defp within?(_value, nil), do: true
  defp within?(value, values), do: value in values

  defp select_versions(objects, terms) do
    objects
    |> Enum.group_by(& &1.id)
    |> Enum.flat_map(fn {_id, versions} ->
      Enum.flat_map(terms, fn
        :all -> versions
        :first -> [Enum.min_by(versions, & &1.modified, DateTime)]
        :last -> [Enum.max_by(versions, & &1.modified, DateTime)]
        %DateTime{} = at -> Enum.filter(versions, &(DateTime.compare(&1.modified, at) == :eq))
      end)
    end)
  end

  @doc "The filter of the options of `Deniro.stream_objects/3`."
  def filter(options) do
    match = Keyword.get(options, :match, [])

    %{
      added_after: options[:added_after] && datetime(options[:added_after]),
      types: wrap(match[:type]),
      ids: wrap(match[:id]),
      spec_versions: wrap(match[:spec_version]),
      versions: match |> Keyword.get(:version, :last) |> List.wrap() |> Enum.map(&version_term/1)
    }
  end

  defp wrap(nil), do: nil
  defp wrap(values), do: List.wrap(values)

  defp version_term(term) when term in [:first, :last, :all], do: term
  defp version_term(term), do: datetime(term)

  defp datetime(%DateTime{} = datetime), do: datetime

  defp datetime(string) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(string)
    datetime
  end

  # The filter of a query string, read as a server would.
  defp query_filter(query) do
    split = fn name -> if value = query[name], do: String.split(value, ",") end

    %{
      added_after: query["added_after"] && datetime(query["added_after"]),
      types: split.("match[type]"),
      ids: split.("match[id]"),
      spec_versions: split.("match[spec_version]"),
      versions:
        Enum.map(split.("match[version]") || ["last"], fn
          term when term in ["first", "last", "all"] -> String.to_existing_atom(term)
          term -> datetime(term)
        end)
    }
  end

  defp handle(conn) do
    state = Process.get(__MODULE__)
    query = Server.query(conn)
    selected = select(state.objects, query_filter(query))
    limit = query["limit"]
    size = if limit, do: min(state.page_size, String.to_integer(limit)), else: state.page_size
    offset = if state.style == :next, do: String.to_integer(query["next"] || "0"), else: 0
    page = Enum.slice(selected, offset, size)
    more = offset + length(page) < length(selected)
    requests = length(state.queries) + 1

    additions = Map.get(state.additions, requests, [])

    Process.put(__MODULE__, %{
      state
      | objects: state.objects ++ additions,
        queries: [query | state.queries]
    })

    body = %{
      objects: Enum.map(page, &json/1),
      more: more,
      next: if(more and state.style == :next, do: Integer.to_string(offset + length(page)))
    }

    Server.respond(conn, 200, body, date_headers(page))
  end

  defp date_headers([]), do: []

  defp date_headers(page) do
    [
      {"x-taxii-date-added-first", page |> hd() |> header_date()},
      {"x-taxii-date-added-last", page |> List.last() |> header_date()}
    ]
  end

  defp header_date(object), do: object.date_added |> date() |> Deniro.Timestamp.format()

  defp json(object) do
    Map.merge(Map.get(object, :fields, %{}), %{
      "type" => object.type,
      "id" => object.id,
      "modified" => DateTime.to_iso8601(object.modified),
      "spec_version" => object.spec_version
    })
  end
end
