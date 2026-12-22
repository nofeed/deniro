defmodule Deniro.MedallionTest do
  # Needs the server in test/medallion. See "Development" in the README.
  use ExUnit.Case, async: true

  alias Deniro.{ApiRoot, Client, Collection, Discovery, Envelope, Error, Status}

  @moduletag :integration

  @collection "91a7b528-80eb-42ed-a74d-c6fbd5a26116"
  @secret_collection "64993447-4d7e-4f70-b94d-d7f33742ee63"

  setup_all do
    client = client({:basic, "deniro", "taxi"})

    objects =
      for path <- Path.wildcard("test/medallion/bundles/*.json"),
          object <- path |> File.read!() |> JSON.decode!() |> Map.fetch!("objects"),
          uniq: true,
          do: object

    %{client: client, objects: objects}
  end

  defp url, do: System.get_env("MEDALLION_URL", "http://localhost:5005")
  defp client(auth), do: Client.new(url: url(), api_root: "/api1/", auth: auth)

  # Medallion fails with a 500 on requests with `next` but no `limit`, so these
  # tests always have one. It never sends more than 100 objects.
  @no_limit 1000

  defp ids(objects), do: objects |> Enum.map(& &1["id"]) |> Enum.sort()

  test "describes the server", %{client: client} do
    assert {:ok, %Discovery{default: "/api1/"}} = Deniro.discover(client)
    assert {:ok, %ApiRoot{title: "OASIS examples"}} = Deniro.get_api_root(client)

    assert {:ok, [%Collection{id: @collection} = collection, %Collection{can_read: false}]} =
             Deniro.list_collections(client)

    assert Deniro.get_collection(client, @collection) == {:ok, collection}

    assert {:ok, %Status{status: "complete", successes: [_]}} =
             Deniro.get_status(client, "2d086da7-4bdc-4f91-900e-d77486753710")
  end

  test "opens a client from the discovery URL or the API root" do
    for given <- [url() <> "/taxii2/", url() <> "/api1"] do
      assert {:ok, client} = Deniro.open(given, auth: {:basic, "deniro", "taxi"})
      assert client.api_root == url() <> "/api1/"

      assert {:ok, [%Collection{id: @collection}, %Collection{can_read: false}]} =
               Deniro.list_collections(client)
    end

    assert {:error, %Error{reason: :unauthorized}} = Deniro.open(url() <> "/taxii2/")
  end

  test "streams every object once, with the server's limit", %{client: client, objects: objects} do
    pages = client |> Deniro.stream_objects(@collection, limit: @no_limit) |> Enum.to_list()
    assert Enum.map(pages, &length(&1.objects)) |> Enum.max() == 100
    assert pages |> Enum.flat_map(& &1.objects) |> ids() == ids(objects)
  end

  test "streams with filters and a limit", %{client: client, objects: objects} do
    options = [limit: 7, match: [type: ["malware", "tool"]]]

    received =
      client |> Deniro.stream_objects(@collection, options) |> Enum.flat_map(& &1.objects)

    expected = Enum.filter(objects, &(&1["type"] in ["malware", "tool"]))
    assert ids(received) == ids(expected)
  end

  test "resumes from the date of the last page", %{client: client, objects: objects} do
    [first] = client |> Deniro.stream_objects(@collection, limit: 50) |> Enum.take(1)
    assert %Envelope{date_added_last: %DateTime{} = cursor} = first

    rest =
      client
      |> Deniro.stream_objects(@collection, added_after: cursor, limit: @no_limit)
      |> Enum.flat_map(& &1.objects)

    assert ids(first.objects ++ rest) == ids(objects)
  end

  test "streams the manifest", %{client: client, objects: objects} do
    records =
      client |> Deniro.stream_manifest(@collection, limit: 90) |> Enum.flat_map(& &1.objects)

    assert records |> Enum.map(& &1.id) |> Enum.sort() == ids(objects)
  end

  test "gets one object and its versions", %{client: client, objects: [object | _]} do
    %{"id" => id, "modified" => modified} = object
    assert {:ok, %Envelope{objects: [^object]}} = Deniro.get_object(client, @collection, id)
    assert {:ok, %{versions: [^modified]}} = Deniro.get_object_versions(client, @collection, id)
    {:ok, version, 0} = DateTime.from_iso8601(modified)

    for match <- [:all, :first, modified, version] do
      assert {:ok, %Envelope{objects: [^object]}} =
               Deniro.get_object(client, @collection, id, match: [version: match])
    end
  end

  if Code.ensure_loaded?(Deniro.Decoder.Stix) do
    # stix has no module for course-of-action yet, so it decodes to Unsupported.
    test "stix decodes every object", %{client: client, objects: objects} do
      pages =
        client
        |> Deniro.stream_objects(@collection, limit: @no_limit, decoder: Deniro.Decoder.Stix)
        |> Enum.to_list()

      assert Enum.flat_map(pages, & &1.errors) == []
      decoded = Enum.flat_map(pages, & &1.objects)
      assert decoded |> Enum.map(& &1.id) |> Enum.sort() == ids(objects)

      assert for(%Stix.V21.Unsupported{type: type} <- decoded, uniq: true, do: type) ==
               ["course-of-action"]
    end
  end

  describe "writing" do
    @writable "e278b87e-0f9b-4c63-a34c-c8f0b3e91acf"

    # A new identity each time, as the server keeps what a run adds.
    defp identity(name) do
      <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)
      <<e::16, f::48>> = <<2::2, d::62>>
      uuid = :io_lib.format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b", [a, b, c, e, f])

      %{
        "type" => "identity",
        "spec_version" => "2.1",
        "id" => "identity--#{uuid}",
        "created" => "2026-01-01T00:00:00.000Z",
        "modified" => "2026-01-01T00:00:00.000Z",
        "name" => name
      }
    end

    setup %{client: client}, do: %{writer: Client.put_api_root(client, "/api2/")}

    test "adds objects in envelopes, waits for them, and deletes them", %{writer: client} do
      objects = for name <- ~w(a b c), do: identity(name)
      limit = byte_size(JSON.encode!(%{objects: [hd(objects)]}))

      assert {:ok, statuses} =
               Deniro.add_objects(client, @writable, objects, max_content_length: limit)

      assert length(statuses) == 3

      for status <- statuses do
        assert {:ok, %Status{status: "complete", success_count: 1}} =
                 Deniro.await_status(client, status.id)
      end

      [first, second, third] = objects

      for object <- objects,
          do:
            assert(
              {:ok, %Envelope{objects: [^object]}} =
                Deniro.get_object(client, @writable, object["id"])
            )

      assert :ok =
               Deniro.delete_object(client, @writable, first["id"],
                 match: [version: first["modified"]]
               )

      assert :ok = Deniro.delete_object(client, @writable, second["id"])

      for object <- [first, second] do
        assert {:error, %Error{reason: :not_found}} =
                 Deniro.get_object(client, @writable, object["id"])
      end

      assert {:error, %Error{reason: :not_found}} =
               Deniro.delete_object(client, @writable, second["id"])

      # The API root's max_content_length is enough for one envelope.
      assert {:ok, [_status]} = Deniro.add_objects(client, @writable, [third])
    end

    test "refuses writes", %{client: client, writer: writer} do
      {:ok, collections} = Deniro.list_collections(client)
      read_only = Enum.find(collections, &(&1.id == @collection))

      assert {:error, %Error{reason: :not_writable, status: nil}} =
               Deniro.add_objects(client, read_only, [identity("a")])

      assert {:error, %Error{reason: :not_writable, status: 403}} =
               Deniro.add_objects(client, @collection, [identity("a")])

      client = writer

      assert {:error, %Error{reason: :unprocessable, status: 422}} =
               Deniro.add_objects(client, "0b6c4a1e-5d43-4f6e-8a3b-9c2d7e1f4a60", [
                 %{"type" => "x"}
               ])

      # Larger than the server's limit, which the client is told is higher.
      large = %{identity("a") | "name" => String.duplicate("a", 10_000_000)}

      assert {:error, %Error{reason: :request_too_large, status: 413}} =
               Deniro.add_objects(client, @writable, [large], max_content_length: 20_000_000)
    end
  end

  test "refuses", %{client: client} do
    assert {:error, %Error{reason: :unauthorized}} = Deniro.discover(client(nil))
    assert {:error, %Error{reason: :not_found, title: title}} = Deniro.get_collection(client, "x")
    assert is_binary(title)

    assert {:error, %Error{reason: :forbidden}} = Deniro.get_objects(client, @secret_collection)

    assert {:error, %Error{reason: :bad_request}} =
             Deniro.get_objects(client, @collection, next: "x")
  end
end
