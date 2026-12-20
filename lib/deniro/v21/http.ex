defmodule Deniro.V21.HTTP do
  @moduledoc false
  # Every request goes through `get/3`.

  alias Deniro.{Client, Error, Retry}
  alias Deniro.V21.MediaType

  @doc "Gets a JSON object. Also returns the response, for its headers."
  @spec get(Client.t(), URI.t(), keyword()) ::
          {:ok, term(), Req.Response.t()} | {:error, Error.t()}
  def get(%Client{request: request}, %URI{path: path} = url, params \\ []) do
    request =
      request
      # A redirect could lead to plain HTTP, or take credentials to another host.
      |> Req.merge(url: url, params: params, decode_body: false, redirect: false)
      |> Req.Request.put_header("accept", MediaType.accept())

    :telemetry.span([:deniro, :request], %{path: path}, fn ->
      result = Req.get(request)
      {result, %{path: path, status: status(result)}}
    end)
    |> handle()
  end

  defp status({:ok, %Req.Response{status: status}}), do: status
  defp status({:error, _exception}), do: nil

  defp handle({:ok, %Req.Response{status: 200, body: body} = response}) do
    with :ok <- check_media_type(response),
         {:ok, value} <- decode_json(body),
         do: {:ok, value, response}
  end

  defp handle({:ok, %Req.Response{status: 400} = response}), do: refused(:bad_request, response)
  defp handle({:ok, %Req.Response{status: 401} = response}), do: refused(:unauthorized, response)
  defp handle({:ok, %Req.Response{status: 403} = response}), do: refused(:forbidden, response)
  defp handle({:ok, %Req.Response{status: 404} = response}), do: refused(:not_found, response)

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
