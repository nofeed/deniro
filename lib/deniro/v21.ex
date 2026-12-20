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
    Resource,
    Status,
    Timestamp,
    Versions
  }

  alias Deniro.V21.{Filters, HTTP, Pages}

  @type result(resource) :: {:ok, resource} | {:error, Error.t()}

  @spec discover(Client.t()) :: result(Discovery.t())
  def discover(client) do
    with {:ok, map, _response} <- HTTP.get(client, Client.discovery_url(client)),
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

  defp check_paging(%{more: true, next: next}) when not is_binary(next) and next != nil,
    do: Resource.invalid("page")

  defp check_paging(_page), do: :ok

  defp get(client, segments, params \\ []),
    do: HTTP.get(client, Client.endpoint_url(client, segments), params)

  defp date_header(response, name) do
    with [value | _] <- Req.Response.get_header(response, name),
         {:ok, datetime} <- Timestamp.parse(value) do
      datetime
    else
      _ -> nil
    end
  end
end
