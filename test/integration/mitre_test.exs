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
end
