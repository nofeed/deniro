defmodule Deniro.Timestamp do
  @moduledoc false
  # TAXII timestamps (section 2): RFC 3339, in UTC, with microseconds.

  @doc "Parses a string. A `DateTime` is returned as it is."
  @spec parse(term()) :: {:ok, DateTime.t()} | :error
  def parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  def parse(%DateTime{} = datetime), do: {:ok, datetime}
  def parse(_value), do: :error

  @spec format(DateTime.t()) :: String.t()
  def format(%DateTime{} = datetime) do
    %{microsecond: {microsecond, _precision}} = utc = DateTime.shift_zone!(datetime, "Etc/UTC")
    DateTime.to_iso8601(%{utc | microsecond: {microsecond, 6}})
  end
end
