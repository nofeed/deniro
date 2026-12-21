# Deniro

A client for [TAXII 2.1](https://docs.oasis-open.org/cti/taxii/v2.1/taxii-v2.1.html) (Trusted
Automated Exchange of Intelligence Information), the protocol that servers use to share cyber
threat intelligence, for Elixir.

Version 0.1 reads: discovery, API roots, collections, objects, versions, manifests and status.

Requires Elixir 1.20 or later.

## Installation

Add `deniro` to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:deniro, "~> 0.1.0"}
  ]
end
```

## Usage

```elixir
client =
  Deniro.Client.new(
    url: "https://taxii.example.com",
    api_root: "/api1/",
    auth: {:basic, "user", "password"}
  )

{:ok, collections} = Deniro.list_collections(client)
{:ok, page} = Deniro.get_objects(client, hd(collections).id, limit: 100, match: [type: "indicator"])
page.objects
#=> [%{"type" => "indicator", "id" => "indicator--...", ...}, ...]
```

`Deniro.discover/1` lists the API roots of a server. A client uses one of them:

```elixir
{:ok, discovery} = Deniro.discover(client)
client = Deniro.Client.put_api_root(client, discovery.default)
```

Decoding a page takes several times its size in memory, so pass a `:limit` for large collections.
Responses over 128 MB are an error, see `:max_body_size`.

Streams fetch pages as they are needed, and raise `Deniro.Error` if a request fails. The last
`date_added_last` is the cursor to continue from later:

```elixir
client
|> Deniro.stream_objects(collection_id, added_after: last_cursor, limit: 100)
|> Enum.reduce(last_cursor, fn page, cursor ->
  store(page.objects)
  page.date_added_last || cursor
end)
|> save_cursor()
```

Save it only once the stream ends: the next page can have objects with the same date, which a
run that resumes from there would skip.

### Decoding objects

Objects are plain maps. A `:decoder`, on the client or for one call, turns them into something
else. It is a function or a `Deniro.Decoder` module. With the [`stix`](https://github.com/nofeed/stix)
library, for example:

```elixir
{:ok, page} = Deniro.get_objects(client, collection_id, decoder: &Stix.V21.decode/1)
```

An object that cannot be decoded does not fail the page: `page.errors` lists it, as
`{index, object, reason}`.

### Errors

```elixir
{:error, error} = Deniro.get_collection(client, "unknown")
error.reason  #=> :not_found
error.title   #=> "Collection Not Found"
```

## Servers in practice

Not every server follows the specification. This is what the library does about it:

| Server behaviour | What the library does |
|---|---|
| Discovery under a path, such as `/api/services/taxii/v2/taxii/taxii2` (ThreatConnect) | Requested as given if the path of `:url` is a prefix and `/taxii2`. A `/taxii2` without a prefix is requested as `/taxii2/`, because servers redirect it. |
| API roots on another host | An `ArgumentError`, because the credentials would go there. Build a client for that host. |
| `more` without `next` | Streams continue with `added_after`. Objects added at the same instant as the last one of a page can be skipped, which a larger `:limit` makes less likely. |
| The same `next` for every page (medallion) | Accepted. Only a page that repeats is an error, `:pagination_loop`. |
| Pages that would never end: 10 in a row without objects, or a date that is not later than the last | An error, `:pagination_loop`. |
| `application/json`, `application/stix+json`, or no `version` in the media type | Accepted. |
| TAXII 2.0 | An error, `:unsupported_taxii_version`. |
| `X-TAXII-Date-Added-*` headers that are missing or not timestamps | The dates are `nil`. |
| Redirects | An error, `:http_error` with the status. They could lead to plain HTTP, or take credentials to another host. |
| Fields of the wrong type, such as `more` or `next` | An error, `:invalid_response`. |
| API roots without a final slash, `max_content_length` as a string (MITRE ATT&CK) | Accepted, and kept as sent. |
| A 500 for requests with `next` but no `limit` (medallion) | Nothing. Pass a `:limit`. |
| `Retry-After` longer than a minute | An error, with the wait in `retry_after`. See `:max_retry_after`. |

MITRE's [public server](https://github.com/mitre-attack/attack-workbench-taxii-server/blob/main/docs/USAGE.md)
allows 50 requests every 10 minutes.

## Versions

The library follows semantic versioning and stays on 0.x until it covers the whole specification.
This is separate from the TAXII version, which is 2.1.

## Roadmap

- **0.2**: an optional adapter for `stix`; the write side: adding objects, polling their status and
  deleting them; configurable rate limits.
- TAXII 2.0, read only, if a feed needs it.

A TAXII server is out of scope.

## Development

[devenv](https://devenv.sh) provides Elixir and Erlang. `devenv shell` enters the environment (or
use direnv), `mix deps.get` fetches dependencies, and `devenv test` runs every check. Each check is
also a command: `check-format`, `check-credo`, `check-dialyzer`, `check-tests` and `check-docs`.

`mix run bench/pages.exs` measures how long it takes to read a large page.

Two suites do not run by default:

- `check-integration` tests against [medallion](https://github.com/oasis-open/cti-taxii-server),
  the OASIS reference server. CI runs it. To run it locally, start the server with Docker first:
  `docker compose --file test/medallion/compose.yaml up --build --detach --wait`
- `mix test --only external` tests against MITRE's public server.

## License

Copyright 2026 Nicholas Wieland. Licensed under the Apache License 2.0; see
[LICENSE](LICENSE). The examples in `test/fixtures/taxii-2.1` and `test/medallion/bundles` are
copyright OASIS Open.
