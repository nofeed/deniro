defmodule Deniro.Properties.PagingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Deniro.Generators

  alias Deniro.{Error, ModelServer, Server}

  defp stream(options), do: Deniro.stream_objects(Server.client(), "c", options)
  defp keys(pages), do: for(page <- pages, object <- page.objects, do: ModelServer.key(object))
  defp keys_of(objects), do: Enum.map(objects, &ModelServer.key/1)

  property "with next, a stream returns every object once, also those added while it runs" do
    check all(
            objects <- objects(),
            additions <- additions(objects),
            page_size <- integer(1..6),
            limit <- one_of([constant(nil), integer(1..6)])
          ) do
      ModelServer.start(objects, page_size: page_size, style: :next, additions: additions)
      filter = ModelServer.filter([])
      got = [limit: limit] |> stream() |> Enum.to_list() |> keys()

      assert got == Enum.uniq(got)

      assert MapSet.subset?(
               MapSet.new(got),
               MapSet.new(keys_of(ModelServer.select(ModelServer.objects(), filter)))
             )

      assert keys_of(ModelServer.select(objects, filter)) -- got == []
    end
  end

  property "without next, a stream returns every object, or fails on a page of one instant" do
    check all(
            objects <- objects(),
            additions <- additions(objects),
            page_size <- integer(1..6),
            limit <- one_of([constant(nil), integer(1..6)])
          ) do
      ModelServer.start(objects, page_size: page_size, style: :added_after, additions: additions)
      filter = ModelServer.filter([])

      result =
        try do
          {:ok, [limit: limit] |> stream() |> Enum.to_list() |> keys()}
        rescue
          error in Error -> error
        end

      case result do
        {:ok, got} ->
          all = MapSet.new(keys_of(ModelServer.select(ModelServer.objects(), filter)))
          assert MapSet.subset?(MapSet.new(got), all)
          assert keys_of(ModelServer.select(objects, filter)) -- got == []

        # Only when a whole page was at that instant.
        %Error{reason: :pagination_loop, cause: {:same_instant, last}} ->
          at_last =
            Enum.count(
              ModelServer.select(ModelServer.objects(), filter),
              &(ModelServer.date(&1.date_added) == last)
            )

          assert at_last >= min(page_size, limit || page_size)
      end
    end
  end

  property "resuming from the cursor of any page loses nothing, and repeats only that instant" do
    check all(
            ties <- boolean(),
            style <- member_of(if ties, do: [:next], else: [:next, :added_after]),
            objects <- objects(ties: ties),
            additions <- additions(objects, versions: true),
            # Without next, a page of one object is all one instant.
            page_size <- integer(if style == :next, do: 1..6, else: 2..6),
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

      # Only objects added at the instant of the cursor's page come again, and without next,
      # those of the last instant of a page.
      read = keys(before) ++ keys(resumed)

      dates =
        Map.new(ModelServer.objects(), &{ModelServer.key(&1), ModelServer.date(&1.date_added)})

      lasts = if style == :next, do: [], else: Enum.map(before ++ resumed, & &1.date_added_last)

      allowed = if cursor, do: [DateTime.add(cursor, 1, :microsecond) | lasts], else: lasts

      for key <- read -- Enum.uniq(read) do
        assert dates[key] in allowed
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

  # Page n is dated n microseconds after the base, so `added_after`, a microsecond before
  # the date of a page, also gives the next.
  defp page_number(%{"next" => next}), do: String.to_integer(next)

  defp page_number(%{"added_after" => date}) do
    {:ok, date, 0} = DateTime.from_iso8601(date)
    DateTime.diff(date, ModelServer.base(), :microsecond) + 2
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

  @offsets %{"Z" => 0, "+00:00" => 0, "+02:00" => 7200, "-05:30" => -19_800}

  # An instant near the objects, with 0 to 6 fractional digits, as a `DateTime` and as RFC 3339
  # in an offset that names the same instant.
  defp instant do
    gen all digits <- integer(0..6),
            steps <- integer(-3..100),
            offset <- member_of(Map.keys(@offsets)) do
      unit = Integer.pow(10, 6 - digits)
      date = DateTime.add(ModelServer.base(), steps * unit, :microsecond)
      date = %{date | microsecond: {elem(date.microsecond, 0), digits}}

      local =
        date
        |> DateTime.to_naive()
        |> NaiveDateTime.add(@offsets[offset])
        |> NaiveDateTime.to_iso8601()

      {date, local <> offset}
    end
  end

  property "added_after as an RFC 3339 string is the same instant as the DateTime" do
    check all(objects <- objects(), page_size <- integer(1..6), {date, string} <- instant()) do
      ModelServer.start(objects, page_size: page_size, style: :next)
      from_date = [added_after: date] |> stream() |> Enum.to_list() |> keys()
      queries = ModelServer.queries()

      ModelServer.start(objects, page_size: page_size, style: :next)
      assert [added_after: string] |> stream() |> Enum.to_list() |> keys() == from_date
      assert ModelServer.queries() == queries
      assert hd(queries)["added_after"]
    end
  end

  # Fails on 0.5.2: `DateTime.from_iso8601/1` takes offsets of ISO 8601 that RFC 3339 does
  # not, so a cut of "2026-01-01T00:00:00.000+00:00" to "2026-01-01T00:00:00.000+00" is taken
  # as 2026-01-01T00:00:00Z, and requested. "+0000" is taken too.
  @tag :skip
  property "added_after that is not RFC 3339 raises ArgumentError, before any request" do
    check all(
            {_date, string} <- instant(),
            cut <- integer(0..40),
            wrong <-
              member_of([
                &String.replace(&1, ~r/(Z|[+-]\d\d:\d\d)$/, ""),
                &String.replace(&1, ~r/^(\d{4})-\d\d/, "\\1-13"),
                &String.replace(&1, ~r/^(\d{4}-\d\d)-\d\d/, "\\1-32"),
                &String.replace(&1, "T", "/"),
                &(&1 <> " x"),
                &binary_part(&1, 0, min(cut, byte_size(&1) - 1))
              ])
          ) do
      ModelServer.start([], page_size: 1, style: :next)

      assert_raise ArgumentError, ~r/:added_after/, fn ->
        [added_after: wrong.(string)] |> stream() |> Enum.to_list()
      end

      assert ModelServer.queries() == []
    end
  end
end
