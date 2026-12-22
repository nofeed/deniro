defmodule Deniro.WriteTest do
  use ExUnit.Case, async: true

  alias Deniro.{Collection, Error, FakeClock, Retry, Server, Status}

  @status "4.3-status" |> Server.example() |> JSON.decode!()
  @pending %{@status | "status" => "pending"}
  @complete %{@status | "status" => "complete", "pending_count" => 0}
  @objects_path "/api1/collections/c/objects/"

  # Answers the requests in turn, and reports each one.
  defp answer(responses) do
    test = self()
    counter = :counters.new(1, [])

    Req.Test.stub(Server, fn conn ->
      :counters.add(counter, 1, 1)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      content_type = conn |> Plug.Conn.get_req_header("content-type") |> List.first()

      send(
        test,
        {:request, conn.method, conn.request_path, Server.query(conn), content_type, body}
      )

      case Enum.at(responses, :counters.get(counter, 1) - 1, List.last(responses)) do
        {status, body} -> Server.respond(conn, status, body)
        {status, body, headers} -> Server.respond(conn, status, body, headers)
        fun -> fun.(conn)
      end
    end)
  end

  defp client(options \\ []), do: Server.client([req_options: [retry_delay: 0]] ++ options)

  defp object(index, size \\ 0),
    do: %{"type" => "x-thing", "id" => "x-thing--#{index}", "pad" => String.duplicate("a", size)}

  defp envelope_size(objects), do: byte_size(JSON.encode!(%{objects: objects}))

  defp sent_envelopes do
    receive do
      {:request, "POST", @objects_path, _query, _type, body} ->
        [JSON.decode!(body)["objects"] | sent_envelopes()]
    after
      0 -> []
    end
  end

  describe "add_objects/4" do
    test "posts an envelope of TAXII content and returns its status" do
      answer([{202, @status}])
      objects = [object(1), object(2)]

      assert {:ok, [%Status{id: "2d086da7-4bdc-4f91-900e-d77486753710"}]} =
               Deniro.add_objects(client(), "c", objects, max_content_length: 10_000)

      assert_received {:request, "POST", @objects_path, %{}, type, body}
      assert type == "application/taxii+json;version=2.1"
      assert JSON.decode!(body) == %{"objects" => objects}
      refute_received {:request, _, _, _, _, _}
    end

    test "splits the objects into envelopes of at most max_content_length, in order" do
      objects = for index <- 1..7, do: object(index, index * 10)

      # Exactly the size of an envelope of the first three, so they are the first.
      limit = envelope_size(Enum.take(objects, 3))
      answer([{202, @status}])

      assert {:ok, statuses} =
               Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      envelopes = sent_envelopes()
      assert length(statuses) == length(envelopes)
      assert hd(envelopes) == Enum.take(objects, 3)
      assert Enum.concat(envelopes) == objects
      assert Enum.all?(envelopes, &(envelope_size(&1) <= limit))
      assert length(envelopes) == 4
    end

    test "uses the max_content_length of the API root if it is not given" do
      for limit <- [envelope_size([object(1)]), "#{envelope_size([object(1)])}"] do
        api_root = %{title: "A", versions: [], max_content_length: limit}
        answer([{200, api_root}, {202, @status}])

        assert {:ok, [_, _]} = Deniro.add_objects(client(), "c", [object(1), object(2)])
        assert_received {:request, "GET", "/api1/", _, _, _}
        assert [[_], [_]] = sent_envelopes()
      end
    end

    test "an API root without a usable max_content_length is an error" do
      for limit <- ["10 MB", 0, nil] do
        answer([{200, %{title: "A", versions: [], max_content_length: limit}}])

        assert {:error, %Error{reason: :invalid_response}} =
                 Deniro.add_objects(client(), "c", [object(1)])
      end

      refute_received {:request, "POST", _, _, _, _}
    end

    test "an object too large on its own sends nothing" do
      answer([{202, @status}])
      objects = [object(1), object(2, 100), object(3)]
      limit = envelope_size([object(2, 100)]) - 1

      assert {:error, %Error{reason: :request_too_large, status: nil, cause: %{id: "x-thing--2"}}} =
               error = Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      assert Exception.message(elem(error, 1)) =~ "x-thing--2"
      refute_received {:request, _, _, _, _, _}
    end

    test "an object too large on its own is the first one, with its index" do
      objects = [object(1), object(2, 100), object(3, 100), object(2, 100)]
      limit = envelope_size([object(2, 100)]) - 1

      assert {:error, %Error{cause: %{id: "x-thing--2", index: 1}}} =
               Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      # Without an id, the index tells which one it is.
      objects = [object(1), Map.delete(object(2, 200), "id")]

      assert {:error, %Error{cause: %{id: nil, index: 1}}} =
               Deniro.add_objects(client(), "c", objects, max_content_length: limit)
    end

    test "the message of an object too large names no source of the limit" do
      objects = [object(1, 100)]
      limit = envelope_size(objects) - 1

      {:error, error} = Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      assert Exception.message(error) ==
               ~s(the object "x-thing--1" is larger than max_content_length)
    end

    test "a failed first envelope gives its own error, and the rest are not sent" do
      answer([{500, %{title: "Broken"}}])
      objects = [object(1), object(2)]
      limit = envelope_size([object(1)])

      assert {:error, %Error{reason: :server_error, title: "Broken"}} =
               Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      assert [[_]] = sent_envelopes()
    end

    test "a later failure is a partial write, with what was added and what was not sent" do
      answer([{202, @status}, {422, %{title: "Invalid"}}])
      objects = for index <- 1..6, do: object(index)
      limit = envelope_size([object(1), object(2)])

      assert {:error, %Error{reason: :partial_write, cause: cause} = error} =
               Deniro.add_objects(client(), "c", objects, max_content_length: limit)

      # Two objects in each envelope: two added, two refused, two not sent.
      assert %{statuses: [%Status{}], unsent: 2, error: %Error{reason: :unprocessable}} = cause
      assert Exception.message(error) =~ "an envelope failed after 1 were added: unprocessable"
      assert [[_, _], [_, _]] = sent_envelopes()
    end

    test "the server's refusals" do
      for {status, reason} <- [{403, :not_writable}, {413, :request_too_large}] do
        answer([{status, %{}}])

        assert {:error, %Error{reason: ^reason, status: ^status}} =
                 Deniro.add_objects(client(), "c", [object(1)], max_content_length: 1000)
      end
    end

    test "a collection that cannot be written is refused without a request" do
      answer([{202, @status}])
      collection = %Collection{id: "c", title: "C", can_read: true, can_write: false}

      assert {:error, %Error{reason: :not_writable, status: nil} = error} =
               Deniro.add_objects(client(), collection, [object(1)], max_content_length: 1000)

      assert Exception.message(error) =~ "can_write is false"
      refute_received {:request, _, _, _, _, _}

      assert {:ok, [_]} =
               Deniro.add_objects(client(), %{collection | can_write: true}, [object(1)],
                 max_content_length: 1000
               )

      assert_received {:request, "POST", @objects_path, _, _, _}
    end

    test "no objects, no request" do
      answer([{202, @status}])
      assert Deniro.add_objects(client(), "c", [], max_content_length: 1000) == {:ok, []}
      refute_received {:request, _, _, _, _, _}
    end

    test "no objects, no request, even for the API root" do
      answer([{202, @status}])
      assert Deniro.add_objects(client(), "c", []) == {:ok, []}
      refute_received {:request, _, _, _, _, _}
    end

    test "no objects, after the checks of the options and the collection" do
      for options <- [[max_content_length: -1], [bogus: 1]] do
        assert_raise ArgumentError, fn -> Deniro.add_objects(client(), "c", [], options) end
      end

      collection = %Collection{id: "c", title: "C", can_read: true, can_write: false}

      assert {:error, %Error{reason: :not_writable}} =
               Deniro.add_objects(client(), collection, [])
    end

    test "an object that JSON cannot encode raises, with its index" do
      error =
        assert_raise ArgumentError, fn ->
          Deniro.add_objects(client(), "c", [object(1), %{"pid" => self()}],
            max_content_length: 1000
          )
        end

      assert error.message =~ "index 1"
      refute error.message =~ "PID"

      error =
        assert_raise ArgumentError, fn ->
          Deniro.add_objects(client(), "c", [%{"name" => <<0xFF>>}], max_content_length: 1000)
        end

      assert error.message =~ "index 0"
    end

    test "204 is refused" do
      answer([&Plug.Conn.send_resp(&1, 204, "")])

      assert {:error, %Error{reason: :http_error, status: 204}} =
               Deniro.add_objects(client(), "c", [object(1)], max_content_length: 1000)
    end

    test "201 with a status is accepted" do
      answer([{201, @status}])

      assert {:ok, [%Status{}]} =
               Deniro.add_objects(client(), "c", [object(1)], max_content_length: 1000)
    end

    test "arguments that are not valid raise" do
      for {objects, options} <- [
            {"x", [max_content_length: 1000]},
            {[1], [max_content_length: 1000]},
            {[object(1)], [max_content_length: 0]},
            {[object(1)], [max_content_length: "1000"]},
            {[object(1)], [limit: 1]}
          ] do
        assert_raise ArgumentError, fn -> Deniro.add_objects(client(), "c", objects, options) end
      end
    end

    test "add_objects!/4" do
      answer([{202, @status}])

      assert [%Status{}] =
               Deniro.add_objects!(client(), "c", [object(1)], max_content_length: 1000)

      answer([{403, %{}}])

      assert_raise Error, fn ->
        Deniro.add_objects!(client(), "c", [object(1)], max_content_length: 1000)
      end
    end
  end

  describe "retries of a POST" do
    test "only when the server cannot have processed it" do
      retried = [
        {&Server.respond(&1, 429, "{}"), 2},
        {&Server.respond(&1, 503, "{}", [{"retry-after", "0"}]), 2},
        {&Req.Test.transport_error(&1, :econnrefused), 2},
        {&Server.respond(&1, 503, "{}"), 1},
        {&Server.respond(&1, 500, "{}"), 1},
        {&Server.respond(&1, 502, "{}"), 1},
        {&Server.respond(&1, 504, "{}"), 1},
        {&Server.respond(&1, 408, "{}"), 1},
        {&Req.Test.transport_error(&1, :timeout), 1},
        {&Req.Test.transport_error(&1, :closed), 1}
      ]

      for {fail, requests} <- retried do
        answer([fail, {202, @status}])
        Deniro.add_objects(client(), "c", [object(1)], max_content_length: 1000)
        assert length(sent_envelopes()) == requests
      end
    end

    test "HTTP/2 requests that the server did not process" do
      assert Retry.retry_post?(%Req.HTTPError{protocol: :http2, reason: :unprocessed}, 0)
      refute Retry.retry_post?(%Req.HTTPError{protocol: :http2, reason: :pool_not_available}, 0)
    end
  end

  describe "await_status/3" do
    test "gets the status until it is complete" do
      # Anything but complete is waited for, even a value the specification does not have.
      answer([{200, @pending}, {200, %{@pending | "status" => "processing"}}, {200, @complete}])

      assert {:ok, %Status{status: "complete"}} =
               Deniro.await_status(client(), "s", interval: 1, max_interval: 1)

      for _ <- 1..3, do: assert_received({:request, "GET", "/api1/status/s/", _, _, _})
      refute_received {:request, _, _, _, _, _}
    end

    test "times out with the last status" do
      answer([{200, @pending}])
      started = System.monotonic_time(:millisecond)

      assert {:error,
              %Error{reason: :timeout, cause: %{status: %Status{status: "pending"}}} = error} =
               Deniro.await_status(client(), "s", timeout: 50, interval: 10)

      assert (System.monotonic_time(:millisecond) - started) in 50..150
      assert Exception.message(error) =~ ~s(is still "pending")
      assert_raise Error, fn -> Deniro.await_status!(client(), "s", timeout: 1) end
    end

    # A response with the parts of its body, each `delay` ms after the one before.
    defp slow_server(parts, delay, req_options \\ []) do
      head = "HTTP/1.1 200 OK\r\ncontent-type: application/taxii+json;version=2.1\r\n"
      head = head <> "content-length: #{IO.iodata_length(parts)}\r\n\r\n"
      url = Server.listen([head | parts], delay)
      Deniro.Client.new(url: url, api_root: "/api1/", req_options: req_options)
    end

    defp timed(fun) do
      started = System.monotonic_time(:millisecond)
      {fun.(), System.monotonic_time(:millisecond) - started}
    end

    test "ends by its timeout while a request is in progress, with no status yet" do
      client = slow_server([JSON.encode!(@pending)], 250)

      assert {{:error, %Error{reason: :timeout, cause: %{status: nil}} = error}, elapsed} =
               timed(fn -> Deniro.await_status(client, "s", timeout: 100) end)

      assert elapsed < 400
      assert Exception.message(error) =~ "no status"
    end

    # Answers each request with what `fun` returns for its number, 1, 2, …
    defp count_requests(fun) do
      calls = :counters.new(1, [])

      Req.Test.stub(Server, fn conn ->
        :counters.add(calls, 1, 1)
        fun.(conn, :counters.get(calls, 1))
      end)

      calls
    end

    test "an error after the timeout ends the wait with :timeout and the last status" do
      count_requests(fn
        conn, 1 ->
          Server.respond(conn, 200, @pending)

        conn, _later ->
          FakeClock.advance(1_000)
          Req.Test.transport_error(conn, :econnrefused)
      end)

      client = FakeClock.put(Server.client())

      assert {:error, %Error{reason: :timeout, cause: %{status: %Status{status: "pending"}}}} =
               Deniro.await_status(client, "s", timeout: 500, interval: 10)
    end

    test "a retry needs time left after its wait" do
      calls = count_requests(fn conn, _number -> Server.respond(conn, 503, "{}") end)
      client = FakeClock.put(Server.client(req_options: [retry_delay: 100]))

      assert {:error, %Error{reason: :server_error}} =
               Deniro.await_status(client, "s", timeout: 100)

      assert :counters.get(calls, 1) == 1
      assert FakeClock.sleeps() == []
    end

    test "ends by its timeout while a body comes slowly" do
      # A byte every 20 ms: each read is quick, the whole body is not.
      client = slow_server(List.duplicate(" ", 100), 20)

      assert {{:error, %Error{reason: :timeout}}, elapsed} =
               timed(fn -> Deniro.await_status(client, "s", timeout: 100) end)

      assert elapsed < 400
    end

    test "keeps the client's receive_timeout when it is shorter than the time left" do
      client = slow_server([JSON.encode!(@pending)], 1_000, receive_timeout: 50, retry: false)

      assert {{:error, %Error{reason: :transport}}, elapsed} =
               timed(fn -> Deniro.await_status(client, "s", timeout: 2_000) end)

      assert elapsed < 500
    end

    # Load only makes the gaps longer, so the limits leave it room above.
    test "waits longer each time, up to max_interval" do
      gaps = fn options ->
        test = self()

        Req.Test.stub(Server, fn conn ->
          send(test, {:polled, System.monotonic_time(:millisecond)})
          Server.respond(conn, 200, @pending)
        end)

        Deniro.await_status(client(), "s", [timeout: 400, interval: 20] ++ options)

        Stream.repeatedly(fn -> receive do: ({:polled, time} -> time), after: (0 -> nil) end)
        |> Enum.take_while(& &1)
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> b - a end)
      end

      # Waits of 10 to 20, 20 to 40, 40 to 80, then 80 to 160 ms.
      assert Enum.max(gaps.([])) >= 80
      # Each of 10 to 20 ms.
      assert Enum.max(gaps.(max_interval: 20)) < 80
    end

    test "a failed request ends it" do
      answer([{200, @pending}, {404, %{}}])

      assert {:error, %Error{reason: :not_found}} =
               Deniro.await_status(client(), "s", interval: 1)
    end

    test "does not wait for a Retry-After past the timeout" do
      answer([{503, %{}, [{"retry-after", "10"}]}])
      started = System.monotonic_time(:millisecond)

      # Without `retry_delay`, which would replace the wait of `Retry-After`.
      assert {:error, %Error{reason: :server_error, retry_after: 10_000}} =
               Deniro.await_status(Server.client(), "s", timeout: 100)

      assert System.monotonic_time(:millisecond) - started < 1000
    end

    test "does not retry past the timeout" do
      answer([{500, %{}}])
      started = System.monotonic_time(:millisecond)

      # Without `retry_delay`, so that the first retry would wait about a second.
      assert {:error, %Error{reason: :server_error}} =
               Deniro.await_status(Server.client(), "s", timeout: 500)

      assert System.monotonic_time(:millisecond) - started < 500
      assert_received {:request, "GET", _, _, _, _}
      refute_received {:request, "GET", _, _, _, _}
    end

    test "does not wait past the timeout after a 503 without Retry-After" do
      answer([{503, %{}}])
      started = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :server_error}} =
               Deniro.await_status(Server.client(), "s", timeout: 500)

      assert System.monotonic_time(:millisecond) - started < 500
    end

    test "waits as the client chooses, if that ends before the timeout" do
      answer([{500, %{}}, {200, @complete}])
      client = Server.client(req_options: [retry_delay: fn 0 -> 0 end])
      assert {:ok, %Status{status: "complete"}} = Deniro.await_status(client, "s")

      answer([{500, %{}}])
      client = Server.client(req_options: [retry: fn _request, _result -> {:delay, 10_000} end])
      started = System.monotonic_time(:millisecond)

      assert {:error, %Error{reason: :server_error}} =
               Deniro.await_status(client, "s", timeout: 500)

      assert System.monotonic_time(:millisecond) - started < 500
    end

    test "options that are not valid raise" do
      for options <- [[timeout: 0], [interval: -1], [max_interval: 1.5], [limit: 1]] do
        assert_raise ArgumentError, fn -> Deniro.await_status(client(), "s", options) end
      end
    end
  end

  describe "delete_object/4" do
    test "deletes, with the version filters" do
      answer([&Plug.Conn.send_resp(&1, 200, "")])

      assert :ok =
               Deniro.delete_object(client(), "c", "o",
                 match: [version: "2016-01-01T00:00:00.000Z", spec_version: "2.1"]
               )

      assert_received {:request, "DELETE", "/api1/collections/c/objects/o/", query, _, ""}

      assert query == %{
               "match[version]" => "2016-01-01T00:00:00.000Z",
               "match[spec_version]" => "2.1"
             }

      assert Deniro.delete_object!(client(), "c", "o") == :ok
    end

    test "refusals" do
      answer([{404, %{}}])
      collection = %Collection{id: "c", title: "C", can_read: true, can_write: false}

      assert {:error, %Error{reason: :not_writable}} =
               Deniro.delete_object(client(), collection, "o")

      refute_received {:request, "DELETE", _, _, _, _}

      for {status, reason} <- [{404, :not_found}, {403, :not_writable}] do
        answer([{status, %{}}])
        assert {:error, %Error{reason: ^reason}} = Deniro.delete_object(client(), "c", "o")
      end

      assert_raise Error, fn -> Deniro.delete_object!(client(), "c", "o") end
    end

    test "201 is refused" do
      answer([{201, %{}}])

      assert {:error, %Error{reason: :http_error, status: 201}} =
               Deniro.delete_object(client(), "c", "o")
    end

    test "202 and 204 are accepted" do
      for response <- [&Plug.Conn.send_resp(&1, 204, ""), {202, %{}}] do
        answer([response])
        assert :ok = Deniro.delete_object(client(), "c", "o")
      end
    end

    test "is retried as a read is" do
      answer([{500, %{}}, &Plug.Conn.send_resp(&1, 200, "")])
      assert :ok = Deniro.delete_object(client(), "c", "o")
      assert_received {:request, "DELETE", _, _, _, _}
      assert_received {:request, "DELETE", _, _, _, _}
    end

    test "takes only match" do
      for options <- [[limit: 1], [match: [type: "x"]]] do
        assert_raise ArgumentError, fn -> Deniro.delete_object(client(), "c", "o", options) end
      end
    end
  end
end
