if Code.ensure_loaded?(Deniro.Decoder.Stix) do
  defmodule Deniro.Decoder.StixTest do
    use ExUnit.Case, async: true

    import Deniro.Server, only: [client: 1, respond: 3]

    alias Deniro.{Decoder, Envelope, Server, UpcaseDecoder, Versions}
    alias Stix.V21.{Indicator, IPv4Addr, Unsupported}

    @indicator %{
      "type" => "indicator",
      "spec_version" => "2.1",
      "id" => "indicator--8e2e2d2b-17d4-4cbf-938f-98ee46b3cd3f",
      "created" => "2016-04-06T20:03:48.000Z",
      "modified" => "2016-04-06T20:03:48.000Z",
      "pattern" => "[ipv4-addr:value = '198.51.100.3']",
      "pattern_type" => "stix",
      "valid_from" => "2016-01-01T00:00:00Z"
    }
    @address %{
      "type" => "ipv4-addr",
      "spec_version" => "2.1",
      "id" => "ipv4-addr--ff26c055-6336-5bc5-b98d-13d6226742dd",
      "value" => "198.51.100.3"
    }
    @custom %{
      "type" => "x-acme-widget",
      "spec_version" => "2.1",
      "id" => "x-acme-widget--3d1a5c0c-8f5e-4c2a-9a52-7c3b3d2f6a11",
      "created" => "2016-04-06T20:03:48.000Z",
      "modified" => "2016-04-06T20:03:48.000Z"
    }
    @bad_address %{@address | "value" => "999.1.1.1"}
    @objects [@indicator, @address, @bad_address, @custom, "junk"]

    setup do
      Req.Test.stub(Server, fn conn ->
        if String.ends_with?(conn.request_path, "/versions/"),
          do: respond(conn, 200, %{versions: ["2016-04-06T20:03:48.000Z"]}),
          else: respond(conn, 200, %{objects: @objects})
      end)
    end

    defp assert_decoded(%Envelope{objects: objects, errors: errors}) do
      assert [%Indicator{}, %IPv4Addr{value: "198.51.100.3"}, %Unsupported{}] = objects

      assert [{2, @bad_address, %Stix.Error{path: ["value"]}}, {4, "junk", :not_an_object}] =
               errors
    end

    test "decodes a page, with an error for each object stix rejects" do
      client = client(decoder: Deniro.Decoder.Stix)
      assert {:ok, envelope} = Deniro.get_objects(client, "c")
      assert_decoded(envelope)

      assert {:ok, envelope} = Deniro.get_object(client, "c", "o")
      assert_decoded(envelope)
    end

    test "with_raw/1 keeps each object as sent next to its struct" do
      client = client(decoder: &Decoder.Stix.with_raw/1)
      assert {:ok, %Envelope{objects: objects, errors: errors}} = Deniro.get_objects(client, "c")

      assert [
               %{object: %Indicator{}, raw: @indicator},
               %{object: %IPv4Addr{value: "198.51.100.3"}, raw: @address},
               %{object: %Unsupported{}, raw: @custom}
             ] = objects

      assert [{2, @bad_address, %Stix.Error{path: ["value"]}}, {4, "junk", :not_an_object}] =
               errors
    end

    test "decodes a stream, given for one call over the client's decoder" do
      client = client(decoder: UpcaseDecoder)

      assert [envelope] =
               client
               |> Deniro.stream_objects("c", decoder: Deniro.Decoder.Stix)
               |> Enum.to_list()

      assert_decoded(envelope)
    end

    test "adds stix structs, encoded as JSON" do
      test = self()

      Req.Test.stub(Server, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, body})
        respond(conn, 202, Server.example("4.3-status"))
      end)

      {:ok, address} = Stix.V21.decode(@address)

      assert {:ok, [_status]} =
               Deniro.add_objects(client([]), "c", [address], max_content_length: 1000)

      assert_received {:body, body}
      assert JSON.decode!(body) == %{"objects" => [@address]}
    end

    test "versions are not objects, so they are not decoded" do
      client = client(decoder: Deniro.Decoder.Stix)

      assert {:ok, %Versions{versions: ["2016-04-06T20:03:48.000Z"]}} =
               Deniro.get_object_versions(client, "c", "o")
    end

    if Version.match?(to_string(Application.spec(:stix, :vsn)), ">= 0.4.1") do
      describe "stix 0.4.1 and later" do
        @definition_id "extension-definition--d83fce45-ef58-4c6c-a3f4-1fbc32e98c6e"
        @definition %{
          "type" => "extension-definition",
          "spec_version" => "2.1",
          "id" => @definition_id,
          "created" => "2016-04-06T20:03:48.000Z",
          "modified" => "2016-04-06T20:03:48.000Z",
          "created_by_ref" => "identity--11b76a96-5d2b-45e0-8a5a-f6994f370731",
          "name" => "Extension Foo",
          "schema" => "https://www.example.com/schema-foo/v1/",
          "version" => "1.0.0",
          "extension_types" => ["property-extension"]
        }

        defp serve(objects) do
          Req.Test.stub(Server, fn conn ->
            if Server.query(conn)["match[type]"] == "extension-definition",
              do: respond(conn, 200, %{objects: [@definition]}),
              else: respond(conn, 200, %{objects: objects})
          end)
        end

        defp extended(extension),
          do: Map.put(@indicator, "extensions", %{@definition_id => extension})

        test "decodes the extensions of a file to structs" do
          file = %{
            "type" => "file",
            "spec_version" => "2.1",
            "id" => "file--5a27d487-c542-5f97-a131-a8866b477b46",
            "name" => "report.pdf",
            "extensions" => %{"pdf-ext" => %{"version" => "1.7"}}
          }

          serve([file])
          client = client(decoder: Deniro.Decoder.Stix)

          assert {:ok, %Envelope{objects: [decoded], errors: []}} =
                   Deniro.get_objects(client, "c")

          assert %Stix.V21.File{extensions: %{"pdf-ext" => %Stix.V21.File.PDFExt{version: "1.7"}}} =
                   decoded
        end

        test "an extension of a definition without extension_type is an error" do
          object = extended(%{"rank" => 5})
          serve([object, @address])
          client = client(decoder: Deniro.Decoder.Stix)

          assert {:ok, %Envelope{objects: [%IPv4Addr{}], errors: [{0, ^object, error}]}} =
                   Deniro.get_objects(client, "c")

          assert %Stix.Error{path: ["extensions", @definition_id, "extension_type"]} = error
        end

        test "decodes with the extension definitions of the collection, fetched first" do
          object = extended(%{"extension_type" => "toplevel-property-extension"})
          serve([object, @address])
          client = client([])
          collection = "c"

          # As in the README.
          definitions =
            client
            |> Deniro.stream_objects(collection,
              match: [type: "extension-definition"],
              decoder: Deniro.Decoder.Stix
            )
            |> Enum.flat_map(& &1.objects)

          assert [%Stix.V21.ExtensionDefinition{}] = definitions

          assert [%Envelope{objects: [%IPv4Addr{}], errors: [{0, ^object, %Stix.Error{}}]}] =
                   client
                   |> Deniro.stream_objects(collection,
                     decoder: &Stix.V21.decode(&1, extension_definitions: definitions)
                   )
                   |> Enum.to_list()
        end

        test "decodes a custom type given to a function decoder" do
          widget = Map.put(@custom, "name", "Sprocket")
          serve([widget])
          client = client(decoder: &Stix.V21.decode(&1, types: [Deniro.Widget]))

          assert {:ok, %Envelope{objects: [%Deniro.Widget{name: "Sprocket"}], errors: []}} =
                   Deniro.get_objects(client, "c")
        end
      end
    end
  end
end
