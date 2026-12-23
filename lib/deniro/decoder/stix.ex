if Code.ensure_loaded?(Stix.V21) do
  defmodule Deniro.Decoder.Stix do
    @moduledoc """
    Decodes objects to the structs of the [`stix`](https://hex.pm/packages/stix) library,
    with `Stix.V21.decode/1`.

    `stix` is an optional dependency, and this module is there only if your project has
    it. See "STIX" in the README.

        client = Deniro.Client.new(url: url, decoder: Deniro.Decoder.Stix)

    `with_raw/1` keeps each object as sent next to its struct, as `%{object: struct, raw: map}`,
    for those who store what the server sent:

        client = Deniro.Client.new(url: url, decoder: &Deniro.Decoder.Stix.with_raw/1)

    The maps are kept, so the objects of a page take about 1.7 times the memory they take with
    `decode/1`: 16.5 MB instead of 9.7 MB for 10,000 indicators, and 22.8 MB instead of
    12.7 MB when copied to another process.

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

    @doc """
    Decodes as `decode/1` does, and keeps the object as sent next to its struct, for those
    who store both.
    """
    @spec with_raw(map()) :: {:ok, %{object: Stix.V21.t(), raw: map()}} | {:error, Stix.Error.t()}
    def with_raw(object) do
      with {:ok, struct} <- decode(object), do: {:ok, %{object: struct, raw: object}}
    end
  end
end
