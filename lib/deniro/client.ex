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
  discovered, call `put_api_root/2`:

      iex> client = Deniro.Client.new(url: "https://taxii.example.com")
      iex> Deniro.Client.put_api_root(client, "/api2/")
      #Deniro.Client<url: "https://taxii.example.com", api_root: "/api2/", ...>

  A server can advertise API roots on other hosts. A client only sends its credentials to
  the scheme, host and port of its `:url`, and raises `ArgumentError` for any other API
  root. To use one, build a client for that host, with the credentials meant for it.

  ## Changing a client

  Build a new client to change anything but the API root. Updating `:url` in the struct
  neither validates it nor rebuilds the rest of the client.
  """

  alias Deniro.{Auth, Decoder, Options, Retry}

  @enforce_keys [:url, :request]
  defstruct [:url, :api_root, :decoder, :request, :max_body_size, :page_interval, :max_retry_wait]

  @typedoc """
  The credentials to send.

    * `{:basic, user, password}` - HTTP Basic, the scheme the specification requires
    * `{:bearer, token}` - a bearer token
    * `{:header, name, value}` - an API key in a custom header
    * `{:mtls, options}` - a client certificate, as `t::ssl.tls_client_option/0` options
      such as `:certfile` and `:keyfile`. Prefer `:keyfile` to `:key`: `inspect/1` of the
      client's `request` shows a raw `:key`, and what is in `:certs_keys`, but no `:password`

  Values cannot have control characters, such as the newline at the end of a file, nor
  start or end with whitespace.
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
          request: Req.Request.t(),
          max_body_size: pos_integer() | :infinity,
          page_interval: non_neg_integer(),
          max_retry_wait: non_neg_integer() | :infinity
        }

  @user_agent "deniro/#{Mix.Project.config()[:version]}"

  @doc """
  Builds a client. Raises `ArgumentError` if an option is not valid.

    * `:url` (required) - the server, such as `"https://taxii.example.com"`. It has to be
      HTTPS, as the specification requires, unless the host is `localhost`, `127.0.0.1` or
      `::1`. If its path ends in `/taxii2` or `/taxii2/` after a prefix, such as
      `/taxii/taxii2`, `Deniro.discover/1` requests it as given. Otherwise it requests
      `/taxii2/` on that host, as the specification says
    * `:api_root` - the API root to use, on the same scheme, host and port as `:url`
    * `:auth` - see `t:auth/0`. Also takes a list, such as
      `[{:mtls, options}, {:basic, user, password}]`, with at most one of each kind, and
      only one that sets the `authorization` header
    * `:decoder` - a `Deniro.Decoder` for the objects of envelopes
    * `:max_retry_after` - the longest `Retry-After` to wait for, in milliseconds.
      A response that asks for more is an error, with the wait in `retry_after`.
      Defaults to 60 seconds
    * `:page_interval` and `:max_retry_wait` - the defaults of the streams'
      options, see `Deniro.stream_objects/3`
    * `:max_body_size` - the largest response body to accept, in bytes, or `:infinity`. A
      larger one is an error, `:response_too_large`. Defaults to 128 MB (134,217,728 bytes).
      Reading a page takes about 10 times its size in memory at its peak, and about 20 times
      with `Deniro.Decoder.Stix`
    * `:req_options` - options for `Req.new/1`. These cannot be changed:
      * `:redirect` - redirects are never followed: they are errors, with their `status`
      * `:compressed` - responses are never compressed, because a small one could decompress
        to more than `:max_body_size`
      * `:into` and `:decode_body` - the client collects and decodes the body itself

  Requests that fail in a way that may be temporary are retried 3 times by default. To
  change that, pass the options of `Req` in `:req_options`, which deniro applies itself:

    * `:max_retries` - a non-negative integer
    * `:retry_delay` - the wait in milliseconds, or a function of the retry count (0, 1, …)
      that returns it
    * `:retry` - a function of the request and the response or exception, which returns
      a boolean or `{:delay, milliseconds}`, or `false` for no retries. The atoms of
      `Req`, such as `:transient`, raise `ArgumentError`
    * `:retry_log_level` - the level of the log line for each retry, or `false`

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
        max_body_size: 128 * 1024 * 1024,
        page_interval: 0,
        max_retry_wait: :infinity,
        req_options: []
      ])

    unless is_integer(options[:max_retry_after]) and options[:max_retry_after] >= 0,
      do: raise(ArgumentError, "expected :max_retry_after to be a non-negative integer")

    unless options[:max_body_size] == :infinity or
             (is_integer(options[:max_body_size]) and options[:max_body_size] > 0),
           do:
             raise(ArgumentError, "expected :max_body_size to be a positive integer or :infinity")

    client = %__MODULE__{
      url: validate_url!(options[:url]),
      decoder: Decoder.validate!(options[:decoder]),
      request: options |> request() |> Auth.add(options[:auth]),
      max_body_size: options[:max_body_size],
      page_interval: check_page_interval!(options[:page_interval]),
      max_retry_wait: check_max_retry_wait!(options[:max_retry_wait])
    }

    if options[:api_root] == nil, do: client, else: put_api_root(client, options[:api_root])
  end

  @doc """
  Sets the API root, such as one that `Deniro.discover/1` returned.

  Raises `ArgumentError` if it is not on the scheme, host and port of the client's `:url`.

      iex> client = Deniro.Client.new(url: "https://taxii.example.com")
      iex> Deniro.Client.put_api_root(client, "https://other.example.net/api1/")
      ** (ArgumentError) the API root is on another host; build a Deniro.Client for that host
  """
  @spec put_api_root(t(), String.t()) :: t()
  def put_api_root(%__MODULE__{} = client, api_root) when is_binary(api_root) do
    api_root_uri!(client, api_root)
    %{client | api_root: api_root}
  end

  def put_api_root(%__MODULE__{}, _api_root),
    do: raise(ArgumentError, "expected :api_root to be a string")

  # The options of streams, which they also take for one call.
  @doc false
  @spec check_page_interval!(term()) :: non_neg_integer()
  def check_page_interval!(interval) when is_integer(interval) and interval >= 0, do: interval

  def check_page_interval!(_interval),
    do: raise(ArgumentError, "expected :page_interval to be a non-negative integer")

  @doc false
  @spec check_max_retry_wait!(term()) :: non_neg_integer() | :infinity
  def check_max_retry_wait!(max) when (is_integer(max) and max >= 0) or max == :infinity,
    do: max

  def check_max_retry_wait!(_max),
    do: raise(ArgumentError, "expected :max_retry_wait to be a non-negative integer or :infinity")

  # For `Deniro.open/2`, whose URL can be discovery or an API root.
  @doc false
  @spec open!(term(), keyword()) :: t()
  def open!(url, options) do
    for name <- [:url, :api_root], Keyword.has_key?(options, name) do
      raise ArgumentError,
            "Deniro.open/2 takes the URL as its first argument and finds the API root, " <>
              "so #{inspect(name)} is not an option"
    end

    uri = url |> validate_url!() |> URI.parse()

    unless uri.query == nil and uri.fragment == nil,
      do: raise(ArgumentError, "a TAXII URL cannot have a query or a fragment")

    # The URL as given, which has no query or fragment to come after the slash.
    new([{:url, if(with_slash(uri) == uri, do: url, else: url <> "/")} | options])
  end

  @doc false
  @spec discovery_url(t()) :: URI.t()
  def discovery_url(%__MODULE__{url: url}) do
    uri = url |> URI.parse() |> check_secure!()
    if taxii2_under_prefix?(uri.path), do: uri, else: URI.merge(uri, "/taxii2/")
  end

  # TAXII endpoints end in a slash (section 3.1), and servers redirect without it, which
  # a client does not follow. A path that is empty is the host's.
  @doc false
  @spec with_slash(URI.t()) :: URI.t()
  def with_slash(%URI{path: path} = uri) do
    if path in [nil, ""] or String.ends_with?(path, "/") or taxii2_under_prefix?(path),
      do: uri,
      else: %{uri | path: path <> "/"}
  end

  # Some servers have discovery under a prefix, such as ThreatConnect, which has no final
  # slash. At the root of a host there is one.
  defp taxii2_under_prefix?(path),
    do: path != "/taxii2" and String.ends_with?(path || "", ["/taxii2", "/taxii2/"])

  # The URL of an endpoint of the API root. All of them end in a slash (section 3.1).
  @doc false
  @spec endpoint_url(t(), [String.t()]) :: URI.t()
  def endpoint_url(%__MODULE__{api_root: nil}, _segments) do
    raise ArgumentError, "the client has no :api_root, see Deniro.discover/1"
  end

  def endpoint_url(%__MODULE__{api_root: api_root} = client, segments) do
    path = Enum.map_join(segments, &"#{encode_segment!(&1)}/")
    client |> api_root_uri!(api_root) |> URI.append_path("/" <> path)
  end

  # Requests carry the credentials, so they only go where `:url` does. An API root
  # can look relative but have a host, such as "//example.net/api/". It is `:elsewhere`
  # on another scheme, host or port, and `:invalid` if it is not secure in itself, with
  # the message to raise.
  @doc false
  @spec api_root_uri(t(), String.t() | URI.t()) ::
          {:ok, URI.t()} | {:error, :elsewhere | :invalid, String.t()}
  def api_root_uri(%__MODULE__{url: url}, api_root) do
    uri = URI.merge(url, api_root)
    problem = insecure(uri)

    cond do
      uri.host not in [nil, ""] and origin(uri) != origin(URI.parse(url)) ->
        {:error, :elsewhere,
         problem || "the API root is on another host; build a Deniro.Client for that host"}

      problem ->
        {:error, :invalid, problem}

      true ->
        {:ok, uri}
    end
  end

  defp api_root_uri!(client, api_root) do
    case api_root_uri(client, api_root) do
      {:ok, uri} -> uri
      {:error, _where, message} -> raise ArgumentError, message
    end
  end

  defp origin(%URI{scheme: scheme, host: host, port: port}),
    do: {scheme, String.downcase(host), port || URI.default_port(scheme)}

  # Escaping does not help here: servers read an escaped ".." as "..".
  defp encode_segment!(segment) when segment in ["", ".", ".."],
    do: raise(ArgumentError, "#{inspect(segment)} is not an identifier")

  defp encode_segment!(segment) when not is_binary(segment),
    do: raise(ArgumentError, "expected an identifier to be a string, got: #{inspect(segment)}")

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

  defp check_secure!(uri) do
    case insecure(uri) do
      nil -> uri
      problem -> raise ArgumentError, problem
    end
  end

  defp insecure(%URI{userinfo: info}) when info != nil,
    do: "URLs cannot have credentials, pass them as :auth"

  defp insecure(%URI{host: host}) when host in [nil, ""],
    do: "expected a URL with a host, such as https://example.com"

  defp insecure(%URI{scheme: "https"}), do: nil

  defp insecure(%URI{scheme: "http", host: host}) when host in ["localhost", "127.0.0.1", "::1"],
    do: nil

  defp insecure(%URI{}), do: "TAXII needs HTTPS, plain HTTP is only for servers on this computer"

  defp request(options) do
    max_retry_after = options[:max_retry_after]

    request =
      Req.new(
        [
          user_agent: @user_agent,
          retry: fn
            %{method: :post}, result -> Retry.retry_post?(result, max_retry_after)
            _request, result -> Retry.retry?(result, max_retry_after)
          end
        ],
        options[:req_options]
      )

    for {name, expected} <- [
          retry: "a function of 2 arguments or false",
          retry_delay: "a non-negative integer or a function of 1 argument",
          max_retries: "a non-negative integer",
          retry_log_level: "a level of Logger or false"
        ],
        Req.Request.fetch_option(request, name) != :error,
        not retry_option?(name, Req.Request.get_option(request, name)),
        do: raise(ArgumentError, "expected #{inspect(name)} to be #{expected}")

    request
  end

  defp retry_option?(:retry, retry), do: retry == false or is_function(retry, 2)
  defp retry_option?(:max_retries, max), do: is_integer(max) and max >= 0
  defp retry_option?(:retry_log_level, level), do: level == false or level in Logger.levels()

  defp retry_option?(:retry_delay, delay),
    do: (is_integer(delay) and delay >= 0) or is_function(delay, 1)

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
