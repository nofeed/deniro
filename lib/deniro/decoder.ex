defmodule Deniro.Decoder do
  @moduledoc """
  Turns the objects of an envelope into something else, such as structs.

  Without a decoder, objects are the plain maps that `JSON.decode/1` returns. The
  `:decoder` option, of `Deniro.Client.new/1` or of a single call, takes a
  one-argument function or a module with this behaviour:

      defmodule MyApp.IndicatorDecoder do
        @behaviour Deniro.Decoder

        @impl true
        def decode(%{"type" => "indicator", "pattern" => pattern}), do: {:ok, pattern}
        def decode(_object), do: {:error, :not_an_indicator}
      end

  `Deniro.Decoder.Stix` decodes them to the structs of the `stix` library, if it is a
  dependency. Any module with `decode/1` that takes a map works too, `Stix.V21` included.
  `Stix.decode/1` is not a decoder: it takes JSON text, not a map.

  An object that the decoder rejects does not fail its page. It is listed in the
  `errors` of the `Deniro.Envelope`. Exceptions are not rescued, and returning
  anything else raises `ArgumentError`.
  """

  alias Deniro.Envelope

  @type t :: module() | (map() -> {:ok, term()} | {:error, term()})

  @callback decode(object :: map()) :: {:ok, term()} | {:error, term()}

  @doc false
  @spec validate!(term()) :: t() | nil
  def validate!(decoder) do
    valid? =
      is_nil(decoder) or is_function(decoder, 1) or
        (is_atom(decoder) and Code.ensure_loaded?(decoder) and
           function_exported?(decoder, :decode, 1))

    if valid?,
      do: decoder,
      else:
        raise(
          ArgumentError,
          "expected :decoder to be a function with one argument, or a module with decode/1"
        )
  end

  # Splits the objects of an envelope into those that could be decoded and the errors.
  @doc false
  @spec decode_envelope(Envelope.t(), t() | nil) :: Envelope.t()
  def decode_envelope(%Envelope{objects: objects} = envelope, decoder) do
    results =
      for {object, index} <- Enum.with_index(objects) do
        case decode(object, decoder) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, reason} -> {:error, {index, object, reason}}
          _ -> raise ArgumentError, "a decoder has to return {:ok, term} or {:error, reason}"
        end
      end

    %{
      envelope
      | objects: for({:ok, decoded} <- results, do: decoded),
        errors: for({:error, error} <- results, do: error)
    }
  end

  defp decode(object, _decoder) when not is_map(object), do: {:error, :not_an_object}
  defp decode(object, nil), do: {:ok, object}
  defp decode(object, decoder) when is_function(decoder, 1), do: decoder.(object)
  defp decode(object, decoder) when is_atom(decoder), do: decoder.decode(object)
end
