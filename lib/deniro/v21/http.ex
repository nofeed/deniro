defmodule Deniro.V21.HTTP do
  @moduledoc false
  # Every request goes through `request/4`.

  alias Deniro.{Client, Error, Retry}
  alias Deniro.V21.MediaType

  @doc """
  Sends a request, with `Req` options such as `:params` or `:body`, and returns the
  response if the server accepted it.
  """
  @spec request(Client.t(), :get | :post | :delete, URI.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, Error.t()}
  def request(%Client{request: request, max_body_size: limit}, method, %URI{} = url, options) do
    metadata = %{method: method, host: url.host, path: url.path}

    request =
      request
      |> Req.merge(
        [
          method: method,
          url: url,
          into: &collect(&1, &2, limit),
          decode_body: false,
          # A small compressed body could decompress to more than the limit.
          compressed: false,
          # A redirect could lead to plain HTTP, or take credentials to another host.
          redirect: false
        ] ++ options
      )
      |> Req.Request.put_header("accept", MediaType.taxii())
      |> Req.Request.prepend_response_steps(deniro_body: &join_body/1)

    :telemetry.span([:deniro, :request], metadata, fn ->
      result = Req.request(request)
      {result, Map.put(metadata, :status, status(result))}
    end)
    |> handle(method)
  end

  @doc "Decodes the JSON body of a response."
  @spec decode(Req.Response.t()) :: {:ok, term()} | {:error, Error.t()}
  def decode(%Req.Response{body: body} = response) do
    with :ok <- check_media_type(response), do: decode_json(body)
  end

  # Collects the body as a list to count its bytes against the limit, not for speed.
  # An integer is always less than `:infinity`.
  defp collect({:data, data}, {request, response}, limit) do
    size = Req.Response.get_private(response, :deniro_size, 0) + byte_size(data)

    if max(size, content_length(response)) > limit do
      {:halt, {request, Req.Response.put_private(%{response | body: ""}, :deniro_limit, limit)}}
    else
      response = Req.Response.put_private(response, :deniro_size, size)
      {:cont, {request, %{response | body: [response.body, data]}}}
    end
  end

  defp content_length(response) do
    with [value | _] <- Req.Response.get_header(response, "content-length"),
         {length, ""} <- Integer.parse(value) do
      length
    else
      _ -> 0
    end
  end

  # Runs before the other response steps, which expect a binary.
  defp join_body({request, response}),
    do: {request, %{response | body: IO.iodata_to_binary(response.body)}}

  defp status({:ok, %Req.Response{status: status}}), do: status
  defp status({:error, _exception}), do: nil

  defp handle({:ok, %Req.Response{private: %{deniro_limit: limit}, status: status}}, _method),
    do: Error.new(:response_too_large, status: status, cause: {:max_body_size, limit})

  # Adding objects is accepted with 202 (section 5.5), and deleting with 200 (section 5.7).
  # Servers also send the other codes of success, which are accepted too.
  defp handle({:ok, %Req.Response{status: status} = response}, method)
       when status == 200 or (status in [201, 202] and method == :post) or
              (status in [202, 204] and method == :delete),
       do: {:ok, response}

  defp handle({:ok, %Req.Response{status: 403} = response}, method)
       when method in [:post, :delete],
       do: refused(:not_writable, response)

  defp handle(result, _method), do: handle(result)

  defp handle({:ok, %Req.Response{status: 400} = response}), do: refused(:bad_request, response)
  defp handle({:ok, %Req.Response{status: 401} = response}), do: refused(:unauthorized, response)
  defp handle({:ok, %Req.Response{status: 403} = response}), do: refused(:forbidden, response)
  defp handle({:ok, %Req.Response{status: 404} = response}), do: refused(:not_found, response)

  defp handle({:ok, %Req.Response{status: 413} = response}),
    do: refused(:request_too_large, response)

  defp handle({:ok, %Req.Response{status: 422} = response}), do: refused(:unprocessable, response)

  # A TAXII 2.0 server does not know the media type that 2.1 clients accept.
  defp handle({:ok, %Req.Response{status: 406} = response}) do
    case check_media_type(response) do
      {:error, %Error{reason: :unsupported_taxii_version}} = error -> error
      _ -> refused(:not_acceptable, response)
    end
  end

  defp handle({:ok, %Req.Response{status: 416} = response}),
    do: refused(:range_not_satisfiable, response)

  defp handle({:ok, %Req.Response{status: 429} = response}), do: refused(:rate_limited, response)

  defp handle({:ok, %Req.Response{status: status} = response}) when status in 500..599,
    do: refused(:server_error, response)

  defp handle({:ok, %Req.Response{} = response}), do: refused(:http_error, response)

  # The value may be a credential that a step of the caller added.
  defp handle({:error, %{reason: {:invalid_header_value, name, _value}} = exception}) do
    Error.new(:transport,
      cause: %{exception | reason: {:invalid_header_value, name, :redacted}}
    )
  end

  defp handle({:error, exception}), do: Error.new(:transport, cause: exception)

  defp check_media_type(%Req.Response{status: status} = response) do
    content_type = response |> Req.Response.get_header("content-type") |> List.first()

    with {:error, reason} <- MediaType.check(content_type),
         do: Error.new(reason, status: status, cause: content_type)
  end

  defp decode_json(body) do
    with {:error, reason} <- JSON.decode(body), do: Error.new(:invalid_json, cause: reason)
  end

  defp refused(reason, %Req.Response{status: status, body: body} = response) do
    error = %Error{reason: reason, status: status, retry_after: retry_after(response)}

    case JSON.decode(body) do
      {:ok, message} -> {:error, Error.put_server_message(error, message)}
      {:error, _not_json} -> {:error, error}
    end
  end

  defp retry_after(response) do
    case Retry.retry_after(response) do
      {:ok, delay} -> delay
      _ -> nil
    end
  end
end
