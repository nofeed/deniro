defmodule Deniro.Properties.PagingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Deniro.Generators

  alias Deniro.{Error, ModelServer, Server}

  defp stream(options), do: Deniro.stream_objects(Server.client(), "c", options)
  defp keys(pages), do: for(page <- pages, object <- page.objects, do: ModelServer.key(object))
  defp keys_of(objects), do: Enum.map(objects, &ModelServer.key/1)

  property "a stream returns every object once, also those added while it runs" do
    check all(
            objects <- objects(),
            additions <- additions(objects),
            page_size <- integer(1..6),
            limit <- one_of([constant(nil), integer(1..6)]),
            style <- member_of([:next, :added_after])
          ) do
      ModelServer.start(objects, page_size: page_size, style: style, additions: additions)
      filter = ModelServer.filter([])
      pages = Enum.to_list(stream(limit: limit))
      got = keys(pages)

      assert got == Enum.uniq(got)

      assert MapSet.subset?(
               MapSet.new(got),
               MapSet.new(keys_of(ModelServer.select(ModelServer.objects(), filter)))
             )

      lost = keys_of(ModelServer.select(objects, filter)) -- got

      case style do
        :next ->
          assert lost == []

        # Objects added at the instant that ends a page, which did not fit in it.
        :added_after ->
          lasts = MapSet.new(pages, & &1.date_added_last)

          for object <- ModelServer.select(objects, filter), ModelServer.key(object) in lost do
            assert ModelServer.date(object.date_added) in lasts
          end
      end
    end
  end

  property "resuming from the cursor of any page loses nothing, and repeats only that instant" do
    check all(
            ties <- boolean(),
            style <- member_of(if ties, do: [:next], else: [:next, :added_after]),
            objects <- objects(ties: ties),
            additions <- additions(objects, versions: true),
            page_size <- integer(1..6),
            stop_after <- integer(1..6)
          ) do
      options = [match: [version: :all]]
      ModelServer.start(objects, page_size: page_size, style: style)
      before = options |> stream() |> Enum.take(stop_after)
      cursor = before |> Enum.map(&Deniro.cursor/1) |> Enum.reject(&is_nil/1) |> List.last()

      additions |> Map.values() |> List.flatten() |> ModelServer.add()
      resumed = stream([added_after: cursor] ++ options) |> Enum.to_list()

      ModelServer.start(ModelServer.objects(), page_size: page_size, style: style)
      whole = options |> stream() |> Enum.to_list() |> keys()

      assert MapSet.new(keys(before) ++ keys(resumed)) == MapSet.new(whole)

      # Only objects added at the instant of the cursor's page come again.
      read = keys(before) ++ keys(resumed)

      dates =
        Map.new(ModelServer.objects(), &{ModelServer.key(&1), ModelServer.date(&1.date_added)})

      for key <- read -- Enum.uniq(read) do
        assert dates[key] == DateTime.add(cursor, 1, :microsecond)
      end
    end
  end

  property "the filters select what the model selects" do
    check all objects <- objects(),
              options <- filters(objects),
              style <- member_of([:next, :added_after]) do
      ModelServer.start(objects, page_size: 100, style: style)
      expected = objects |> ModelServer.select(ModelServer.filter(options)) |> keys_of()
      assert options |> stream() |> Enum.to_list() |> keys() == expected
    end
  end

  property "a server that repeats a page, or sends empty pages, ends in :pagination_loop" do
    check all fresh <- integer(0..4),
              kind <- member_of([:next, :added_after, :empty]),
              stuck <- integer(0..fresh) do
      Req.Test.stub(Server, fn conn ->
        {body, headers} = loop_page(kind, page_number(Server.query(conn)), fresh, stuck)
        Server.respond(conn, 200, body, headers)
      end)

      error = assert_raise Error, fn -> stream([]) |> Stream.take(1000) |> Stream.run() end
      assert error.reason == :pagination_loop
    end
  end

  # Page n is dated n microseconds after the base, so `added_after` also gives the next.
  defp page_number(%{"next" => next}), do: String.to_integer(next)

  defp page_number(%{"added_after" => date}) do
    {:ok, date, 0} = DateTime.from_iso8601(date)
    DateTime.diff(date, ModelServer.base(), :microsecond) + 1
  end

  defp page_number(_query), do: 0

  defp loop_page(:empty, number, _fresh, _stuck),
    do: {%{objects: [], more: true, next: "#{number + 1}"}, []}

  # Pages count up until `fresh`, then page `stuck` comes again, with its `next` or date.
  defp loop_page(kind, number, fresh, stuck) do
    number = if number > fresh, do: stuck, else: number
    next = if number == fresh, do: stuck, else: number + 1
    page = %{objects: [%{id: "o--#{number}"}], more: true}

    case kind do
      :next ->
        {Map.put(page, :next, "#{next}"), []}

      :added_after ->
        {page, [{"x-taxii-date-added-last", Deniro.Timestamp.format(ModelServer.date(number))}]}
    end
  end
end
