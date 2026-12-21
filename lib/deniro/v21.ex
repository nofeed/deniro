defmodule Deniro.V21 do
  @moduledoc false
  # The endpoints of TAXII 2.1 (sections 4 and 5). `Deniro` documents them.

  alias Deniro.{
    ApiRoot,
    Client,
    Collection,
    Decoder,
    Discovery,
    Envelope,
    Error,
    Manifest,
    Options,
    Resource,
    Retry,
    Status,
    Timestamp,
    Versions
  }

  alias Deniro.V21.{Filters, HTTP, MediaType, Pages}

  @type result(resource) :: {:ok, resource} | {:error, Error.t()}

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

    options
    |> Pages.stream(&fetch_objects(client, collection_id, &1))
    |> Stream.map(&Decoder.decode_envelope(&1, decoder))
  end

  @spec stream_manifest(Client.t(), String.t(), keyword()) :: Enumerable.t(Manifest.t())
  def stream_manifest(client, collection_id, options),
    do: Pages.stream(options, &fetch_manifest(client, collection_id, &1))

  # The JSON around the objects of an envelope, with no comma yet.
  @envelope byte_size(~s({"objects":[]}))

  @spec add_objects(Client.t(), Collection.t() | String.t(), [map()], keyword()) ::
          result([Status.t()])
  def add_objects(client, collection, objects, options) do
    sized = encode(objects)
    options = Options.validate!(options, [:max_content_length])

    with {:ok, collection_id} <- writable(collection),
         [_ | _] <- sized,
         url = Client.endpoint_url(client, ["collections", collection_id, "objects"]),
         {:ok, limit} <- max_content_length(client, options[:max_content_length]),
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

    deadline = System.monotonic_time(:millisecond) + options[:timeout]

    poll(
      before(client, deadline),
      status_id,
      deadline,
      options[:interval],
      options[:max_interval]
    )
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

  defp max_content_length(_client, limit) when is_integer(limit) and limit > 0, do: {:ok, limit}

  defp max_content_length(client, nil) do
    with {:ok, %ApiRoot{max_content_length: limit}} <- get_api_root(client),
         do: server_limit(limit)
  end

  defp max_content_length(_client, _limit),
    do: raise(ArgumentError, "expected :max_content_length to be a positive integer")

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
  defp encode(objects) when is_list(objects) do
    for {object, index} <- Enum.with_index(objects) do
      unless is_map(object),
        do: raise(ArgumentError, "expected objects to be a list of maps or structs")

      json = encode_object(object, index)
      {json, IO.iodata_length(json)}
    end
  end

  defp encode(_objects),
    do: raise(ArgumentError, "expected objects to be a list of maps or structs")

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
    case Enum.find(sized, fn {_json, size} -> @envelope + size > limit end) do
      {json, _size} ->
        id = json |> IO.iodata_to_binary() |> JSON.decode!() |> Map.get("id")
        Error.new(:request_too_large, cause: %{id: id})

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
      remaining = deadline - System.monotonic_time(:millisecond)

      cond do
        status.status == "complete" ->
          {:ok, status}

        remaining <= 0 ->
          Error.new(:timeout, cause: %{status: status})

        true ->
          # Between half and all of the interval, so that clients do not poll together.
          half = div(interval, 2)
          Process.sleep(min(half + :rand.uniform(interval - half + 1) - 1, remaining))
          poll(client, status_id, deadline, min(interval * 2, max_interval), max_interval)
      end
    end
  end

  # A poll does not retry if the wait before the retry ends past the deadline. The wait
  # is the one `Req` would choose, so it is chosen here and passed to `Req`.
  defp before(%Client{request: request} = client, deadline) do
    case Req.Request.get_option(request, :retry) do
      retry when is_function(retry, 2) ->
        option = Req.Request.get_option(request, :retry_delay)
        retry = &retry_in_time(retry.(&1, &2), &1, &2, option, deadline)
        request = request |> Req.Request.drop_options([:retry_delay]) |> Req.merge(retry: retry)
        %{client | request: request}

      _not_a_function ->
        client
    end
  end

  defp retry_in_time(retry, request, result, option, deadline) do
    delay =
      case retry do
        true -> retry_delay(request, result, option)
        {:delay, delay} -> delay
        _no -> nil
      end

    delay && System.monotonic_time(:millisecond) + delay <= deadline && {:delay, delay}
  end

  # As `Req` chooses it: the `:retry_delay` option, or else the `Retry-After` of a 429 or
  # 503, or else 1, 2, 4 seconds and so on, less up to a tenth.
  defp retry_delay(request, result, option) do
    count = Req.Request.get_private(request, :req_retry_count, 0)

    case {option, result} do
      {delay, _result} when is_integer(delay) ->
        delay

      {delay, _result} when is_function(delay, 1) ->
        delay.(count)

      {nil, %Req.Response{status: status} = response} when status in [429, 503] ->
        case Retry.retry_after(response) do
          {:ok, delay} -> delay
          _none -> backoff(count)
        end

      {nil, _result} ->
        backoff(count)
    end
  end

  defp backoff(count), do: trunc(Integer.pow(2, count) * 1000 * (1 - 0.1 * :rand.uniform()))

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
