defmodule Deniro.Resource do
  @moduledoc false
  # What the `from_map/1` functions of the TAXII resources share.

  alias Deniro.{Error, Timestamp}

  # Fields that do not come from the JSON object.
  @added [:custom, :errors, :date_added_first, :date_added_last]

  @doc """
  Builds a struct of the calling module from a JSON object, keeping unknown
  properties in `custom`.

  A macro, so that the names of the fields are worked out once, when compiling.
  """
  defmacro build(map) do
    struct = Macro.struct!(__CALLER__.module, __CALLER__)
    names = struct |> Map.from_struct() |> Map.drop(@added) |> Map.keys()

    quote do
      {struct, custom} =
        unquote(__MODULE__).fill(
          unquote(Macro.escape(struct)),
          unquote(with_keys(names)),
          unquote(map)
        )

      %{struct | custom: custom}
    end
  end

  @doc "Pairs the names of fields with their keys in a JSON object."
  @spec with_keys([atom()]) :: [{String.t(), atom()}]
  def with_keys(names), do: for(name <- names, do: {Atom.to_string(name), name})

  @doc "Fills the fields of a struct from a JSON object, without nulls. Also returns the rest."
  @spec fill(struct, [{String.t(), atom()}], map()) :: {struct, map()} when struct: struct()
  def fill(struct, fields, map) do
    {struct, known} =
      Enum.reduce(fields, {struct, 0}, fn {key, name}, {struct, known} ->
        case map do
          %{^key => nil} -> {struct, known + 1}
          %{^key => value} -> {%{struct | name => value}, known + 1}
          _ -> {struct, known}
        end
      end)

    # Most objects have no other properties, and looking for them is slow.
    rest =
      if known == map_size(map), do: %{}, else: Map.drop(map, for({key, _} <- fields, do: key))

    {struct, rest}
  end

  @doc "The error for a JSON value that is not the resource it should be."
  @spec invalid(String.t()) :: {:error, Error.t()}
  def invalid(resource), do: Error.new(:invalid_response, cause: {:expected, resource})

  @doc "Whether a value is an optional string."
  @spec string?(term()) :: boolean()
  def string?(value), do: is_nil(value) or is_binary(value)

  @doc "Whether a value is an optional list of strings."
  @spec strings?(term()) :: boolean()
  def strings?(nil), do: true
  def strings?(values), do: is_list(values) and Enum.all?(values, &is_binary/1)

  @doc "Decodes an optional list of resources with `from_map`."
  @spec decode_list(term(), (term() -> {:ok, item} | {:error, Error.t()})) ::
          {:ok, [item]} | {:error, Error.t()}
        when item: var
  def decode_list(nil, _from_map), do: {:ok, []}
  def decode_list(values, from_map) when is_list(values), do: decode_items(values, from_map, [])
  def decode_list(_value, _from_map), do: invalid("list")

  defp decode_items([], _from_map, items), do: {:ok, Enum.reverse(items)}

  defp decode_items([value | values], from_map, items) do
    with {:ok, item} <- from_map.(value), do: decode_items(values, from_map, [item | items])
  end

  @doc "Decodes an optional timestamp."
  @spec decode_timestamp(term()) :: {:ok, DateTime.t() | nil} | {:error, Error.t()}
  def decode_timestamp(nil), do: {:ok, nil}

  def decode_timestamp(value) do
    with :error <- Timestamp.parse(value), do: invalid("timestamp")
  end
end
