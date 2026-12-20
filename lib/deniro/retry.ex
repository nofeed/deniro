defmodule Deniro.Retry do
  @moduledoc false
  # The default `:retry` of the `Req` pipeline. `Req` limits the number of
  # retries and waits as `Retry-After` says, but does not limit that wait.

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

  @doc "The wait a server asked for, in milliseconds."
  @spec retry_after(Req.Response.t()) :: {:ok, non_neg_integer()} | :none | :invalid
  def retry_after(response) do
    case Req.Response.get_retry_after(response) do
      nil -> :none
      delay -> {:ok, delay}
    end
  rescue
    # How `Req` fails on a header that is neither an integer nor an HTTP date.
    _exception in [ArgumentError, CaseClauseError] -> :invalid
  end
end
