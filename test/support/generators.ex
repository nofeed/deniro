defmodule Deniro.Generators do
  @moduledoc "`StreamData` generators for properties."

  use ExUnitProperties

  alias Deniro.ModelServer

  @types ~w(indicator malware tool)
  @modified ~U[2025-06-01 00:00:00.000Z]

  @doc """
  The objects of a collection: a few ids, each with one or more versions, in the order they
  were added. Several can be added at the same instant, unless `ties: false`.
  """
  def objects(options \\ []) do
    smallest_gap = if Keyword.get(options, :ties, true), do: 0, else: 1

    gen all versions <- list_of(version(), max_length: 25),
            gaps <- list_of(integer(smallest_gap..3), length: length(versions)) do
      dates = gaps |> Enum.scan(&(&1 + &2)) |> Enum.map(&(&1 + 1))

      versions
      |> Enum.zip_with(dates, &%{&1 | date_added: &2})
      |> Enum.uniq_by(&ModelServer.key/1)
    end
  end

  @doc """
  Like `objects/0`, with ids that are UUIDs and the other fields of their type, so that they
  are valid STIX 2.1, or with one of those fields left out, or with `spec_version` 2.0.
  """
  def stix_objects do
    gen all objects <- objects(),
            missing <-
              list_of(member_of([nil, "created", "name", "pattern"]), length: length(objects)) do
      Enum.zip_with(objects, missing, fn object, missing ->
        [type, number] = String.split(object.id, "--")
        fields = Map.delete(stix_fields(type), missing)
        id = "#{type}--00000000-0000-4000-8000-00000000000#{number}"
        object |> Map.put(:id, id) |> Map.put(:fields, fields)
      end)
    end
  end

  defp stix_fields(type) do
    fields = %{"created" => DateTime.to_iso8601(@modified), "name" => "#{type} 1"}

    case type do
      "indicator" ->
        Map.merge(fields, %{
          "pattern" => "[ipv4-addr:value = '198.51.100.3']",
          "pattern_type" => "stix",
          "valid_from" => "2025-01-01T00:00:00Z"
        })

      "malware" ->
        Map.put(fields, "is_family", false)

      "tool" ->
        fields
    end
  end

  defp version do
    gen all type <- member_of(@types),
            number <- integer(1..4),
            second <- integer(0..5),
            spec_version <- member_of(["2.1", "2.0"]) do
      %{
        id: "#{type}--#{number}",
        type: type,
        modified: DateTime.add(@modified, second, :second),
        spec_version: spec_version,
        date_added: 0
      }
    end
  end

  @doc """
  Objects to add after some requests, as a map from the request number to the objects. They
  are new objects, or with `versions: true` also new versions, added after all the others.
  """
  def additions(objects, options \\ []) do
    existing = if Keyword.get(options, :versions, false), do: objects, else: []
    last = objects |> Enum.map(& &1.date_added) |> Enum.max(fn -> 0 end)

    gen all requests <- list_of(integer(1..6), max_length: 4),
            bases <- list_of(member_of([nil | existing]), length: length(requests)) do
      requests
      |> Enum.zip(bases)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.with_index(1)
      |> Enum.group_by(fn {{request, _base}, _index} -> request end, fn {{_request, base}, index} ->
        added(base, index, last + index)
      end)
    end
  end

  # A new object, or a new version of `base`.
  defp added(nil, index, date) do
    %{
      id: "tool--added-#{index}",
      type: "tool",
      modified: @modified,
      spec_version: "2.1",
      date_added: date
    }
  end

  defp added(base, index, date),
    do: %{base | modified: DateTime.add(base.modified, index, :day), date_added: date}

  @doc "The filters of `Deniro.stream_objects/3`, with values from the objects or not."
  def filters(objects) do
    ids = objects |> Enum.map(& &1.id) |> Enum.uniq()
    modified = objects |> Enum.map(& &1.modified) |> Enum.uniq()
    dates = objects |> Enum.map(&ModelServer.date(&1.date_added)) |> Enum.uniq()

    gen all type <- optional(alternatives(member_of(["campaign" | @types]))),
            id <- optional(alternatives(member_of(["tool--9" | ids]))),
            version <- optional(alternatives(version_term(modified))),
            spec_version <- optional(alternatives(member_of(["2.1", "2.0"]))),
            added_after <- optional(added_after(dates)) do
      match =
        for {name, value} <- [type: type, id: id, version: version, spec_version: spec_version],
            value != nil,
            do: {name, value}

      [match: match, added_after: added_after]
    end
  end

  defp optional(generator), do: one_of([constant(nil), generator])

  # One value, or a list of alternatives.
  defp alternatives(generator),
    do: one_of([generator, list_of(generator, min_length: 1, max_length: 3)])

  # A `modified` as a `DateTime` or a string, or a keyword.
  defp version_term([]), do: member_of([:first, :last, :all])

  defp version_term(modified) do
    one_of([
      member_of([:first, :last, :all]),
      member_of(modified),
      map(member_of(modified), &DateTime.to_iso8601/1)
    ])
  end

  # A `DateTime` or a string, at the instant of an object or not.
  defp added_after(dates) do
    gen all date <-
              one_of([
                map(integer(-1..80), &ModelServer.date/1),
                member_of([ModelServer.base() | dates])
              ]),
            string? <- boolean() do
      if string?, do: DateTime.to_iso8601(date), else: date
    end
  end
end
