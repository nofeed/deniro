defmodule Deniro.Timestamp do
  @moduledoc false
  # TAXII timestamps (section 2): RFC 3339, in UTC, with microseconds.

  @doc "Parses a date that a server sent, in any form that `DateTime.from_iso8601/1` takes."
  @spec parse(term()) :: {:ok, DateTime.t()} | :error
  def parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  def parse(_value), do: :error

  @doc """
  Parses a date that a caller gave, a `DateTime` or exactly an RFC 3339 `date-time`, to UTC.

  RFC 3339 has no years before 0000 or after 9999, so a date that is in one of them in UTC is
  an error. So is a leap second, which `DateTime` does not have.
  """
  @spec parse_input(term()) :: {:ok, DateTime.t()} | :error
  def parse_input(value) when is_binary(value) do
    with true <- value =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)\z/i,
         # `DateTime` refuses the offset -00:00, which RFC 3339 allows.
         iso8601 = value |> String.upcase() |> String.replace_suffix("-00:00", "Z"),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(iso8601) do
      parse_input(datetime)
    else
      _ -> :error
    end
  end

  def parse_input(%DateTime{} = datetime) do
    utc = DateTime.shift_zone!(datetime, "Etc/UTC")
    if utc.year in 0..9999, do: {:ok, utc}, else: :error
  end

  def parse_input(_value), do: :error

  @spec format(DateTime.t()) :: String.t()
  def format(%DateTime{} = datetime) do
    %{microsecond: {microsecond, _precision}} = utc = DateTime.shift_zone!(datetime, "Etc/UTC")
    DateTime.to_iso8601(%{utc | microsecond: {microsecond, 6}})
  end
end
