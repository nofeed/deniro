# How long it takes to read one large page, without the network:
#
#     mix run bench/pages.exs
#
# The objects are those of the OASIS APT1 bundle, repeated.

size = 10_000
headers = %{"content-type" => "application/taxii+json;version=2.1"}

objects =
  "test/medallion/bundles/apt1.json"
  |> File.read!()
  |> JSON.decode!()
  |> Map.fetch!("objects")
  |> Stream.cycle()
  |> Enum.take(size)

records =
  for object <- objects do
    %{
      id: object["id"],
      date_added: "2026-01-01T00:00:00.000000Z",
      version: object["modified"] || object["created"],
      media_type: "application/stix+json;version=2.1"
    }
  end

bodies = %{
  "objects" => JSON.encode!(%{more: false, objects: objects}),
  "manifest" => JSON.encode!(%{more: false, objects: records})
}

for {name, body} <- bodies, do: IO.puts("#{name}: #{Float.round(byte_size(body) / 1.0e6, 1)} MB")

Req.Test.stub(:bench, fn conn ->
  conn
  |> Plug.Conn.merge_resp_headers(headers)
  |> Plug.Conn.send_resp(200, Map.fetch!(bodies, List.last(conn.path_info)))
end)

# Benchee measures in other processes, which do not see the stub of this one.
Req.Test.set_req_test_to_shared()

client =
  Deniro.Client.new(
    url: "https://example.com",
    api_root: "/api1/",
    req_options: [plug: {Req.Test, :bench}]
  )

Benchee.run(
  %{
    "get_objects/3" => fn -> {:ok, _} = Deniro.get_objects(client, "c") end,
    "stream_objects/3" => fn -> client |> Deniro.stream_objects("c") |> Stream.run() end,
    "get_manifest/3" => fn -> {:ok, _} = Deniro.get_manifest(client, "c") end
  },
  warmup: 1,
  time: 4
)
