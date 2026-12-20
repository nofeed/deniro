defmodule Deniro.Client do
  @moduledoc """
  How to reach a TAXII server: its URL, API root and credentials.

  A client is a plain struct, built once. Its `inspect/1` output shows no credentials:

      iex> Deniro.Client.new(
      ...>   url: "https://taxii.example.com",
      ...>   api_root: "/api1/",
      ...>   auth: {:basic, "nicholas", "secret"}
      ...> )
      #Deniro.Client<url: "https://taxii.example.com", api_root: "/api1/", ...>

  ## API roots

  Every function but `Deniro.discover/1` needs an `:api_root`, in either form that
  discovery returns: relative to `:url`, or a full URL. To use one that was
  discovered, update the struct:

      iex> client = Deniro.Client.new(url: "https://taxii.example.com")
      iex> %{client | api_root: "/api2/"}
      #Deniro.Client<url: "https://taxii.example.com", api_root: "/api2/", ...>

  A server can advertise API roots on other hosts. The client sends its credentials to
  whatever `:api_root` it has, so check the host of a full URL first.
  """

  alias Deniro.{Decoder, Options, Retry}

  @enforce_keys [:url, :request]
  defstruct [:url, :api_root, :decoder, :request]

  @typedoc """
  The credentials to send.

    * `{:basic, user, password}` - HTTP Basic, the scheme the specification requires
    * `{:bearer, token}` - a bearer token
    * `{:header, name, value}` - an API key in a custom header
    * `{:mtls, options}` - a client certificate, as `t::ssl.tls_client_option/0` options
      such as `:certfile` and `:keyfile`
  """
  @type auth ::
          {:basic, user :: String.t(), password :: String.t()}
          | {:bearer, token :: String.t()}
          | {:header, name :: String.t(), value :: String.t()}
          | {:mtls, keyword()}

  @type t :: %__MODULE__{
          url: String.t(),
          api_root: String.t() | nil,
          decoder: Decoder.t() | nil,
          request: Req.Request.t()
        }

  @user_agent "deniro/#{Mix.Project.config()[:version]}"

  @doc """
  Builds a client. Raises `ArgumentError` if an option is not valid.

    * `:url` (required) - the server, such as `"https://taxii.example.com"`. It has to be
      HTTPS, as the specification requires, unless the host is `localhost`, `127.0.0.1` or
      `::1`. The same goes for an `:api_root` that is a full URL
    * `:api_root` - the API root to use
    * `:auth` - see `t:auth/0`
    * `:decoder` - a `Deniro.Decoder` for the objects of envelopes
    * `:max_retry_after` - the longest `Retry-After` to wait for, in milliseconds.
      A response that asks for more is an error, with the wait in `retry_after`.
      Defaults to 60 seconds
    * `:req_options` - options for `Req.new/1`, except `:redirect`. Redirects are never
      followed: they are errors, with their `status`

  `Req` retries requests that fail in a way that may be temporary, 3 times by default. To
  change that, pass its `:max_retries`, `:retry_delay` or `:retry` in `:req_options`.

  For any other authentication scheme, pass a `Req` plugin that adds a request step:

      sign = fn request -> Req.Request.append_request_steps(request, sign: &MyApp.sign/1) end
      Deniro.Client.new(url: url, req_options: [plugins: [sign]])
  """
  @spec new(keyword()) :: t()
  def new(options) do
    options =
      Options.validate!(options, [
        :url,
        :api_root,
        :auth,
        :decoder,
        max_retry_after: to_timeout(second: 60),
        req_options: []
      ])

    %__MODULE__{
      url: validate_url!(options[:url]),
      api_root: options[:api_root],
      decoder: options[:decoder],
      request: options |> request() |> authenticate(options[:auth])
    }
  end

  @doc false
  @spec discovery_url(t()) :: URI.t()
  def discovery_url(%__MODULE__{url: url}), do: URI.merge(url, "/taxii2/")

  # The URL of an endpoint of the API root. All of them end in a slash (section 3.1).
  @doc false
  @spec endpoint_url(t(), [String.t()]) :: URI.t()
  def endpoint_url(%__MODULE__{api_root: nil}, _segments) do
    raise ArgumentError, "the client has no :api_root, see Deniro.discover/1"
  end

  def endpoint_url(%__MODULE__{url: url, api_root: api_root}, segments) do
    path = Enum.map_join(segments, &"#{encode_segment!(&1)}/")
    url |> URI.merge(api_root) |> check_secure!() |> URI.append_path("/" <> path)
  end

  # Escaping does not help here: servers read an escaped ".." as "..".
  defp encode_segment!(segment) when segment in ["", ".", ".."],
    do: raise(ArgumentError, "#{inspect(segment)} is not an identifier")

  defp encode_segment!(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  defp validate_url!(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, uri} ->
        check_secure!(uri)
        url

      {:error, _part} ->
        raise ArgumentError, "expected :url to be an HTTPS URL"
    end
  end

  defp validate_url!(_url), do: raise(ArgumentError, "expected :url to be a string")

  defp check_secure!(%URI{userinfo: info}) when info != nil,
    do: raise(ArgumentError, "URLs cannot have credentials, pass them as :auth")

  defp check_secure!(%URI{host: host}) when host in [nil, ""],
    do: raise(ArgumentError, "expected a URL with a host, such as https://example.com")

  defp check_secure!(%URI{scheme: "https"} = uri), do: uri

  defp check_secure!(%URI{scheme: "http", host: host} = uri)
       when host in ["localhost", "127.0.0.1", "::1"],
       do: uri

  defp check_secure!(%URI{}),
    do: raise(ArgumentError, "TAXII needs HTTPS, plain HTTP is only for servers on this computer")

  defp request(options) do
    max_retry_after = options[:max_retry_after]

    Req.new(
      [
        user_agent: @user_agent,
        retry: fn _request, result -> Retry.retry?(result, max_retry_after) end
      ],
      options[:req_options]
    )
  end

  defp authenticate(request, nil), do: request

  defp authenticate(request, {:basic, user, password})
       when is_binary(user) and is_binary(password),
       do: Req.merge(request, auth: {:basic, "#{user}:#{password}"})

  defp authenticate(request, {:bearer, token}) when is_binary(token),
    do: Req.merge(request, auth: {:bearer, token})

  defp authenticate(request, {:header, name, value}) when is_binary(name) and is_binary(value),
    do: Req.merge(request, headers: [{name, value}])

  defp authenticate(request, {:mtls, options}) when is_list(options) do
    connect_options =
      request
      |> Req.Request.get_option(:connect_options, [])
      |> Keyword.update(:transport_opts, options, &Keyword.merge(&1, options))

    Req.merge(request, connect_options: connect_options)
  end

  # The value may hold a secret, so it is not shown.
  defp authenticate(_request, _auth),
    do: raise(ArgumentError, "invalid :auth, see t:Deniro.Client.auth/0")

  defimpl Inspect do
    import Inspect.Algebra

    # Shows no credentials, not even those put in a URL by mistake.
    def inspect(%{url: url, api_root: api_root}, opts) do
      concat([
        "#Deniro.Client<url: ",
        to_doc(redact(url), opts),
        ", api_root: ",
        to_doc(redact(api_root), opts),
        ", ...>"
      ])
    end

    defp redact(url), do: if(to_string(url) =~ "@", do: "[redacted]", else: url)
  end
end
