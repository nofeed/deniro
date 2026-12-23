if Code.ensure_loaded?(Deniro.Decoder.Stix) do
  defmodule Deniro.Properties.StixTest do
    use ExUnit.Case, async: true
    use ExUnitProperties

    import Deniro.Generators

    alias Deniro.{Decoder, ModelServer, Server}

    defp pages(objects, page_size, decoder) do
      ModelServer.start(objects, page_size: page_size, style: :next)
      Server.client() |> Deniro.stream_objects("c", decoder: decoder) |> Enum.to_list()
    end

    property "with_raw/1 gives what decode/1 gives, with each map as the server sent it" do
      check all(objects <- stix_objects(), page_size <- integer(1..6)) do
        sent = pages(objects, page_size, nil)
        decoded = pages(objects, page_size, Decoder.Stix)
        with_raw = pages(objects, page_size, &Decoder.Stix.with_raw/1)

        assert length(with_raw) == length(decoded)

        for {page, decoded_page, sent_page} <- Enum.zip([with_raw, decoded, sent]) do
          rejected = for {index, _object, _error} <- page.errors, do: index

          assert Enum.map(page.objects, & &1.object) == decoded_page.objects

          kept =
            for {map, index} <- Enum.with_index(sent_page.objects), index not in rejected, do: map

          assert Enum.map(page.objects, & &1.raw) == kept
          assert page.errors == decoded_page.errors
          assert Deniro.cursor(page) == Deniro.cursor(decoded_page)
        end
      end
    end
  end
end
