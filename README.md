# Deniro

A client for [TAXII 2.1](https://docs.oasis-open.org/cti/taxii/v2.1/taxii-v2.1.html) (Trusted
Automated Exchange of Intelligence Information), the protocol that servers use to share cyber
threat intelligence, for Elixir.

It reads discovery, API roots, collections, objects, versions, manifests and status, and
adds and deletes objects.

Requires Elixir 1.20 or later.

## Installation

Add `deniro` to the dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:deniro, "~> 0.5.3"}
  ]
end
```

## Usage

`Deniro.open/2` takes the URL of a server or of an API root, and returns a client for the API
root:

```elixir
{:ok, client} = Deniro.open("https://taxii.example.com", auth: {:basic, "user", "password"})

{:ok, collections} = Deniro.list_collections(client)
{:ok, page} = Deniro.get_objects(client, hd(collections).id, limit: 100, match: [type: "indicator"])
page.objects
#=> [%{"type" => "indicator", "id" => "indicator--...", ...}, ...]
```

A server behind a proxy can name its internal address. Pass its API root URL instead, for OpenCTI
`https://<host>/taxii2/root/`.

To choose the API root, `Deniro.discover/1` lists those of a server, and `Deniro.Client.new/1`
builds a client for one, without a request:

```elixir
client = Deniro.Client.new(url: "https://taxii.example.com", api_root: "/api1/", auth: auth)
```

Decoding a page takes several times its size in memory, so pass a `:limit` for large collections.
Responses over 128 MB are an error, see `:max_body_size`.

Streams fetch pages as they are needed, and raise `Deniro.Error` if a request fails.
`Deniro.cursor/1` of a page is the value to continue from later, safe to save after each page:

```elixir
client
|> Deniro.stream_objects(collection_id, added_after: load_cursor(), limit: 100)
|> Enum.each(fn page ->
  store(page.objects)
  if cursor = Deniro.cursor(page), do: save_cursor(cursor)
end)
```

The cursor is a microsecond before the page's `date_added_last`, because the next page can have
objects added at that same instant. Those come again when the stream resumes, so deduplicate by
`id` and version (`modified`, or `version` in a manifest). With a server that sends `more`
without `next`, a stream repeats them itself, see [Servers in practice](#servers-in-practice).

### Politeness

Streams take these options, in milliseconds, also on the client as defaults:

- `:page_interval` - the least time from the start of one page request to the start of the next,
  waited in the caller's process. Waits for retries do not count.
- `:max_retry_wait` - the most time a stream waits for retries, `Retry-After` and backoff
  together. When the next wait would pass it, the stream raises `:retry_wait_exhausted`, with the
  error of the last attempt.

```elixir
client = Deniro.Client.new(url: url, api_root: "/api1/", page_interval: 12_000)
Deniro.stream_objects(client, collection_id, max_retry_wait: 60_000)
```

There is no limit shared between streams or processes: that needs state, which belongs to the
caller. A request is retried 3 times by default; `:req_options` take `Req`'s `:max_retries`,
`:retry_delay`, `:retry` (a function) and `:retry_log_level`, which deniro applies itself.

### Telemetry

Every request is a `[:deniro, :request]` span, with a `[:deniro, :request, :retry]` event before
each retry (its `delay`, and the number of the `attempt` to come), and the count of `attempts` when
it stops. `Deniro` lists the measurements and metadata.

### Decoding objects

Objects are plain maps. A `:decoder`, on the client or for one call, turns them into something
else. It is a function or a `Deniro.Decoder` module, such as `Deniro.Decoder.Stix` (see
[STIX](#stix)):

```elixir
{:ok, page} = Deniro.get_objects(client, collection_id, decoder: Deniro.Decoder.Stix)
```

An object that cannot be decoded does not fail the page: `page.errors` lists it, as
`{index, object, reason}`.

### Writing objects

`Deniro.add_objects/4` splits the objects into envelopes that fit the API root's
`max_content_length`, and returns a status for each. `Deniro.await_status/3` waits until one is
complete:

```elixir
{:ok, statuses} = Deniro.add_objects(client, collection_id, objects)
{:ok, status} = Deniro.await_status(client, hd(statuses).id)
status.success_count
#=> 2

:ok = Deniro.delete_object(client, collection_id, object_id, match: [version: :all])
```

Objects can be maps or `stix` structs. A collection whose `can_write` is false is refused without a
request, if the `Deniro.Collection` is passed instead of its id. If an envelope fails after others
were added, the error is `:partial_write`, with the statuses of those added: TAXII cannot undo an
addition. A POST is retried only when the server cannot have processed it, so objects are not added
twice.

### Errors

```elixir
{:error, error} = Deniro.get_collection(client, "unknown")
error.reason  #=> :not_found
error.title   #=> "Collection Not Found"
```

## STIX

The [`stix`](https://hex.pm/packages/stix) library decodes objects to structs. It is an optional
dependency of deniro, so add it to your own:

```elixir
{:deniro, "~> 0.5.3"},
{:stix, "~> 0.3"}
```

CI tests the adapter with `stix` 0.3.0, the oldest allowed, and with the newest on Hex, on every
change and every week.

Then `Deniro.Decoder.Stix` is there, for a client or for one call. If deniro was compiled before
you added `stix`, compile it again with `mix deps.compile deniro --force`.

```elixir
client = Deniro.Client.new(url: "https://taxii.example.com", decoder: Deniro.Decoder.Stix)
{:ok, page} = Deniro.get_objects(client, collection_id)
page.objects
#=> [%Stix.V21.Indicator{...}, %Stix.V21.IPv4Addr{value: "198.51.100.3", ...}, ...]
```

To store the objects as the server sent them too, decode with `Deniro.Decoder.Stix.with_raw/1`,
which gives `%{object: struct, raw: map}` for each:

```elixir
client = Deniro.Client.new(url: url, decoder: &Deniro.Decoder.Stix.with_raw/1)
```

The maps are kept, so the objects of a page take about 1.7 times the memory they take with
`Deniro.Decoder.Stix`: 16.5 MB instead of 9.7 MB for 10,000 indicators, and 22.8 MB instead of
12.7 MB when copied to another process.

Types that `stix` does not model yet become `Stix.V21.Unsupported`. An object that `stix` rejects
is in `page.errors` as `{index, object, %Stix.Error{}}`, and the rest of the page is decoded.
Deviations that `stix` accepts, such as terms outside a vocabulary, are not reported: call
`Stix.V21.Vocabulary.non_suggested/1` on a struct to get them.

With `stix` 0.4 or later:

- `extension-definition` objects decode to `Stix.V21.ExtensionDefinition`, not `Unsupported`.
- The extensions of files (`archive-ext`, `ntfs-ext`, `pdf-ext`, `raster-image-ext`,
  `windows-pebinary-ext`) are structs, such as `Stix.V21.File.PDFExt`, and are checked.
- An extension under an `extension-definition--` key needs a valid `extension_type`, or its object
  goes to `page.errors`.
- From 0.4.1, objects of custom types decode to their own structs. List the types in
  `config :stix, custom_types: [MyApp.Widget]` for `Deniro.Decoder.Stix`.

Options for one client or one call go to a function decoder (`stix` 0.4.1 or later):

```elixir
decoder: &Stix.V21.decode(&1, types: [MyApp.Widget], extension_definitions: definitions)
```

Objects are decoded one at a time, so a definition sent on a later page is not known for earlier
objects. Fetch the extension definitions of a collection first, then decode with them:

```elixir
definitions =
  client
  |> Deniro.stream_objects(collection_id,
    match: [type: "extension-definition"],
    decoder: Deniro.Decoder.Stix
  )
  |> Enum.flat_map(& &1.objects)

client
|> Deniro.stream_objects(collection_id,
  decoder: &Stix.V21.decode(&1, extension_definitions: definitions)
)
```

deniro parses a page with `JSON.decode/1`, which keeps the last value of a repeated key. So `stix`
never sees a repeated key, which `Stix.decode/1` would refuse, and the object is decoded with the
last value.

Structs take more memory than maps, and decoding them takes longer. Reading a page takes about 10
times its size in memory at its peak, and about 20 times with `Deniro.Decoder.Stix`: with the
default limit of 128 MB, that is about 1.3 GB and 2.7 GB. For a client that keeps memory low, set
`:max_body_size`, for example to 16 MB (`16 * 1024 * 1024`). Measured with
indicators of about 350 bytes each, median of 5 runs, on an Apple M2. The last column is the size
of the objects when they are copied, for example sent to another process:

| Page | Decoder | Time | Peak memory | Objects, copied |
|---|---|---|---|---|
| 10,000 indicators, 3.5 MB | none | 32 ms | +24 MB | 9 MB |
| 10,000 indicators, 3.5 MB | `Deniro.Decoder.Stix` | 181 ms | +42 MB | 12 MB |
| 46,345 indicators, 16 MB | none | 180 ms | +106 MB | 44 MB |
| 46,345 indicators, 16 MB | `Deniro.Decoder.Stix` | 941 ms | +203 MB | 59 MB |

## Proxies and private certificates

Both go to Req as `:req_options`. Through a proxy:

```elixir
Deniro.Client.new(
  url: "https://taxii.example.com",
  req_options: [connect_options: [proxy: {:http, "proxy.internal", 3128, []}]]
)
```

With a private certificate authority:

```elixir
Deniro.Client.new(
  url: "https://taxii.internal",
  req_options: [connect_options: [transport_opts: [cacertfile: "/etc/ssl/internal-ca.pem"]]]
)
```

Both, with a client certificate, whose options join the `transport_opts`:

```elixir
Deniro.Client.new(
  url: "https://taxii.internal",
  auth: {:mtls, certfile: "/etc/ssl/client.pem", keyfile: "/etc/ssl/client-key.pem"},
  req_options: [
    connect_options: [
      proxy: {:http, "proxy.internal", 3128, []},
      transport_opts: [cacertfile: "/etc/ssl/internal-ca.pem"]
    ]
  ]
)
```

## Servers in practice

Not every server follows the specification. This is what the library does about it:

| Server behaviour | What the library does |
|---|---|
| Discovery under a path, such as `/api/services/taxii/v2/taxii/taxii2` (ThreatConnect) | Requested as given if the path of `:url` is a prefix and `/taxii2`. A `/taxii2` without a prefix is requested as `/taxii2/`, because servers redirect it. |
| API roots on another host | An `ArgumentError`, because the credentials would go there. Build a client for that host. |
| `more` without `next` | Streams continue with `added_after` set to `Deniro.cursor/1` of the page, so the objects of its last instant come again. A page whose last date is not later than the page before is an error, `:pagination_loop` with `cause: {:same_instant, date}`, rather than skip the rest of that instant: either the page is all one instant, which a larger `:limit` gets past, or the server ignores `added_after`. |
| The same `next` for every page (medallion) | Accepted. Only a page that repeats is an error, `:pagination_loop`. |
| Pages that would never end: 10 in a row without objects | An error, `:pagination_loop`. |
| `application/json`, `application/stix+json`, or no `version` in the media type | Accepted. |
| TAXII 2.0 | An error, `:unsupported_taxii_version`. |
| `X-TAXII-Date-Added-*` headers that are missing or not timestamps | The dates are `nil`. |
| Redirects | An error, `:http_error` with the status. They could lead to plain HTTP, or take credentials to another host. |
| Fields of the wrong type, such as `more` or `next` | An error, `:invalid_response`. |
| API roots without a final slash, `max_content_length` as a string (MITRE ATT&CK) | Accepted, and kept as sent. |
| A 500 for requests with `next` but no `limit` (medallion) | Nothing. Pass a `:limit`. |
| `Retry-After` longer than a minute | An error, with the wait in `retry_after`. See `:max_retry_after`. |

MITRE's [public server](https://github.com/mitre-attack/attack-workbench-taxii-server/blob/main/docs/USAGE.md)
allows 50 requests every 10 minutes. A `:page_interval` of 12 seconds spaces the pages of a stream
at that rate, but retries and other calls count too.

## Known limitations

- **`Deniro.await_status/3` can end after its timeout.** The timeout bounds the waits between
  requests and before retries, not a request in progress, so a slow server makes it end later.
  A hard bound may come later, if someone needs it.

## Versions

The library follows semantic versioning and stays on 0.x until it covers the whole specification.
This is separate from the TAXII version, which is 2.1.

## Roadmap

Every release keeps these: no process state (the caller schedules and stores), `stix` stays
optional, TAXII 2.1 is the target (2.0 only on demand), and secrets never leave the client.

- **0.2, stix** (done): `Deniro.Decoder.Stix`.
- **0.3, the write side** (done): `add_objects/4`, split into several requests when an envelope is over
  the API root's `max_content_length`; `await_status/3`, which polls with bounded backoff in the
  caller's process until the status is complete or a timeout; `delete_object/4`. `can_write` is
  checked first, with a clear error. A POST is retried only when it cannot have been processed:
  429, 503 with `Retry-After`, a refused connection, or an HTTP/2 request the server did not
  process. 413 and 422 get their own error reasons, a POST sends the TAXII content type, and
  telemetry has the `method`.
- **0.4, politeness and resuming** (done): a `:page_interval` option for streams; `Retry-After` with a
  cap per stream; a documented way to resume from `date_added_last`. No client-wide rate limiter:
  that needs shared state, which belongs to the caller. Telemetry counts the attempts of a
  request.
- **0.5, interoperability**: `Deniro.open/2`, a client from a discovery URL or an API root (done).
  Then tests against more servers than medallion and MITRE, with each quirk as a test; strict JSON
  with the callbacks of `:json.decode/3`, so that an object with a repeated key goes to `errors`
  when a decoder is given; TAXII 2.0, read only, if a feed needs it.
- **0.6, large pages**: envelopes are parsed as they arrive, so the peak memory of a page follows
  its objects rather than its size.
- **0.9, release candidate**: the API is reviewed and frozen, anything deprecated is removed, a
  security pass, and fuzzing of the resource decoders.
- **1.0, stable**: semantic versioning from here, with `{:stix, "~> 0.3 or ~> 1.0", optional: true}`,
  so it does not wait for `stix` 1.0.

A TAXII server is out of scope. DNS SRV discovery (section 3.9) is out of scope too: pass a URL.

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
