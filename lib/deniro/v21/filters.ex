defmodule Deniro.V21.Filters do
  @moduledoc false
  # URL query parameters (section 3.4).

  alias Deniro.{Options, Timestamp}

  @doc "Turns options into query parameters. `fields` are the match fields of the endpoint."
  @spec to_params(keyword(), [atom()]) :: keyword(String.t())
  def to_params(options, fields) do
    {match, options} =
      options |> Options.validate!([:added_after, :limit, :next, :match]) |> Keyword.pop(:match)

    params = for {name, value} <- options, value != nil, do: {name, param(name, value)}

    match_params =
      for {field, value} <- Options.validate!(match || [], fields),
          value != nil,
          do: {match_name(field), match_value(value)}

    params ++ match_params
  end

  defp param(:added_after, %DateTime{} = datetime), do: Timestamp.format(datetime)

  defp param(:added_after, value) do
    case Timestamp.parse(value) do
      {:ok, datetime} -> Timestamp.format(datetime)
      :error -> raise ArgumentError, "expected :added_after to be a DateTime or RFC 3339 string"
    end
  end

  defp param(:limit, limit) when is_integer(limit) and limit > 0, do: Integer.to_string(limit)

  defp param(:limit, _limit),
    do: raise(ArgumentError, "expected :limit to be a positive integer")

  defp param(:next, next), do: to_string(next)

  defp match_name(:id), do: :"match[id]"
  defp match_name(:type), do: :"match[type]"
  defp match_name(:version), do: :"match[version]"
  defp match_name(:spec_version), do: :"match[spec_version]"

  defp match_value(values), do: values |> List.wrap() |> Enum.map_join(",", &match_term/1)

  # A version has to match exactly, and STIX timestamps have at least milliseconds.
  defp match_term(%DateTime{microsecond: {microsecond, precision}} = datetime) do
    %{datetime | microsecond: {microsecond, max(precision, 3)}}
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  defp match_term(value), do: to_string(value)
end
