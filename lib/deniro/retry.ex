defmodule Deniro.Retry do
  @moduledoc false
  # Which failures to retry, and how long to wait. `Deniro.V21.HTTP` retries, not `Req`,
  # so that it can count the waits of a stream and keep them within a deadline.

  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @spec retry?(Req.Response.t() | Exception.t(), non_neg_integer()) :: boolean()
  def retry?(%Req.Response{status: status} = response, max_retry_after)
      when status in [429, 503] do
    case retry_after(response) do
      {:ok, delay} -> delay <= max_retry_after
      :none -> true
      :invalid -> false
    end
  end

  def retry?(%Req.Response{status: status}, _max), do: status in [408, 500, 502, 504]

  def retry?(%Req.TransportError{reason: reason}, _max),
    do: reason in [:timeout, :econnrefused, :closed]

  def retry?(%Req.HTTPError{protocol: :http2, reason: reason}, _max),
    do: reason in [:unprocessed, :pool_not_available]

  def retry?(_exception, _max), do: false

  @doc """
  Whether to retry a POST: only if the server cannot have processed it, because
  objects would otherwise be added twice.
  """
  @spec retry_post?(Req.Response.t() | Exception.t(), non_neg_integer()) :: boolean()
  def retry_post?(%Req.Response{status: 429} = response, max_retry_after),
    do: retry?(response, max_retry_after)

  def retry_post?(%Req.Response{status: 503} = response, max_retry_after),
    do: match?({:ok, delay} when delay <= max_retry_after, retry_after(response))

  def retry_post?(%Req.TransportError{reason: :econnrefused}, _max), do: true
  def retry_post?(%Req.HTTPError{protocol: :http2, reason: :unprocessed}, _max), do: true
  def retry_post?(_result, _max), do: false

  @doc """
  The wait before retry `count + 1`: the `:retry_delay` of `Req`, or else the `Retry-After`
  of a 429 or 503, or else 1, 2, 4 seconds and so on, less up to a tenth.
  """
  @spec delay(
          nil | non_neg_integer() | (non_neg_integer() -> non_neg_integer()),
          Req.Response.t() | Exception.t(),
          non_neg_integer()
        ) :: non_neg_integer()
  def delay(delay, _result, _count) when is_integer(delay), do: delay

  def delay(delay, _result, count) when is_function(delay, 1) do
    case delay.(count) do
      delay when is_integer(delay) and delay >= 0 ->
        delay

      other ->
        raise ArgumentError,
              "expected the :retry_delay function to return a non-negative integer, " <>
                "got: #{inspect(other)}"
    end
  end

  def delay(nil, %Req.Response{status: status} = response, count) when status in [429, 503] do
    case retry_after(response) do
      {:ok, delay} -> delay
      _none -> backoff(count)
    end
  end

  def delay(nil, _result, count), do: backoff(count)

  defp backoff(count), do: trunc(Integer.pow(2, count) * 1000 * (1 - 0.1 * :rand.uniform()))

  @doc "The wait a server asked for, in milliseconds. There is none if it is over."
  @spec retry_after(Req.Response.t()) :: {:ok, non_neg_integer()} | :none | :invalid
  def retry_after(response) do
    case Req.Response.get_header(response, "retry-after") do
      [] -> :none
      [value] -> parse(value)
      _many -> :invalid
    end
  end

  # An IMF-fixdate, such as "Sun, 06 Nov 1994 08:49:37 GMT" (RFC 9110, section 5.6.7).
  defp parse(
         <<day_name::binary-size(3), ", ", day::binary-size(2), " ", month::binary-size(3), " ",
           year::binary-size(4), " ", time::binary-size(8), " GMT">>
       ) do
    month = Enum.find_index(@months, &(&1 == month)) || 12
    month = String.pad_leading("#{month + 1}", 2, "0")

    with {:ok, date, 0} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z"),
         ^day_name <- Enum.at(@days, Date.day_of_week(date) - 1) do
      delay = DateTime.diff(date, DateTime.utc_now(), :millisecond)
      if delay >= 0, do: {:ok, delay}, else: :none
    else
      _ -> :invalid
    end
  end

  # Delay-seconds are digits only: `Integer.parse/1` also takes a sign.
  defp parse(value) do
    if value =~ ~r/\A[0-9]+\z/,
      do: {:ok, to_timeout(second: String.to_integer(value))},
      else: :invalid
  end
end
