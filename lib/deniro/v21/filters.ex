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

    match = match || []

    unless Keyword.keyword?(match),
      do: raise(ArgumentError, "expected :match to be a keyword list")

    match_params =
      for {field, value} <- Options.validate!(match, fields),
          value != nil,
          do: {match_name(field), match_value(field, value)}

    params ++ match_params
  end

  defp param(:added_after, value) do
    case Timestamp.parse_input(value) do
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

  defp match_value(field, values),
    do: values |> List.wrap() |> Enum.map_join(",", &match_term(field, &1))

  defp match_term(:version, version)
       when is_atom(version) and version not in [:first, :last, :all] do
    raise ArgumentError,
          "expected :version to be :first, :last, :all, a DateTime or a string, " <>
            "got: #{inspect(version)}"
  end

  # A version has to match exactly, and STIX timestamps have at least milliseconds.
  defp match_term(_field, %DateTime{microsecond: {microsecond, precision}} = datetime) do
    %{datetime | microsecond: {microsecond, max(precision, 3)}}
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  defp match_term(_field, value), do: to_string(value)
end
