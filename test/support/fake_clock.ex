defmodule Deniro.FakeClock do
  @moduledoc """
  A clock whose waits take no time, for the process of a test. `sleep/1` moves it forward
  and records the wait.
  """

  @doc "A client whose waits use this clock, which starts at 0 with no waits."
  def put(%Deniro.Client{request: request} = client) do
    Process.put(__MODULE__, {0, []})
    %{client | request: Req.Request.put_private(request, :deniro_clock, __MODULE__)}
  end

  def now, do: elem(Process.get(__MODULE__), 0)

  def sleep(milliseconds) when is_integer(milliseconds) and milliseconds >= 0 do
    {now, sleeps} = Process.get(__MODULE__)
    Process.put(__MODULE__, {now + milliseconds, [milliseconds | sleeps]})
    :ok
  end

  @doc "Moves the clock forward without a wait, as a slow server does."
  def advance(milliseconds) do
    {now, sleeps} = Process.get(__MODULE__)
    Process.put(__MODULE__, {now + milliseconds, sleeps})
  end

  @doc "The waits so far, in order."
  def sleeps, do: Process.get(__MODULE__) |> elem(1) |> Enum.reverse()
end
