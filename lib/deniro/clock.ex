defmodule Deniro.Clock do
  @moduledoc false
  # The time of waits, in milliseconds: retries, `:page_interval` and `Deniro.await_status/3`.
  # Tests put a module with `now/0` and `sleep/1` in the private `:deniro_clock` of the
  # client's request, so that waits take no time.

  @spec now(Req.Request.t()) :: integer()
  def now(request) do
    case Req.Request.get_private(request, :deniro_clock) do
      nil -> System.monotonic_time(:millisecond)
      clock -> clock.now()
    end
  end

  @spec sleep(Req.Request.t(), non_neg_integer()) :: :ok
  def sleep(request, milliseconds) do
    case Req.Request.get_private(request, :deniro_clock) do
      nil -> Process.sleep(milliseconds)
      clock -> clock.sleep(milliseconds)
    end
  end
end
