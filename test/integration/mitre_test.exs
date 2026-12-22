defmodule Deniro.MitreTest do
  # The public server of MITRE ATT&CK, as documented (checked on 2026-12-19) in
  # https://github.com/mitre-attack/attack-workbench-taxii-server/blob/main/docs/USAGE.md
  # It allows 50 requests every 10 minutes.
  use ExUnit.Case, async: true

  alias Deniro.{ApiRoot, Client, Discovery, Envelope, Error}

  @moduletag :external

  test "reads ATT&CK" do
    client = Client.new(url: "https://attack-taxii.mitre.org")
    assert {:ok, %Discovery{default: default}} = Deniro.discover(client)

    client = %{client | api_root: default}
    assert {:ok, %ApiRoot{}} = Deniro.get_api_root(client)
    assert {:ok, collections} = Deniro.list_collections(client)
    assert %{id: id} = Enum.find(collections, &(&1.title == "Enterprise ATT&CK"))

    options = [limit: 2, match: [type: "x-mitre-tactic"]]
    pages = client |> Deniro.stream_objects(id, options) |> Enum.take(2)
    assert [%Envelope{date_added_last: %DateTime{}}, %Envelope{}] = pages
    objects = Enum.flat_map(pages, & &1.objects)
    assert length(objects) == 4
    assert Enum.uniq(objects) == objects

    assert {:error, %Error{reason: :not_found, title: "Collection Not Found"}} =
             Deniro.get_collection(client, "nope")
  end

  test "opens ATT&CK from the server or its API root, whose max_content_length is a string" do
    for url <- ["https://attack-taxii.mitre.org", "https://attack-taxii.mitre.org/api/v21"] do
      assert {:ok, client} = Deniro.open(url)
      assert client.api_root == "https://attack-taxii.mitre.org/api/v21/"
    end
  end

  if Code.ensure_loaded?(Deniro.Decoder.Stix) do
    test "stix decodes every object of ICS ATT&CK" do
      client =
        Client.new(
          url: "https://attack-taxii.mitre.org",
          api_root: "/api/v21/",
          decoder: Deniro.Decoder.Stix
        )

      {:ok, collections} = Deniro.list_collections(client)
      %{id: id} = Enum.find(collections, &(&1.title == "ICS ATT&CK"))

      pages = client |> Deniro.stream_objects(id, limit: 1000) |> Enum.to_list()
      assert Enum.flat_map(pages, & &1.errors) == []
      assert pages |> Enum.flat_map(& &1.objects) |> length() > 1000
    end
  end
end
