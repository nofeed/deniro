if Code.ensure_loaded?(Stix.V21) do
  defmodule Deniro.Decoder.Stix do
    @moduledoc """
    Decodes objects to the structs of the [`stix`](https://hex.pm/packages/stix) library,
    with `Stix.V21.decode/1`.

    `stix` is an optional dependency, and this module is there only if your project has
    it. See "STIX" in the README.

        client = Deniro.Client.new(url: url, decoder: Deniro.Decoder.Stix)

    An object that `stix` rejects is listed in the envelope's `errors` as
    `{index, object, %Stix.Error{}}`, and the rest of the page is decoded.

    What `stix` accepts but reports as not suggested, such as custom content or terms outside
    a vocabulary, is not reported here. Call `Stix.V21.Vocabulary.non_suggested/1` on a
    struct to get it.

    A page is parsed with `JSON.decode/1`, which keeps the last value of a repeated key, so
    `stix` never sees one. `Stix.decode/1` would refuse such an object, but here it is
    decoded with the last value.
    """

    @behaviour Deniro.Decoder

    @impl true
    @spec decode(map()) :: {:ok, Stix.V21.t()} | {:error, Stix.Error.t()}
    def decode(object), do: Stix.V21.decode(object)
  end
end
