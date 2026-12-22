defmodule Deniro.PolitenessTest do
  use ExUnit.Case, async: true

  alias Deniro.{Error, FakeClock, Server}

  @page_path "/api1/collections/c/objects/"

  # Answers with `failures` 503 with a Retry-After of 1 second, then with pages that count
  # up from `next`, the last one after `pages`.
  defp serve(failures, pages \\ 1) do
    counter = :counters.new(1, [])

    Req.Test.stub(Server, fn conn ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) <= failures do
        Server.respond(conn, 503, "{}", [{"retry-after", "1"}])
      else
        number = conn |> Server.query() |> Map.get("next", "1") |> String.to_integer()
        body = %{objects: [%{id: "o--#{number}"}], more: number < pages, next: "#{number + 1}"}
        Server.respond(conn, 200, body)
      end
    end)
  end

  defp client(options \\ []), do: options |> Server.client() |> FakeClock.put()

  describe ":max_retry_wait" do
    test "ends a stream whose next retry would wait past it" do
      serve(2)
      stream = Deniro.stream_objects(client(), "c", max_retry_wait: 1500)

      error = assert_raise Error, fn -> Stream.run(stream) end
      assert %{reason: :retry_wait_exhausted, cause: cause} = error
      assert %{waited: 1000, max: 1500, error: %Error{reason: :server_error, status: 503}} = cause
      assert FakeClock.sleeps() == [1000]

      assert Exception.message(error) ==
               "the stream waited 1000 ms for retries, and the next would pass " <>
                 ":max_retry_wait, 1500 ms: server error (HTTP 503)"
    end

    test "counts the waits of the whole stream, from 0 each time it runs" do
      serve(1, 3)
      stream = Deniro.stream_objects(client(max_retry_wait: 1000), "c")
      assert Enum.count(stream) == 3

      serve(1, 3)
      assert Enum.count(stream) == 3
      assert FakeClock.sleeps() == [1000, 1000]
    end

    test "is not reached with :infinity, and a call overrides the client" do
      serve(3)
      assert [_page] = Enum.to_list(Deniro.stream_objects(client(), "c"))

      serve(3)
      stream = Deniro.stream_objects(client(max_retry_wait: 0), "c", max_retry_wait: :infinity)
      assert [_page] = Enum.to_list(stream)
    end

    test "applies to manifests" do
      serve(1)
      stream = Deniro.stream_manifest(client(), "c", max_retry_wait: 999)
      assert_raise Error, ~r/:max_retry_wait/, fn -> Stream.run(stream) end
    end
  end

  describe ":page_interval" do
    test "waits between page requests, from the start of one to the start of the next" do
      test = self()

      Req.Test.stub(Server, fn conn ->
        send(test, {:started, FakeClock.now()})
        number = conn |> Server.query() |> Map.get("next", "1") |> String.to_integer()
        # The second page takes 300 ms.
        if number == 2, do: FakeClock.advance(300)
        body = %{objects: [%{id: "o--#{number}"}], more: number < 3, next: "#{number + 1}"}
        Server.respond(conn, 200, body)
      end)

      assert client(page_interval: 500) |> Deniro.stream_objects("c") |> Enum.count() == 3
      assert FakeClock.sleeps() == [500, 200]
      assert_received {:started, 0}
      assert_received {:started, 500}
      assert_received {:started, 1000}
    end

    test "does not count the waits for retries" do
      serve(1, 2)
      stream = Deniro.stream_objects(client(), "c", page_interval: 500)
      assert Enum.count(stream) == 2
      assert FakeClock.sleeps() == [1000, 500]
    end

    test "is not waited before the first page, or with 0" do
      serve(0, 1)
      assert Enum.count(Deniro.stream_objects(client(page_interval: 500), "c")) == 1
      serve(0, 3)
      assert Enum.count(Deniro.stream_objects(client(), "c")) == 3
      assert FakeClock.sleeps() == []
    end
  end

  test "stream options that are not valid raise" do
    for {name, value} <- [
          page_interval: -1,
          page_interval: :infinity,
          max_retry_wait: 1.5,
          max_retry_wait: "1"
        ] do
      assert_raise ArgumentError, ~r/expected #{inspect(name)}/, fn -> client([{name, value}]) end

      assert_raise ArgumentError, ~r/expected #{inspect(name)}/, fn ->
        Deniro.stream_objects(client(), "c", [{name, value}])
      end
    end
  end

  describe "retry options of Req" do
    test "that deniro does not apply raise" do
      for {name, value} <- [
            retry: :transient,
            retry: :safe_transient,
            retry: fn _response -> true end,
            retry_delay: -5,
            retry_delay: fn -> 1 end,
            max_retries: -1,
            retry_log_level: :loud
          ] do
        assert_raise ArgumentError, ~r/expected #{inspect(name)} to be/, fn ->
          client(req_options: [{name, value}])
        end
      end
    end

    test "a :retry function can choose the wait, also with :retry_delay" do
      serve(1)
      # It gets every response, as in `Req`.
      retry = fn _request, response -> response.status == 503 and {:delay, 70} end
      client = client(req_options: [retry: retry, retry_delay: 5])
      assert {:ok, _} = Deniro.get_objects(client, "c")
      assert FakeClock.sleeps() == [70]
    end

    test "a :retry function or :retry_delay that returns something else raises" do
      serve(1)
      client = client(req_options: [retry: fn _request, _result -> :yes end])

      assert_raise ArgumentError, ~r/:retry function to return/, fn ->
        Deniro.get_objects(client, "c")
      end

      serve(1)
      client = client(req_options: [retry_delay: fn _count -> -1 end])

      assert_raise ArgumentError, ~r/:retry_delay function to return/, fn ->
        Deniro.get_objects(client, "c")
      end
    end

    test "the log of a retry names the status, or only the kind of exception" do
      Req.Test.stub(Server, &Req.Test.transport_error(&1, :econnrefused))
      client = client(auth: {:bearer, "s3cr3t"}, req_options: [retry_log_level: :warning])

      log = ExUnit.CaptureLog.capture_log(fn -> Deniro.get_objects(client, "c") end)

      # The backoff is 1, 2 and 4 seconds, less up to a tenth.
      assert log =~
               ~r/retry: got exception Req.TransportError, will retry in \d+ms, 3 attempts left/

      assert log =~ ~r/will retry in \d+ms, 2 attempts left/
      assert log =~ ~r/will retry in \d+ms, 1 attempt left/
      refute log =~ "s3cr3t"

      serve(1)
      log = ExUnit.CaptureLog.capture_log(fn -> Deniro.get_objects(client, "c") end)
      assert log =~ "retry: got response with status 503, will retry in 1000ms, 3 attempts left"
    end

    test "waits follow the retry count: :retry_delay gets 0, 1, 2" do
      serve(3)
      client = client(req_options: [retry_delay: &(&1 * 10)])
      assert {:ok, _} = Deniro.get_objects(client, "c")
      assert FakeClock.sleeps() == [0, 10, 20]
    end

    test "a :retry function sees the retries made so far, as with Req" do
      serve(3)
      test = self()

      retry = fn request, answer ->
        send(test, {:count, Req.Request.get_private(request, :req_retry_count)})
        match?(%Req.Response{status: 503}, answer)
      end

      assert {:ok, _} = Deniro.get_objects(client(req_options: [retry: retry]), "c")
      assert Enum.map(1..4, fn _ -> receive(do: ({:count, count} -> count)) end) == [0, 1, 2, 3]
    end
  end

  describe "telemetry" do
    def handle(event, measurements, metadata, test) do
      if self() == test, do: send(test, {event, measurements, metadata})
    end

    setup context do
      events = [[:deniro, :request, :retry], [:deniro, :request, :stop]]
      :ok = :telemetry.attach_many(context.test, events, &__MODULE__.handle/4, self())
      on_exit(fn -> :telemetry.detach(context.test) end)
    end

    test "reports each retry, and the attempts of a request" do
      serve(2)
      assert {:ok, _} = Deniro.get_objects(client(), "c")

      for attempt <- [2, 3] do
        assert_received {[:deniro, :request, :retry], %{delay: 1000},
                         %{attempt: ^attempt, status: 503, method: :get, path: @page_path}}
      end

      assert_received {[:deniro, :request, :stop], %{attempts: 3, duration: _}, %{status: 200}}
      refute_received {[:deniro, :request, :retry], _, _}
    end

    test "has one attempt without retries" do
      serve(0)
      assert {:ok, _} = Deniro.get_objects(client(), "c")
      assert_received {[:deniro, :request, :stop], %{attempts: 1}, _}
      refute_received {[:deniro, :request, :retry], _, _}
    end
  end
end
