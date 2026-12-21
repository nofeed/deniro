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

  defp client(auth) do
    url = System.get_env("MEDALLION_URL", "http://localhost:5005")
    Client.new(url: url, api_root: "/api1/", auth: auth)
  end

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
    # stix 0.3 has no module for course-of-action, so it decodes to Unsupported.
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

  test "refuses", %{client: client} do
    assert {:error, %Error{reason: :unauthorized}} = Deniro.discover(client(nil))
    assert {:error, %Error{reason: :not_found, title: title}} = Deniro.get_collection(client, "x")
    assert is_binary(title)

    assert {:error, %Error{reason: :forbidden}} = Deniro.get_objects(client, @secret_collection)

    assert {:error, %Error{reason: :bad_request}} =
             Deniro.get_objects(client, @collection, next: "x")
  end
end
