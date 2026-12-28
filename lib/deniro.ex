defmodule Deniro do
  @moduledoc """
  Reads and writes threat intelligence on [TAXII 2.1](https://docs.oasis-open.org/cti/taxii/v2.1/taxii-v2.1.html) servers.

  Start from the URL that a user gives, of a server or of an API root: `open/2` works out
  which it is, and returns a `Deniro.Client` for the API root. Pass it to these functions:

      iex> {:ok, client} = Deniro.open("https://example.com", req_options: [plug: {Req.Test, Deniro}])
      iex> client.api_root
      "https://example.com/api2/"
      iex> {:ok, [collection | _]} = Deniro.list_collections(client)
      iex> collection.title
      "High Value Indicator Collection"
      iex> {:ok, envelope} = Deniro.get_objects(client, collection.id, limit: 10)
      iex> Enum.map(envelope.objects, & &1["type"])
      ["indicator"]

  The `:req_options` in these examples replace the network with the responses of
  the specification. Leave them out to talk to a real server.

  A caller that knows both the server and its API root can build the client with
  `Deniro.Client.new/1`, which makes no request. `discover/1` lists the API roots of a server.

  Functions return `{:ok, result}`, or `:ok` if there is no result, or `{:error, error}` with a
  `Deniro.Error`. Those with a `!` return the result or raise the error. Options that are not valid raise
  `ArgumentError`.

  ## Filters

  Functions that return pages take these options. Those with a `nil` value are ignored.

    * `:added_after` - only objects added to the collection after this `DateTime` or RFC 3339 string
    * `:limit` - the most objects to return in a page
    * `:next` - the `next` of the previous page. The other filters have to stay the same
    * `:match` - a keyword list of fields to match. Each takes one value or a list of alternatives:
      * `:id` - object identifiers
      * `:type` - object types
      * `:version` - `:first`, `:last`, `:all`, or a `DateTime` or string that
        matches `modified` exactly. Servers return only the last version by default
      * `:spec_version` - STIX versions, such as `"2.1"`

  For example: `limit: 100, match: [type: ["indicator", "malware"], version: :all]`.

  ## Following a feed

  `stream_objects/3` fetches the pages of a collection as they are needed. After each
  page, save `cursor/1` of it, and pass the last one saved as `:added_after` the next time,
  even after a failure:

      client
      |> Deniro.stream_objects(collection_id, added_after: load_cursor())
      |> Enum.each(fn envelope ->
        store(envelope.objects)
        if cursor = Deniro.cursor(envelope), do: save_cursor(cursor)
      end)

  The cursor is a microsecond before the `date_added_last` of the page, because the next
  page can have objects added at that same instant. So the objects of that instant come
  again: deduplicate by `id` and version, the `modified` of an object or the `version` of
  a manifest record. A server with coarser dates than microseconds repeats more.

  A stream from a server that sends `more` without `next` repeats the objects of that
  instant itself, as it continues from the cursor (see `stream_objects/3`).

  ## Telemetry

  Every request is a `:telemetry.span/3`, including its retries:

    * `[:deniro, :request, :start]` - metadata: `method`, `host` and `path`
    * `[:deniro, :request, :retry]` - before each retry. Measurements: `delay`, the wait in
      milliseconds; metadata: `method`, `host`, `path`, `status` of the failed attempt
      (`nil` without a response) and `attempt`, the number of the one to come: 2, 3, …
    * `[:deniro, :request, :stop]` - measurements: `duration` and `attempts`; metadata:
      `method`, `host`, `path` and `status`, which is `nil` if there was no response
    * `[:deniro, :request, :exception]` - when a request raises, such as in a custom
      `Req` step. Measurements: `duration`; metadata: `method`, `host`, `path`, `kind`,
      `reason` and `stacktrace`

  `method` is `:get`, `:post` or `:delete`.
  """

  alias Deniro.{
    ApiRoot,
    Client,
    Collection,
    Discovery,
    Envelope,
    Error,
    Manifest,
    Status,
    V21,
    Versions
  }

  @type result(resource) :: {:ok, resource} | {:error, Error.t()}

  @doc """
  Returns a client for a URL that is either the discovery URL of a server or an API root, such
  as one a user pasted.

  Takes the options of `Deniro.Client.new/1`, but not `:url` nor `:api_root`, which raise
  `ArgumentError`, as does a URL with a query or a fragment. TAXII endpoints end in a slash
  (section 3.1), so one is added to a path without it, but not to `/taxii2` after a prefix,
  which is discovery. A URL without a path is that of the server, whose discovery is at `/taxii2/`.

  If the URL is an API root, it is the client's `api_root`, after 1 request. If it is
  discovery, the `default` API root, resolved against it, is requested too, to check it. Either
  way the `api_root` of the client is an absolute URL, and its `url` is the URL given, with its
  slash. The errors are those of requests, and:

    * `:not_taxii_endpoint` - a reply is neither discovery nor an API root
    * `:no_default_api_root` - discovery has no `default`. The `cause` has its `api_roots`,
      resolved against the URL but not otherwise checked: they can be on another host, or
      malformed, or not URLs at all, and those that are not strings are left out. To use one,
      pass it to `open/2`, which checks it. If it is on another host, the credentials go
      there, which is the caller's choice
    * `:api_root_elsewhere` - the `default` is on another scheme, host or port. It is not
      requested, because the credentials only go where the URL given does. A server behind a
      proxy can name its internal address. Pass its API root URL instead, for OpenCTI
      `https://<host>/taxii2/root/`
    * `:invalid_api_root` - the `default` cannot be used in itself: it is not a string, or is
      over 2,048 bytes, or is malformed, or has credentials, a query or a fragment. It is not
      requested either
    * `:unsupported_taxii_version` - the `versions` of the API root have no TAXII 2.1

  URLs in the `cause` of these errors have no credentials, even if the server sent some.
  """
  @spec open(String.t(), keyword()) :: result(Client.t())
  defdelegate open(url, options \\ []), to: V21

  @doc "Like `open/2`, but raises `Deniro.Error`."
  @spec open!(String.t(), keyword()) :: Client.t()
  def open!(url, options \\ []), do: url |> open(options) |> Error.unwrap!()

  @doc """
  Gets information about the server and its API roots (section 4.1).

  This is the only function that does not need the client to have an `:api_root`.
  """
  @spec discover(Client.t()) :: result(Discovery.t())
  defdelegate discover(client), to: V21

  @doc "Like `discover/1`, but raises `Deniro.Error`."
  @spec discover!(Client.t()) :: Discovery.t()
  def discover!(client), do: client |> discover() |> Error.unwrap!()

  @doc """
  Gets information about the API root (section 4.2).

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> {:ok, api_root} = Deniro.get_api_root(client)
      iex> {api_root.title, api_root.versions}
      {"Malware Research Group", ["application/taxii+json;version=2.1"]}
  """
  @spec get_api_root(Client.t()) :: result(ApiRoot.t())
  defdelegate get_api_root(client), to: V21

  @doc "Like `get_api_root/1`, but raises `Deniro.Error`."
  @spec get_api_root!(Client.t()) :: ApiRoot.t()
  def get_api_root!(client), do: client |> get_api_root() |> Error.unwrap!()

  @doc """
  Gets the progress of a request to add objects (section 4.3).

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> {:ok, status} = Deniro.get_status(client, "2d086da7-4bdc-4f91-900e-d77486753710")
      iex> {status.status, status.pending_count}
      {"pending", 2}
  """
  @spec get_status(Client.t(), status_id :: String.t()) :: result(Status.t())
  defdelegate get_status(client, status_id), to: V21

  @doc "Like `get_status/2`, but raises `Deniro.Error`."
  @spec get_status!(Client.t(), status_id :: String.t()) :: Status.t()
  def get_status!(client, status_id), do: client |> get_status(status_id) |> Error.unwrap!()

  @doc "Lists the collections of the API root (section 5.1)."
  @spec list_collections(Client.t()) :: result([Collection.t()])
  defdelegate list_collections(client), to: V21

  @doc "Like `list_collections/1`, but raises `Deniro.Error`."
  @spec list_collections!(Client.t()) :: [Collection.t()]
  def list_collections!(client), do: client |> list_collections() |> Error.unwrap!()

  @doc """
  Gets a collection by its id or alias (section 5.2).

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> {:ok, collection} = Deniro.get_collection(client, "91a7b528-80eb-42ed-a74d-c6fbd5a26116")
      iex> {collection.can_read, collection.can_write}
      {true, false}
  """
  @spec get_collection(Client.t(), collection_id :: String.t()) :: result(Collection.t())
  defdelegate get_collection(client, collection_id), to: V21

  @doc "Like `get_collection/2`, but raises `Deniro.Error`."
  @spec get_collection!(Client.t(), collection_id :: String.t()) :: Collection.t()
  def get_collection!(client, collection_id),
    do: client |> get_collection(collection_id) |> Error.unwrap!()

  @doc """
  Gets one page of the objects of a collection, oldest first (section 5.4).

  Takes the [filters](#module-filters), and `:decoder` to replace that of the client.

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> types = fn object -> {:ok, object["type"]} end
      iex> {:ok, envelope} = Deniro.get_objects(client, "91a7b528-80eb-42ed-a74d-c6fbd5a26116", decoder: types)
      iex> envelope.objects
      ["indicator"]
  """
  @spec get_objects(Client.t(), collection_id :: String.t(), keyword()) :: result(Envelope.t())
  defdelegate get_objects(client, collection_id, options \\ []), to: V21

  @doc "Like `get_objects/3`, but raises `Deniro.Error`."
  @spec get_objects!(Client.t(), collection_id :: String.t(), keyword()) :: Envelope.t()
  def get_objects!(client, collection_id, options \\ []),
    do: client |> get_objects(collection_id, options) |> Error.unwrap!()

  @doc """
  Gets an object by its id (section 5.6).

  The result is an envelope, because `match: [version: :all]` can return many
  versions. Takes the options of `get_objects/3`, but only matches `:version`
  and `:spec_version`.
  """
  @spec get_object(Client.t(), collection_id :: String.t(), object_id :: String.t(), keyword()) ::
          result(Envelope.t())
  defdelegate get_object(client, collection_id, object_id, options \\ []), to: V21

  @doc "Like `get_object/4`, but raises `Deniro.Error`."
  @spec get_object!(Client.t(), collection_id :: String.t(), object_id :: String.t(), keyword()) ::
          Envelope.t()
  def get_object!(client, collection_id, object_id, options \\ []),
    do: client |> get_object(collection_id, object_id, options) |> Error.unwrap!()

  @doc """
  Gets the versions of an object (section 5.8).

  Takes the [filters](#module-filters), but only matches `:spec_version`.

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> id = "indicator--252c7c11-daf2-42bd-843b-be65edca9f61"
      iex> {:ok, page} = Deniro.get_object_versions(client, "91a7b528-80eb-42ed-a74d-c6fbd5a26116", id)
      iex> page.versions
      ["2016-11-03T12:30:59.000Z", "2016-11-03T12:31:00.000Z"]
  """
  @spec get_object_versions(
          Client.t(),
          collection_id :: String.t(),
          object_id :: String.t(),
          keyword()
        ) :: result(Versions.t())
  defdelegate get_object_versions(client, collection_id, object_id, options \\ []), to: V21

  @doc "Like `get_object_versions/4`, but raises `Deniro.Error`."
  @spec get_object_versions!(
          Client.t(),
          collection_id :: String.t(),
          object_id :: String.t(),
          keyword()
        ) :: Versions.t()
  def get_object_versions!(client, collection_id, object_id, options \\ []),
    do: client |> get_object_versions(collection_id, object_id, options) |> Error.unwrap!()

  @doc """
  Gets one page of metadata about the objects of a collection (section 5.3).

  Takes the [filters](#module-filters), which apply to the objects.

      iex> client = Deniro.Client.new(url: "https://example.com", api_root: "/api1/", req_options: [plug: {Req.Test, Deniro}])
      iex> {:ok, manifest} = Deniro.get_manifest(client, "91a7b528-80eb-42ed-a74d-c6fbd5a26116")
      iex> hd(manifest.objects).id
      "indicator--29aba82c-5393-42a8-9edb-6a2cb1df070b"
  """
  @spec get_manifest(Client.t(), collection_id :: String.t(), keyword()) :: result(Manifest.t())
  defdelegate get_manifest(client, collection_id, options \\ []), to: V21

  @doc "Like `get_manifest/3`, but raises `Deniro.Error`."
  @spec get_manifest!(Client.t(), collection_id :: String.t(), keyword()) :: Manifest.t()
  def get_manifest!(client, collection_id, options \\ []),
    do: client |> get_manifest(collection_id, options) |> Error.unwrap!()

  @doc """
  Streams the pages of a collection, oldest first, as `Deniro.Envelope` structs.

  Takes the options of `get_objects/3`. Pages are fetched when they are needed,
  so `Stream.take/2` stops the requests. For a stream of objects, use
  `Stream.flat_map(& &1.objects)`. To resume a stream later, see
  [Following a feed](#module-following-a-feed).

  Also takes these options, in milliseconds, which default to the client's:

    * `:page_interval` - the least time from the start of one page request to the start of
      the next, waited in the caller's process. Waits for retries in between do not count.
      Defaults to 0
    * `:max_retry_wait` - the most time the stream waits for retries, `Retry-After` and
      backoff together, or `:infinity`, the default. A retry that would wait longer is not
      made, and the error is `:retry_wait_exhausted`, with the error of the last attempt

  **Raises `Deniro.Error`** while it is consumed if a request fails. The pages before
  that one were already emitted.

  If a server has more pages but sends no `next`, the stream continues with `:added_after`
  set to `cursor/1` of the page, as section 3.5 describes, so the objects of the page's last
  instant come again. If the last date of a page is not later than the date before, that of
  the page before or, for the first page, `:added_after`, the error is `:pagination_loop`,
  with `cause: {:same_instant, date}`: either the page is all one instant and more of it may
  follow, which a larger `:limit` can get past, or the server ignores `added_after`. If there
  is no `date_added_last` either, the error is `:missing_cursor`. If the server repeats a
  page, or sends 10 in a row without objects, it is `:pagination_loop`.
  """
  @spec stream_objects(Client.t(), collection_id :: String.t(), keyword()) ::
          Enumerable.t(Envelope.t())
  defdelegate stream_objects(client, collection_id, options \\ []), to: V21

  @doc """
  Streams the pages of a manifest, as `Deniro.Manifest` structs.

  Takes the options of `get_manifest/3`, and `:page_interval` and `:max_retry_wait`.
  **Raises `Deniro.Error`** while it is consumed if a request fails, and follows pages as
  `stream_objects/3` does.
  """
  @spec stream_manifest(Client.t(), collection_id :: String.t(), keyword()) ::
          Enumerable.t(Manifest.t())
  defdelegate stream_manifest(client, collection_id, options \\ []), to: V21

  @doc """
  The value to save after a page, to resume a stream from it with `:added_after`: a
  microsecond before its `date_added_last`, or `nil` if the server sent no date.

  Objects added at that instant come again when the stream resumes, so deduplicate by
  `id` and version. See [Following a feed](#module-following-a-feed).

      iex> Deniro.cursor(%Deniro.Envelope{date_added_last: ~U[2026-01-01 00:00:00.000000Z]})
      ~U[2025-12-31 23:59:59.999999Z]
      iex> Deniro.cursor(%Deniro.Manifest{date_added_last: nil})
      nil
  """
  @spec cursor(Envelope.t() | Manifest.t()) :: DateTime.t() | nil
  def cursor(%{date_added_last: nil}), do: nil
  def cursor(%{date_added_last: %DateTime{} = last}), do: DateTime.add(last, -1, :microsecond)

  @doc """
  Adds objects to a collection (section 5.5).

  `objects` are maps or structs that `JSON` can encode, such as those of `stix`. The
  collection is its id, or a `Deniro.Collection`: one whose `can_write` is false is
  refused without a request, as `:not_writable`.

  A request is at most `max_content_length` bytes, so the objects are split into as many
  envelopes as needed, in order. Returns one `Deniro.Status` for each, which
  `await_status/3` can follow until it is complete, and `{:ok, []}` for no objects, without
  a request. An object that `JSON` cannot encode raises `ArgumentError`, with its index.

  Options:

    * `:max_content_length` - the largest request, in bytes. If it is not given, it is the
      API root's, which costs one more request

  An object that is too large on its own is `:request_too_large`, and nothing is sent. If an
  envelope fails, the next ones are not sent: if one was added before, the error is
  `:partial_write`, with the statuses of those added and the count of objects not sent. TAXII
  cannot undo an addition. A POST is retried only when the server cannot have processed it:
  429, 503 with `Retry-After`, a refused connection, or an HTTP/2 request it did not process.
  """
  @spec add_objects(Client.t(), Collection.t() | String.t(), [map()], keyword()) ::
          result([Status.t()])
  defdelegate add_objects(client, collection, objects, options \\ []), to: V21

  @doc "Like `add_objects/4`, but raises `Deniro.Error`."
  @spec add_objects!(Client.t(), Collection.t() | String.t(), [map()], keyword()) :: [Status.t()]
  def add_objects!(client, collection, objects, options \\ []),
    do: client |> add_objects(collection, objects, options) |> Error.unwrap!()

  @doc """
  Gets a status until it is complete, waiting longer between requests each time.

  Options, in milliseconds:

    * `:timeout` - how long to wait in all. Defaults to 2 minutes. Then the error is
      `:timeout`, with the last status, which `get_status/2` can follow later
    * `:interval` - the first wait. Defaults to 1 second. It doubles after each request
    * `:max_interval` - the longest wait. Defaults to 30 seconds

  Each wait is between half and all of the interval, so that clients do not poll together.
  A request that fails, after its retries, ends the wait with its error. A retry whose wait
  would end after the timeout is not made. The timeout is best effort: no wait passes it, but a
  request in progress is not stopped, so a slow server makes it end later.
  """
  @spec await_status(Client.t(), status_id :: String.t(), keyword()) :: result(Status.t())
  defdelegate await_status(client, status_id, options \\ []), to: V21

  @doc "Like `await_status/3`, but raises `Deniro.Error`."
  @spec await_status!(Client.t(), status_id :: String.t(), keyword()) :: Status.t()
  def await_status!(client, status_id, options \\ []),
    do: client |> await_status(status_id, options) |> Error.unwrap!()

  @doc """
  Deletes an object from a collection (section 5.7).

  Without a filter, every version of the object is deleted. Takes `match` with
  `:version` and `:spec_version`, as `get_object/4` does. The collection is its id, or a
  `Deniro.Collection`, as in `add_objects/4`. An object that is not there is `:not_found`.
  """
  @spec delete_object(
          Client.t(),
          Collection.t() | String.t(),
          object_id :: String.t(),
          keyword()
        ) :: :ok | {:error, Error.t()}
  defdelegate delete_object(client, collection, object_id, options \\ []), to: V21

  @doc "Like `delete_object/4`, but raises `Deniro.Error`."
  @spec delete_object!(
          Client.t(),
          Collection.t() | String.t(),
          object_id :: String.t(),
          keyword()
        ) ::
          :ok
  def delete_object!(client, collection, object_id, options \\ []),
    do: client |> delete_object(collection, object_id, options) |> Error.unwrap!()
end
