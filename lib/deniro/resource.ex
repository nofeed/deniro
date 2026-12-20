defmodule Deniro.Resource do
  @moduledoc false
  # What the `from_map/1` functions of the TAXII resources share.

  alias Deniro.{Error, Timestamp}

  # Fields that do not come from the JSON object.
  @added [:custom, :errors, :date_added_first, :date_added_last]

  @doc "Builds a struct from a JSON object, keeping unknown properties in `custom`."
  @spec build(module(), map()) :: struct()
  def build(module, map) do
    names = module.__struct__() |> Map.from_struct() |> Map.drop(@added) |> Map.keys()
    {fields, custom} = split(map, names)
    struct!(module, [{:custom, custom} | fields])
  end

  @doc "Splits a JSON object into the named fields, without nulls, and the rest."
  @spec split(map(), [atom()]) :: {keyword(), map()}
  def split(map, names) do
    fields =
      for name <- names,
          {:ok, value} when value != nil <- [Map.fetch(map, Atom.to_string(name))],
          do: {name, value}

    {fields, Map.drop(map, Enum.map(names, &Atom.to_string/1))}
  end

  @doc "The error for a JSON value that is not the resource it should be."
  @spec invalid(String.t()) :: {:error, Error.t()}
  def invalid(resource), do: Error.new(:invalid_response, cause: {:expected, resource})

  @doc "Decodes an optional list of resources with `from_map`."
  @spec decode_list(term(), (term() -> {:ok, item} | {:error, Error.t()})) ::
          {:ok, [item]} | {:error, Error.t()}
        when item: var
  def decode_list(nil, _from_map), do: {:ok, []}

  def decode_list(values, from_map) when is_list(values) do
    result =
      Enum.reduce_while(values, [], fn value, items ->
        case from_map.(value) do
          {:ok, item} -> {:cont, [item | items]}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    with items when is_list(items) <- result, do: {:ok, Enum.reverse(items)}
  end

  def decode_list(_value, _from_map), do: invalid("list")

  @doc "Decodes an optional timestamp."
  @spec decode_timestamp(term()) :: {:ok, DateTime.t() | nil} | {:error, Error.t()}
  def decode_timestamp(nil), do: {:ok, nil}

  def decode_timestamp(value) do
    with :error <- Timestamp.parse(value), do: invalid("timestamp")
  end
end
