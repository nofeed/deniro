defmodule Deniro.V21 do
  @moduledoc false
  # The endpoints of TAXII 2.1 (sections 4 and 5). `Deniro` documents them.

  alias Deniro.{
    ApiRoot,
    Client,
    Clock,
    Collection,
    Decoder,
    Discovery,
    Envelope,
    Error,
    Manifest,
    Options,
    Resource,
    Status,
    Timestamp,
    Versions
  }

  alias Deniro.V21.{Filters, HTTP, MediaType, Pages}

  @type result(resource) :: {:ok, resource} | {:error, Error.t()}

  @spec open(String.t(), keyword()) :: result(Client.t())
  def open(url, options) do
    client = Client.open!(url, options)
    %URI{path: path} = url = URI.parse(client.url)
    url = if path in [nil, "", "/"], do: Client.discovery_url(client), else: url

    with {:ok, value, _response} <- get_url(client, url) do
      if discovery?(value),
        do: open_default(client, url, value),
        else: client |> Client.put_api_root(URI.to_string(url)) |> check_api_root(value)
    end
  end

  # The default API root is requested to check it, rather than fail on the first poll.
  defp open_default(client, url, %{"default" => default})
       when is_binary(default) and default != "" do
    with {:ok, client} <- put_default(client, url, default),
         {:ok, value, _response} <- get(client, []),
         do: check_api_root(client, value)
  end

  defp open_default(_client, _url, %{"default" => default}) when default not in [nil, ""],
    do: Error.new(:invalid_api_root, cause: %{api_root: default})

  defp open_default(_client, url, discovery) do
    api_roots =
      for root when is_binary(root) <- List.wrap(discovery["api_roots"]),
          do: url |> URI.merge(root) |> without_userinfo()

    Error.new(:no_default_api_root, cause: %{api_roots: api_roots})
  end

  # Every request would carry a longer one. Its cause is cut on a UTF-8 boundary, which
  # JSON strings are.
  defp put_default(_client, _url, default) when byte_size(default) > 2048 do
    url = default |> URI.parse() |> without_userinfo()
    head = binary_part(url, 0, min(byte_size(url), 200))
    head = with {:incomplete, valid, _rest} <- :unicode.characters_to_binary(head), do: valid
    Error.new(:invalid_api_root, cause: %{api_root: head})
  end

  # The credentials do not go to another scheme, host or port, which wins over a URL
  # that cannot be used in itself: malformed, not secure, or with a query or a fragment.
  defp put_default(client, url, default) do
    uri = url |> URI.merge(default) |> Client.with_slash()
    usable? = match?({:ok, _uri}, URI.new(default)) and uri.query == nil and uri.fragment == nil

    case {Client.api_root_uri(client, uri), usable?} do
      {{:error, :elsewhere, _message}, _usable?} ->
        Error.new(:api_root_elsewhere, cause: %{api_root: without_userinfo(uri)})

      {{:ok, _checked}, true} ->
        {:ok, Client.put_api_root(client, URI.to_string(uri))}

      _invalid ->
        Error.new(:invalid_api_root, cause: %{api_root: without_userinfo(uri)})
    end
  end

  # A server can send credentials in a URL, which errors do not show.
  defp without_userinfo(uri), do: URI.to_string(%{uri | userinfo: nil})

  defp check_api_root(client, value) do
    cond do
      not api_root?(value) ->
        Error.new(:not_taxii_endpoint, cause: %{url: client.api_root})

      Enum.any?(value["versions"], &MediaType.taxii_2_1?/1) ->
        {:ok, client}

      true ->
        Error.new(:unsupported_taxii_version, cause: value["versions"])
    end
  end

  # Both are required in an API root, and discovery has neither (sections 4.1.1 and
  # 4.2.1). MITRE's `max_content_length` is a string.
  defp api_root?(%{"versions" => versions, "max_content_length" => max}),
    do: is_list(versions) and max != nil

  defp api_root?(_value), do: false

  defp discovery?(%{"title" => title} = value), do: is_binary(title) and not api_root?(value)
  defp discovery?(_value), do: false

  @spec discover(Client.t()) :: result(Discovery.t())
  def discover(client) do
    with {:ok, map, _response} <- get_url(client, Client.discovery_url(client)),
         do: Discovery.from_map(map)
  end

  @spec get_api_root(Client.t()) :: result(ApiRoot.t())
  def get_api_root(client) do
    with {:ok, map, _response} <- get(client, []), do: ApiRoot.from_map(map)
  end

  @spec get_status(Client.t(), String.t()) :: result(Status.t())
  def get_status(client, status_id) do
    with {:ok, map, _response} <- get(client, ["status", status_id]), do: Status.from_map(map)
  end

  @spec list_collections(Client.t()) :: result([Collection.t()])
  def list_collections(client) do
    case get(client, ["collections"]) do
      {:ok, %{} = map, _response} ->
        Resource.decode_list(map["collections"], &Collection.from_map/1)

      {:ok, _value, _response} ->
        Resource.invalid("collections")

      {:error, error} ->
        {:error, error}
    end
  end

  @spec get_collection(Client.t(), String.t()) :: result(Collection.t())
  def get_collection(client, collection_id) do
    with {:ok, map, _response} <- get(client, ["collections", collection_id]),
         do: Collection.from_map(map)
  end

  @spec get_objects(Client.t(), String.t(), keyword()) :: result(Envelope.t())
  def get_objects(client, collection_id, options),
    do: get_decoded(client, options, &fetch_objects(client, collection_id, &1))

  @spec get_object(Client.t(), String.t(), String.t(), keyword()) :: result(Envelope.t())
  def get_object(client, collection_id, object_id, options) do
    get_decoded(
      client,
      options,
      &fetch_page(
        client,
        ["collections", collection_id, "objects", object_id],
        Filters.to_params(&1, [:version, :spec_version]),
        fn map -> Envelope.from_map(map) end
      )
    )
  end

  @spec get_object_versions(Client.t(), String.t(), String.t(), keyword()) :: result(Versions.t())
  def get_object_versions(client, collection_id, object_id, options) do
    client
    |> fetch_page(
      ["collections", collection_id, "objects", object_id, "versions"],
      Filters.to_params(options, [:spec_version]),
      &Versions.from_map/1
    )
    |> without_body()
  end

  @spec get_manifest(Client.t(), String.t(), keyword()) :: result(Manifest.t())
  def get_manifest(client, collection_id, options),
    do: client |> fetch_manifest(collection_id, options) |> without_body()

  @spec stream_objects(Client.t(), String.t(), keyword()) :: Enumerable.t(Envelope.t())
  def stream_objects(client, collection_id, options) do
    {decoder, options} = pop_decoder(client, options)

    client
    |> Pages.stream(options, &fetch_objects(&1, collection_id, &2))
    |> Stream.map(&Decoder.decode_envelope(&1, decoder))
  end

  @spec stream_manifest(Client.t(), String.t(), keyword()) :: Enumerable.t(Manifest.t())
  def stream_manifest(client, collection_id, options),
    do: Pages.stream(client, options, &fetch_manifest(&1, collection_id, &2))

  # The JSON around the objects of an envelope, with no comma yet.
  @envelope byte_size(~s({"objects":[]}))

  @spec add_objects(Client.t(), Collection.t() | String.t(), [map()], keyword()) ::
          result([Status.t()])
  def add_objects(client, collection, objects, options) do
    sized = encode(objects)
    options = Options.validate!(options, [:max_content_length])
    limit = options[:max_content_length]

    unless limit == nil or (is_integer(limit) and limit > 0),
      do: raise(ArgumentError, "expected :max_content_length to be a positive integer")

    with {:ok, collection_id} <- writable(collection),
         [_ | _] <- sized,
         url = Client.endpoint_url(client, ["collections", collection_id, "objects"]),
         {:ok, limit} <- max_content_length(client, limit),
         {:ok, envelopes} <- split(sized, limit) do
      post(client, url, envelopes, [])
    else
      [] -> {:ok, []}
      {:error, error} -> {:error, error}
    end
  end

  @spec await_status(Client.t(), String.t(), keyword()) :: result(Status.t())
  def await_status(client, status_id, options) do
    options =
      Options.validate!(options, timeout: 120_000, interval: 1_000, max_interval: 30_000)

    for {name, value} <- options,
        not (is_integer(value) and value > 0),
        do: raise(ArgumentError, "expected #{inspect(name)} to be a positive integer")

    # Retries end before the deadline too.
    deadline = Clock.now(client.request) + options[:timeout]

    client = %{
      client
      | request: Req.Request.put_private(client.request, :deniro_deadline, deadline)
    }

    poll(client, status_id, deadline, options[:interval], options[:max_interval])
  end

  @spec delete_object(Client.t(), Collection.t() | String.t(), String.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def delete_object(client, collection, object_id, options) do
    params =
      options |> Options.validate!([:match]) |> Filters.to_params([:version, :spec_version])

    with {:ok, collection_id} <- writable(collection),
         url = Client.endpoint_url(client, ["collections", collection_id, "objects", object_id]),
         {:ok, _response} <- HTTP.request(client, :delete, url, params: params),
         do: :ok
  end

  defp writable(%Collection{can_write: false}), do: Error.new(:not_writable)
  defp writable(%Collection{id: id}), do: {:ok, id}
  defp writable(collection_id), do: {:ok, collection_id}

  defp max_content_length(_client, limit) when is_integer(limit), do: {:ok, limit}

  defp max_content_length(client, nil) do
    with {:ok, %ApiRoot{max_content_length: limit}} <- get_api_root(client),
         do: server_limit(limit)
  end

  # An API root keeps it as sent, and MITRE's sends a string.
  defp server_limit(limit) when is_integer(limit) and limit > 0, do: {:ok, limit}

  defp server_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {limit, ""} when limit > 0 -> {:ok, limit}
      _ -> Resource.invalid("api-root")
    end
  end

  defp server_limit(_limit), do: Resource.invalid("api-root")

  # Each object as JSON, with its size.
  defp encode(objects) do
    unless is_list(objects) and Enum.all?(objects, &is_map/1),
      do: raise(ArgumentError, "expected objects to be a list of maps or structs")

    for {object, index} <- Enum.with_index(objects) do
      json = encode_object(object, index)
      {json, IO.iodata_length(json)}
    end
  end

  # The object is left out of the message: it can hold anything.
  defp encode_object(object, index) do
    JSON.encode_to_iodata!(object)
  rescue
    _error in [Protocol.UndefinedError, ErlangError] ->
      reraise ArgumentError,
              "the object at index #{index} cannot be encoded as JSON",
              __STACKTRACE__
  end

  # Fills each envelope with as many objects as fit, in order. An object that is too
  # large on its own fails the call before anything is sent.
  defp split(sized, limit) do
    case Enum.find_index(sized, fn {_json, size} -> @envelope + size > limit end) do
      index when is_integer(index) ->
        {json, _size} = Enum.at(sized, index)
        id = json |> IO.iodata_to_binary() |> JSON.decode!() |> Map.get("id")
        Error.new(:request_too_large, cause: %{id: id, index: index})

      nil ->
        {:ok, Enum.chunk_while(sized, {[], @envelope - 1}, &fill(&1, &2, limit), &close/1)}
    end
  end

  defp fill({json, size}, {jsons, total}, limit) when jsons != [] and total + 1 + size > limit,
    do: {:cont, Enum.reverse(jsons), {[json], @envelope + size}}

  defp fill({json, size}, {jsons, total}, _limit), do: {:cont, {[json | jsons], total + 1 + size}}

  defp close({[], _total}), do: {:cont, nil}
  defp close({jsons, _total}), do: {:cont, Enum.reverse(jsons), nil}

  defp post(_client, _url, [], statuses), do: {:ok, Enum.reverse(statuses)}

  defp post(client, url, [jsons | rest], statuses) do
    case post_envelope(client, url, jsons) do
      {:ok, status} ->
        post(client, url, rest, [status | statuses])

      {:error, error} when statuses == [] ->
        {:error, error}

      {:error, error} ->
        unsent = rest |> Enum.map(&length/1) |> Enum.sum()

        Error.new(:partial_write,
          cause: %{statuses: Enum.reverse(statuses), unsent: unsent, error: error}
        )
    end
  end

  defp post_envelope(client, url, jsons) do
    body = IO.iodata_to_binary([~s({"objects":[), Enum.intersperse(jsons, ","), "]}"])
    headers = [{"content-type", MediaType.taxii()}]

    with {:ok, response} <- HTTP.request(client, :post, url, body: body, headers: headers),
         {:ok, map} <- HTTP.decode(response),
         do: Status.from_map(map)
  end

  defp poll(client, status_id, deadline, interval, max_interval) do
    with {:ok, status} <- get_status(client, status_id) do
      remaining = deadline - Clock.now(client.request)

      cond do
        status.status == "complete" ->
          {:ok, status}

        remaining <= 0 ->
          Error.new(:timeout, cause: %{status: status})

        true ->
          # Between half and all of the interval, so that clients do not poll together.
          half = div(interval, 2)

          Clock.sleep(
            client.request,
            min(half + :rand.uniform(interval - half + 1) - 1, remaining)
          )

          poll(client, status_id, deadline, min(interval * 2, max_interval), max_interval)
      end
    end
  end

  defp get_decoded(client, options, fetch) do
    {decoder, options} = pop_decoder(client, options)

    with {:ok, envelope} <- options |> fetch.() |> without_body(),
         do: {:ok, Decoder.decode_envelope(envelope, decoder)}
  end

  defp pop_decoder(client, options) do
    {decoder, options} = Keyword.pop(options, :decoder, client.decoder)
    {Decoder.validate!(decoder), options}
  end

  defp fetch_objects(client, collection_id, options),
    do: fetch_collection(client, collection_id, "objects", options, &Envelope.from_map/1)

  defp fetch_manifest(client, collection_id, options),
    do: fetch_collection(client, collection_id, "manifest", options, &Manifest.from_map/1)

  defp fetch_collection(client, collection_id, name, options, from_map) do
    params = Filters.to_params(options, [:id, :type, :version, :spec_version])
    fetch_page(client, ["collections", collection_id, name], params, from_map)
  end

  defp without_body({:ok, {page, _body}}), do: {:ok, page}
  defp without_body({:error, error}), do: {:error, error}

  # Also returns the body, which `Pages` needs to recognise a page that repeats.
  defp fetch_page(client, segments, params, from_map) do
    with {:ok, map, response} <- get(client, segments, params),
         {:ok, page} <- from_map.(map),
         :ok <- check_paging(page) do
      page = %{
        page
        | date_added_first: date_header(response, "x-taxii-date-added-first"),
          date_added_last: date_header(response, "x-taxii-date-added-last")
      }

      {:ok, {page, response.body}}
    end
  end

  # A wrong type would end a stream early, or break its next request.
  defp check_paging(%{more: more}) when not is_boolean(more), do: Resource.invalid("page")

  defp check_paging(%{next: next}) when not is_binary(next) and next != nil,
    do: Resource.invalid("page")

  defp check_paging(_page), do: :ok

  defp get(client, segments, params \\ []),
    do: get_url(client, Client.endpoint_url(client, segments), params)

  # Also returns the response, for its headers.
  defp get_url(client, url, params \\ []) do
    with {:ok, response} <- HTTP.request(client, :get, url, params: params),
         {:ok, value} <- HTTP.decode(response),
         do: {:ok, value, response}
  end

  defp date_header(response, name) do
    with [value | _] <- Req.Response.get_header(response, name),
         {:ok, datetime} <- Timestamp.parse(value) do
      datetime
    else
      _ -> nil
    end
  end
end
