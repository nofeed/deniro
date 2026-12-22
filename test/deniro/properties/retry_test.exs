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
    Process.put(:served_at, [])

    fn request ->
      {answer, rest} =
        case Process.get(:answers) do
          [] -> {last, []}
          [answer | rest] -> {answer, rest}
        end

      Process.put(:answers, rest)
      Process.put(:served, [answer | Process.get(:served)])
      Process.put(:served_at, [FakeClock.now() | Process.get(:served_at)])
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

  # What the roadmap retries for a GET, as a server's answers.
  defp transient?({status, retry_after}) when status in [429, 503], do: retry_after != "soon"
  defp transient?({status, _retry_after}), do: status in [408, 500, 502, 504]

  defp transient?(%Req.TransportError{reason: reason}),
    do: reason in [:timeout, :econnrefused, :closed]

  defp transient?(%Req.HTTPError{reason: reason}),
    do: reason in [:unprocessed, :pool_not_available]

  # The four cases of the roadmap for a POST.
  defp cannot_have_processed?({429, retry_after}), do: retry_after != "soon"
  defp cannot_have_processed?({503, retry_after}), do: retry_after not in [nil, "soon"]
  defp cannot_have_processed?(%Req.TransportError{reason: :econnrefused}), do: true
  defp cannot_have_processed?(%Req.HTTPError{protocol: :http2, reason: :unprocessed}), do: true
  defp cannot_have_processed?(_answer), do: false

  # The waits a request makes for `failures` then a success, each of `delay`, and whether it
  # stops because the next wait would pass `max`. Retry-After values are at most 90 s, over
  # the default :max_retry_after of 60 s, so those over 60 are not retried.
  defp expected_waits(failures, retry?, max_retries, delay, max) do
    failures
    |> Enum.with_index(1)
    |> Enum.reduce_while({[], false}, fn {answer, attempt}, {waits, false} ->
      cond do
        not retry?.(answer) or too_long?(answer) or attempt > max_retries ->
          {:halt, {waits, false}}

        max != :infinity and Enum.sum(waits) + delay > max ->
          {:halt, {waits, true}}

        true ->
          {:cont, {waits ++ [delay], false}}
      end
    end)
  end

  defp too_long?({status, retry_after})
       when status in [429, 503] and retry_after not in [nil, "soon"],
       do: String.to_integer(retry_after) > 60

  defp too_long?(_answer), do: false

  property "a stream waits for retries as long as :max_retry_wait allows, then gives up" do
    check all failures <- list_of(failure(), max_length: 8),
              max_retries <- integer(0..8),
              delay <- integer(0..5_000),
              max <- one_of([integer(0..20_000), constant(:infinity)]) do
      client =
        client(answering(failures, {:ok, %{objects: []}}),
          max_retry_wait: max,
          req_options: [max_retries: max_retries, retry_delay: delay]
        )

      result =
        try do
          client |> Deniro.stream_objects("c") |> Stream.run()
        rescue
          error in Error -> error
        end

      {waits, exhausted?} = expected_waits(failures, &transient?/1, max_retries, delay, max)
      assert FakeClock.sleeps() == waits
      assert length(served()) == length(waits) + 1

      if exhausted? do
        assert %Error{reason: :retry_wait_exhausted, cause: cause} = result
        assert %{waited: waited, max: ^max, error: %Error{}} = cause
        assert waited == Enum.sum(waits)
      else
        refute match?(%Error{reason: :retry_wait_exhausted}, result)
      end
    end
  end

  property "await_status/3 never waits past its timeout, and times out at it" do
    check all answers <- list_of(one_of([failure(), constant({:ok, @pending})]), max_length: 10),
              timeout <- integer(1..30_000),
              interval <- integer(1..5_000),
              max_retries <- integer(0..5) do
      client =
        client(answering(answers, {:ok, @pending}), req_options: [max_retries: max_retries])

      result = Deniro.await_status(client, "s", timeout: timeout, interval: interval)
      assert FakeClock.now() <= timeout
      # No request is sent once no time is left.
      assert Enum.all?(Process.get(:served_at), &(&1 < timeout))

      if match?({:error, %Error{reason: :timeout}}, result),
        do: assert(FakeClock.now() == timeout)
    end
  end

  property "a POST is retried when, and only when, the server cannot have processed it" do
    check all failures <- list_of(failure(), max_length: 8),
              max_retries <- integer(0..8) do
      status = %{@pending | "status" => "complete", "pending_count" => 0, "success_count" => 1}

      client =
        client(answering(failures, {:ok, status}),
          req_options: [max_retries: max_retries, retry_delay: 0]
        )

      Deniro.add_objects(client, "c", [%{"id" => "x--1"}], max_content_length: 1000)

      for answer <- Enum.drop(served(), -1),
          do: assert(cannot_have_processed?(answer), inspect(answer))

      {waits, false} =
        expected_waits(failures, &cannot_have_processed?/1, max_retries, 0, :infinity)

      assert length(served()) == length(waits) + 1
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

  # HTTP-dates have the next property: a random value is never one.
  property "Retry-After never raises, and is delay-seconds or not valid" do
    check all value <-
                one_of([
                  binary(),
                  string(:printable),
                  map(integer(0..100_000), &"#{&1}"),
                  map(integer(0..100_000), &"+#{&1}"),
                  map(integer(0..100_000), &"-#{&1}")
                ]) do
      result = Retry.retry_after(%Req.Response{headers: %{"retry-after" => [value]}})

      if value =~ ~r/\A[0-9]+\z/,
        do: assert(result == {:ok, String.to_integer(value) * 1000}),
        else: assert(result == :invalid, "#{inspect(value)} gave #{inspect(result)}")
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
end
