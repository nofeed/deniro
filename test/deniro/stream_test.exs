defmodule Deniro.StreamTest do
  use ExUnit.Case, async: true

  import Deniro.Server, only: [client: 0, query: 1, respond: 3, respond: 4]

  alias Deniro.{Envelope, Error, Manifest, Server}

  # Answers each request with what `fun` returns for its query, and reports the query.
  defp stub(fun) do
    test = self()

    Req.Test.stub(Server, fn conn ->
      query = query(conn)
      send(test, {:query, query})

      case fun.(query) do
        {body, headers} -> respond(conn, 200, body, headers)
        status when is_integer(status) -> respond(conn, status, "{}")
      end
    end)
  end

  defp page(ids, fields), do: Map.merge(%{objects: Enum.map(ids, &%{id: &1})}, Map.new(fields))
  defp last(date), do: [{"x-taxii-date-added-last", date}]
  defp ids(pages), do: for(page <- pages, object <- page.objects, do: object["id"])

  # Consumes a stream that raises, returning the ids before that and the error.
  defp consume(stream) do
    test = self()
    ref = make_ref()

    error =
      assert_raise Error, fn ->
        Enum.each(stream, &send(test, {ref, ids([&1])}))
      end

    {received(ref), error.reason}
  end

  defp received(ref) do
    receive do
      {^ref, ids} -> ids ++ received(ref)
    after
      0 -> []
    end
  end

  test "follows next with the same filters" do
    stub(fn
      %{"next" => "2"} -> {page(["c"], more: false, next: "ignored"), []}
      %{"next" => "1"} -> {page(["b"], more: true, next: "2"), []}
      _ -> {page(["a"], more: true, next: "1"), last("2026-01-01T00:00:00.000000Z")}
    end)

    options = [added_after: ~U[2025-01-01 00:00:00Z], limit: 1, match: [type: "indicator"]]
    pages = client() |> Deniro.stream_objects("c", options) |> Enum.to_list()

    assert [%Envelope{date_added_last: ~U[2026-01-01 00:00:00.000000Z]}, _, _] = pages
    assert ids(pages) == ["a", "b", "c"]

    filters = %{
      "added_after" => "2025-01-01T00:00:00.000000Z",
      "limit" => "1",
      "match[type]" => "indicator"
    }

    for expected <- [filters, Map.put(filters, "next", "1"), Map.put(filters, "next", "2")] do
      assert_received {:query, ^expected}
    end
  end

  test "stops fetching when the caller stops" do
    stub(fn query -> {page([query["next"]], more: true, next: "#{query["next"]}x"), []} end)

    stream = Deniro.stream_objects(client(), "c")
    refute_received {:query, _}
    assert [%Envelope{}, %Envelope{}] = stream |> Stream.take(2) |> Enum.to_list()
    assert_received {:query, _}
    assert_received {:query, _}
    refute_received {:query, _}
  end

  test "continues with added_after without next, or with an empty one" do
    stub(fn
      %{"added_after" => "2026-01-02T00:00:00.000000Z"} = query ->
        refute is_map_key(query, "next")
        {page(["c"], []), []}

      %{"added_after" => "2026-01-01T00:00:00.000000Z"} ->
        {page(["b"], more: true, next: ""), last("2026-01-02T00:00:00.000000Z")}

      %{"next" => "start", "limit" => "1"} ->
        {page(["a"], more: true), last("2026-01-01T00:00:00.000000Z")}
    end)

    stream = Deniro.stream_objects(client(), "c", next: "start", limit: 1)
    assert stream |> Enum.to_list() |> ids() == ["a", "b", "c"]
  end

  test "accepts a server that uses the same next for every page" do
    pages = :counters.new(1, [])

    stub(fn _query ->
      :counters.add(pages, 1, 1)
      number = :counters.get(pages, 1)
      {page([number], more: number < 3, next: "same"), []}
    end)

    assert client() |> Deniro.stream_objects("c") |> Enum.to_list() |> ids() == [1, 2, 3]
  end

  test "compares pages as received, not as decoded" do
    pages = :counters.new(1, [])

    stub(fn _query ->
      :counters.add(pages, 1, 1)
      number = :counters.get(pages, 1)
      {page([number], more: number < 3, next: "same"), []}
    end)

    stream = Deniro.stream_objects(client(), "c", decoder: fn _object -> {:ok, :same} end)
    assert Enum.flat_map(stream, & &1.objects) == [:same, :same, :same]

    stub(fn _query -> {page(["a"], more: true, next: "same"), []} end)
    stream = Deniro.stream_objects(client(), "c", decoder: fn _object -> {:ok, make_ref()} end)
    assert_raise Error, ~r/same page twice/, fn -> stream |> Stream.take(5) |> Stream.run() end
  end

  test "raises when a page comes twice, after the pages before it" do
    stub(fn _ignored -> {page(["a"], more: true, next: "1"), []} end)
    assert client() |> Deniro.stream_objects("c") |> consume() == {["a"], :pagination_loop}

    stub(fn _ignored -> {page(["a"], more: true), last("2026-01-01T00:00:00.000000Z")} end)
    assert client() |> Deniro.stream_objects("c") |> consume() == {["a"], :pagination_loop}
  end

  test "raises when pages repeat in a longer loop" do
    stub(fn
      %{"next" => "b"} -> {page(["b"], more: true, next: "a"), []}
      _ -> {page(["a"], more: true, next: "b"), []}
    end)

    assert client() |> Deniro.stream_objects("c") |> consume() == {["a", "b"], :pagination_loop}
  end

  describe "streams that would not end stop" do
    # Pages count up, so that none repeats.
    defp endless(fun) do
      counter = :counters.new(1, [])

      stub(fn _query ->
        :counters.add(counter, 1, 1)
        fun.(:counters.get(counter, 1))
      end)
    end

    defp pages(options \\ []),
      do: client() |> Deniro.stream_objects("c", options) |> Stream.take(50)

    test "after 10 pages in a row without objects" do
      endless(&{page([], more: true, next: "#{&1}"), []})
      assert_raise Error, ~r/10 pages in a row without objects/, fn -> Stream.run(pages()) end

      # The last page, or one with an object, ends the row.
      endless(&{page([], more: &1 < 11, next: "#{&1}"), []})
      assert consume(pages()) == {[], :pagination_loop}
      endless(&{page([], more: &1 < 10, next: "#{&1}"), []})
      assert Enum.count(pages()) == 10
      endless(&{page(if(&1 == 9, do: ["a"], else: []), more: &1 < 19, next: "#{&1}"), []})
      assert Enum.count(pages()) == 19
    end

    test "but not for pages that only differ in their dates" do
      endless(&{page([], more: true), last("2026-01-01T00:00:0#{&1}Z")})
      assert pages() |> Enum.take(5) |> length() == 5
    end

    test "when the date goes back, or stays the same with other objects" do
      endless(&{page([&1], more: true), last("2026-01-01T00:00:0#{9 - &1}Z")})
      assert consume(pages()) == {[1, 2], :pagination_loop}
      assert_raise Error, ~r/not later/, fn -> Stream.run(pages()) end

      endless(&{page([&1], more: true), last("2026-01-01T00:00:00Z")})
      assert consume(pages()) == {[1, 2], :pagination_loop}
    end

    test "when the first date is not later than the caller's" do
      for added_after <- ["2026-01-01T01:00:00+01:00", ~U[2026-01-01 00:00:00Z]] do
        endless(&{page([&1], more: true), last("2026-01-01T00:00:00Z")})
        assert consume(pages(added_after: added_after)) == {[1], :pagination_loop}
      end
    end
  end

  test "raises when there is no way to continue, after the last page" do
    stub(fn _query -> {page(["a"], more: true), []} end)
    stream = Deniro.stream_objects(client(), "c")
    assert consume(stream) == {["a"], :missing_cursor}

    assert_raise Error, ~r/neither `next` nor/, fn -> Stream.run(stream) end
  end

  test "raises when a request fails, after the pages before it" do
    stub(fn
      %{"next" => "1"} -> 404
      _ -> {page(["a"], more: true, next: "1"), []}
    end)

    assert client() |> Deniro.stream_objects("c") |> consume() == {["a"], :not_found}
  end

  test "streams manifests in the same way" do
    record = fn id -> %{id: id, version: "1", date_added: "2026-01-01T00:00:00Z"} end

    stub(fn
      %{"next" => "1"} -> {%{objects: [record.("b")]}, []}
      _ -> {%{objects: [record.("a")], more: true, next: "1"}, []}
    end)

    assert [%Manifest{objects: [%{id: "a"}]}, %Manifest{objects: [%{id: "b"}]}] =
             client() |> Deniro.stream_manifest("c") |> Enum.to_list()
  end
end
