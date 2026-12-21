defmodule Deniro.Properties.RetryTest.Adapter do
  @moduledoc "A `Req` adapter that calls the function the test put in its process."
  def run(request), do: Process.get(__MODULE__).(request)
end

defmodule Deniro.Properties.RetryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Deniro.{Client, Error, FakeClock, Retry}

  @taxii %{"content-type" => ["application/taxii+json;version=2.1"]}
  @pending %{
    "id" => "s",
    "status" => "pending",
    "total_count" => 1,
    "success_count" => 0,
    "failure_count" => 0,
    "pending_count" => 1
  }

  # A failure: a status, with a Retry-After in seconds or none, or an exception.
  defp failure do
    one_of([
      tuple({member_of([408, 429, 500, 502, 503, 504, 400, 404]), retry_after()}),
      map(
        member_of([:timeout, :econnrefused, :closed, :nxdomain]),
        &%Req.TransportError{reason: &1}
      ),
      map(
        member_of([:unprocessed, :pool_not_available]),
        &%Req.HTTPError{protocol: :http2, reason: &1}
      )
    ])
  end

  defp retry_after,
    do: one_of([constant(nil), map(integer(0..90), &Integer.to_string/1), constant("soon")])

  # A client with no network, whose clock does not wait.
  defp client(adapter, options) do
    {req_options, options} = Keyword.pop(options, :req_options, [])
    Process.put(__MODULE__.Adapter, adapter)
    req_options = [adapter: __MODULE__.Adapter, retry_log_level: false] ++ req_options

    [url: "https://example.com", api_root: "/api1/", req_options: req_options]
    |> Keyword.merge(options)
    |> Client.new()
    |> FakeClock.put()
  end

  # Gives the answers in turn, then `last` each time. `served/0` gives what was answered.
  defp answering(answers, last) do
    Process.put(:answers, answers)
    Process.put(:served, [])

    fn request ->
      {answer, rest} =
        case Process.get(:answers) do
          [] -> {last, []}
          [answer | rest] -> {answer, rest}
        end

      Process.put(:answers, rest)
      Process.put(:served, [answer | Process.get(:served)])
      {request, response(answer)}
    end
  end

  defp served, do: Process.get(:served) |> Enum.reverse()

  defp response(%{__exception__: true} = exception), do: exception

  defp response({:ok, body}),
    do: Req.Response.new(status: 200, headers: @taxii, body: JSON.encode!(body))

  defp response({status, retry_after}) do
    headers = if retry_after, do: %{"retry-after" => [retry_after]}, else: %{}
    Req.Response.new(status: status, headers: headers, body: "{}")
  end

  property "a stream never waits for retries longer than :max_retry_wait" do
    check all failures <- list_of(failure(), max_length: 8),
              max_retries <- integer(0..8),
              max <- one_of([integer(0..20_000), constant(:infinity)]) do
      client =
        client(answering(failures, {:ok, %{objects: []}}),
          max_retry_wait: max,
          req_options: [max_retries: max_retries]
        )

      result =
        try do
          client |> Deniro.stream_objects("c") |> Stream.run()
        rescue
          error in Error -> error
        end

      waits = FakeClock.sleeps()
      assert length(waits) == length(served()) - 1
      if max != :infinity, do: assert(Enum.sum(waits) <= max)

      with %Error{reason: :retry_wait_exhausted, cause: cause} <- result do
        assert %{waited: waited, max: ^max, error: %Error{}} = cause
        assert waited == Enum.sum(waits)
      end
    end
  end

  property "await_status/3 never waits past its timeout" do
    check all answers <- list_of(one_of([failure(), constant({:ok, @pending})]), max_length: 10),
              timeout <- integer(1..30_000),
              interval <- integer(1..5_000),
              max_retries <- integer(0..5) do
      client =
        client(answering(answers, {:ok, @pending}), req_options: [max_retries: max_retries])

      Deniro.await_status(client, "s", timeout: timeout, interval: interval)
      assert FakeClock.now() <= timeout
    end
  end

  # The four cases of the roadmap, as a server's answers.
  defp cannot_have_processed?({429, retry_after}),
    do: retry_after in [nil | Enum.map(0..60, &Integer.to_string/1)]

  defp cannot_have_processed?({503, retry_after}),
    do: retry_after in Enum.map(0..60, &Integer.to_string/1)

  defp cannot_have_processed?(%Req.TransportError{reason: :econnrefused}), do: true
  defp cannot_have_processed?(%Req.HTTPError{protocol: :http2, reason: :unprocessed}), do: true
  defp cannot_have_processed?(_answer), do: false

  property "a POST is retried only when the server cannot have processed it" do
    check all failures <- list_of(failure(), max_length: 8),
              max_retries <- integer(0..8) do
      status = %{@pending | "status" => "complete", "pending_count" => 0, "success_count" => 1}
      client = client(answering(failures, {:ok, status}), req_options: [max_retries: max_retries])
      Deniro.add_objects(client, "c", [%{"id" => "x--1"}], max_content_length: 1000)

      for answer <- Enum.drop(served(), -1),
          do: assert(cannot_have_processed?(answer), inspect(answer))
    end
  end

  property ":page_interval is the least time between page requests, retry waits apart" do
    check all interval <- integer(0..5_000),
              pages <-
                list_of(list_of(integer(0..8_000), min_length: 1, max_length: 3),
                  min_length: 1,
                  max_length: 5
                ) do
      # Each page: how long each attempt takes, all but the last failing with a 503.
      answers =
        pages
        |> Enum.with_index()
        |> Enum.flat_map(fn {durations, index} ->
          {fails, [last]} = Enum.split(durations, -1)

          page = %{
            objects: [%{id: "o--#{index}"}],
            more: index < length(pages) - 1,
            next: "#{index + 1}"
          }

          Enum.map(fails, &{:slow, &1, {503, "1"}}) ++ [{:slow, last, {:ok, page}}]
        end)

      client = client(slow(answers), page_interval: interval)
      assert client |> Deniro.stream_objects("c") |> Enum.count() == length(pages)

      page_starts = page_starts(Enum.reverse(Process.get(:starts)), pages)

      for {{start, next}, durations} <- Enum.zip(Enum.zip(page_starts, tl(page_starts)), pages) do
        retry_waits = (length(durations) - 1) * 1000
        assert next - start - retry_waits == max(interval, Enum.sum(durations))
      end
    end
  end

  # The start of the first attempt of each page.
  defp page_starts(starts, pages) do
    {firsts, _rest} =
      Enum.map_reduce(pages, starts, fn durations, starts ->
        {hd(starts), Enum.drop(starts, length(durations))}
      end)

    firsts
  end

  # Records when each request starts, then takes its time.
  defp slow(answers) do
    Process.put(:slow, answers)
    Process.put(:starts, [])

    fn request ->
      [{:slow, duration, answer} | rest] = Process.get(:slow)
      Process.put(:slow, rest)
      Process.put(:starts, [FakeClock.now() | Process.get(:starts)])
      FakeClock.advance(duration)
      {request, response(answer)}
    end
  end

  property "Retry-After never raises, and is delay-seconds, an HTTP-date, or not valid" do
    check all value <-
                one_of([
                  binary(),
                  string(:printable),
                  map(integer(0..100_000), &"#{&1}"),
                  map(integer(0..100_000), &"+#{&1}"),
                  map(integer(0..100_000), &"-#{&1}"),
                  http_date()
                ]) do
      result = Retry.retry_after(%Req.Response{headers: %{"retry-after" => [value]}})

      cond do
        value =~ ~r/\A[0-9]+\z/ ->
          assert result == {:ok, String.to_integer(value) * 1000}

        String.ends_with?(value, " GMT") ->
          assert result == :none or match?({:ok, delay} when delay >= 0, result) or
                   result == :invalid

        true ->
          assert result == :invalid, "#{inspect(value)} gave #{inspect(result)}"
      end
    end
  end

  property "an HTTP-date is the time until then, and none once it is over" do
    check all seconds <- integer(-100_000_000..100_000_000) do
      now = DateTime.utc_now()
      date = now |> DateTime.add(seconds) |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
      result = Retry.retry_after(%Req.Response{headers: %{"retry-after" => [date]}})

      cond do
        seconds < 0 ->
          assert result == :none

        seconds > 2 ->
          assert {:ok, delay} = result
          assert delay in ((seconds - 2) * 1000)..(seconds * 1000)

        true ->
          assert result == :none or match?({:ok, _delay}, result)
      end
    end
  end

  defp http_date do
    map(integer(-100_000_000..100_000_000), fn seconds ->
      DateTime.utc_now()
      |> DateTime.add(seconds)
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
    end)
  end
end
