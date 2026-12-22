defmodule Deniro.V21.HTTP do
  @moduledoc false
  # Every request goes through `request/4`.

  alias Deniro.{Client, Clock, Error, Retry}
  alias Deniro.V21.MediaType

  require Logger

  @doc """
  Sends a request, with `Req` options such as `:params` or `:body`, and returns the
  response if the server accepted it.
  """
  @spec request(Client.t(), :get | :post | :delete, URI.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, Error.t()}
  def request(%Client{request: request, max_body_size: limit}, method, %URI{} = url, options) do
    metadata = %{method: method, host: url.host, path: url.path}

    retries =
      Map.new([:retry, :retry_delay, :max_retries, :retry_log_level], &{&1, option(request, &1)})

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
          redirect: false,
          # Retries are made here.
          retry: false
        ] ++ options
      )
      |> Req.Request.put_header("accept", MediaType.taxii())
      |> Req.Request.prepend_response_steps(deniro_body: &join_body/1)

    :telemetry.span([:deniro, :request], metadata, fn ->
      {result, attempts, exhausted} = attempt(request, retries, metadata, 1)
      outcome = result |> handle(method) |> exhausted(exhausted)
      {outcome, %{attempts: attempts}, Map.put(metadata, :status, status(result))}
    end)
  end

  # Those of `Req`, which its options do not hold.
  @defaults %{
    max_retries: 3,
    retry_log_level: :warning,
    receive_timeout: 15_000,
    request_timeout: :infinity
  }
  defp option(request, name), do: Req.Request.get_option(request, name, @defaults[name])

  # `result` is what `Req.request/1` returns, `answer` the response or exception in it.
  defp attempt(request, retries, metadata, attempt) do
    {_ok_or_error, answer} = result = request |> in_deadline() |> Req.request()

    case retry(request, retries, answer, attempt) do
      {:retry, delay} ->
        log_retry(retries, answer, delay, attempt)
        Clock.sleep(request, delay)

        with {counter, _max} <- Req.Request.get_private(request, :deniro_waits),
             do: :counters.add(counter, 1, delay)

        # A wait can end late, after the deadline: then the retry is not made.
        if in_time?(request, 0) do
          event = Map.merge(metadata, %{attempt: attempt + 1, status: status(result)})
          :telemetry.execute([:deniro, :request, :retry], %{delay: delay}, event)
          attempt(request, retries, metadata, attempt + 1)
        else
          {result, attempt, nil}
        end

      {:stop, exhausted} ->
        {result, attempt, exhausted}
    end
  end

  # A retry has to be wanted, be one of `:max_retries`, end before the deadline of
  # `Deniro.await_status/3`, and fit in the `:max_retry_wait` of a stream.
  defp retry(request, retries, answer, attempt) do
    # As `Req` counts them, for `:retry` functions written for it.
    counted = Req.Request.put_private(request, :req_retry_count, attempt - 1)

    with retry when retry not in [false, nil] <- retries.retry && retries.retry.(counted, answer),
         true <- attempt <= retries.max_retries,
         delay = delay(retry, retries.retry_delay, answer, attempt - 1),
         true <- in_time?(request, delay) do
      with {counter, max} <- Req.Request.get_private(request, :deniro_waits),
           waited = :counters.get(counter, 1),
           true <- max != :infinity and waited + delay > max,
           do: {:stop, %{waited: waited, max: max}},
           else: (_within -> {:retry, delay})
    else
      _no -> {:stop, nil}
    end
  end

  defp delay(true, option, answer, count), do: Retry.delay(option, answer, count)

  defp delay({:delay, delay}, _option, _answer, _count) when is_integer(delay) and delay >= 0,
    do: delay

  defp delay(other, _option, _answer, _count) do
    raise ArgumentError,
          "expected the :retry function to return a boolean or {:delay, milliseconds}, " <>
            "got: #{inspect(other)}"
  end

  # A request of `Deniro.await_status/3` gets the time left. The receive timeout bounds each
  # read, and the request timeout the response, checked between reads: a slow server can take
  # up to twice the time left. A clock tick can leave none since the deadline was checked.
  defp in_deadline(request) do
    case Req.Request.get_private(request, :deniro_deadline) do
      nil ->
        request

      deadline ->
        left = max(deadline - Clock.now(request), 0)

        Req.merge(
          request,
          for(
            name <- [:receive_timeout, :request_timeout],
            do: {name, min(option(request, name), left)}
          )
        )
    end
  end

  # A retry needs time left after its wait.
  defp in_time?(request, delay) do
    case Req.Request.get_private(request, :deniro_deadline) do
      nil -> true
      deadline -> Clock.now(request) + delay < deadline
    end
  end

  # Only the status or the kind of exception: the reason of one can hold a credential.
  defp log_retry(%{retry_log_level: false}, _answer, _delay, _attempt), do: :ok

  defp log_retry(%{retry_log_level: level, max_retries: max}, answer, delay, attempt) do
    got =
      case answer do
        %Req.Response{status: status} -> "response with status #{status}"
        %{__struct__: module} -> "exception #{inspect(module)}"
      end

    # As `Req` counts them: with the one to come.
    left = if max - attempt == 0, do: "1 attempt", else: "#{max - attempt + 1} attempts"
    Logger.log(level, "retry: got #{got}, will retry in #{delay}ms, #{left} left")
  end

  defp exhausted({:error, error}, %{} = cause),
    do: Error.new(:retry_wait_exhausted, cause: Map.put(cause, :error, error))

  defp exhausted(result, _cause), do: result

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
