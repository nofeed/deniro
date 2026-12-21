defmodule Deniro.Retry do
  @moduledoc false
  # The default `:retry` of the `Req` pipeline. `Req` limits the number of
  # retries and waits as `Retry-After` says, but does not limit that wait, and
  # raises if the header is not valid.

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

  defp parse(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> {:ok, to_timeout(second: seconds)}
      _ -> :invalid
    end
  end
end
