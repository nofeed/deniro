defmodule Deniro.Error do
  @moduledoc """
  The single error type returned (or raised, by `!` functions and streams) by this library.

  `reason` is meant to be matched on:

    * `:bad_request` (400), `:unauthorized` (401), `:forbidden` (403), `:not_found` (404),
      `:not_acceptable` (406), `:request_too_large` (413), `:range_not_satisfiable` (416),
      `:unprocessable` (422), `:rate_limited` (429), `:server_error` (5xx) and `:http_error`
      (any other status) - the server refused
    * `:not_writable` - the collection cannot be written: its `can_write` is false, or the
      server answered a write with 403
    * `:request_too_large` with no `status` - one object alone is larger than
      `max_content_length`, so nothing was sent. `cause` is `%{id: id, index: index}`, with
      its position in the list
    * `:partial_write` - some envelopes of `Deniro.add_objects/4` were added, then one failed,
      and the rest were not sent. `cause` is `%{statuses: statuses, unsent: count, error: error}`
    * `:timeout` - `Deniro.await_status/3` gave up. `cause` is `%{status: last_status}`
    * `:retry_wait_exhausted` - a stream did not retry, because the wait would pass its
      `:max_retry_wait`. `cause` is `%{waited: milliseconds, max: milliseconds, error: error}`,
      with the error of the last attempt
    * `:unsupported_taxii_version` - the server speaks another version, such as TAXII 2.0.
      From `Deniro.open/2`, `cause` is the `versions` of the API root, without TAXII 2.1
    * `:unexpected_media_type` - the response is not TAXII, such as an HTML login page
    * `:invalid_json` and `:invalid_response` - the body is not JSON, or not the resource
      it should be
    * `:response_too_large` - the body is larger than the `:max_body_size` of the client
    * `:transport` - the request failed without a usable response
    * `:pagination_loop` - following the pages would not end: the server sent the same page
      twice, or 10 pages in a row without objects. Or, without `next`, the last date of a page
      was not later than that of the page before, or than `:added_after` for the first: `cause`
      is `{:same_instant, date}`. Either the page is all one instant, which a larger `:limit`
      can get past, or the server ignores `added_after`
    * `:missing_cursor` - the server has more pages but does not say how to get them
    * `:not_taxii_endpoint` - a URL that `Deniro.open/2` requested is neither a TAXII 2.1
      discovery URL nor an API root. `cause` is `%{url: url}`
    * `:no_default_api_root` - the discovery that `Deniro.open/2` got has no `default` API
      root. `cause` is `%{api_roots: urls}`, those it lists, resolved against its URL and
      without credentials, but not otherwise checked: they can be on another host, or
      malformed, or not URLs at all, and those that are not strings are left out. To use one,
      pass it to `Deniro.open/2`, which checks it. If it is on another host, the credentials
      go there, which is the caller's choice
    * `:api_root_elsewhere` - the `default` API root that `Deniro.open/2` found is on another
      scheme, host or port than its URL, so the credentials were not sent there. `cause` is
      `%{api_root: url}`, without credentials. To use it, build a `Deniro.Client` for its host.
      A server behind a proxy can name its internal address. Pass its API root URL instead, for
      OpenCTI `https://<host>/taxii2/root/`
    * `:invalid_api_root` - the `default` API root that `Deniro.open/2` found cannot be used in
      itself: it is not a string, or is over 2,048 bytes, or is malformed, or has credentials, a
      query or a fragment. `cause` is `%{api_root: url}`, without credentials, or the value as
      sent if it is not a string. Over 2,048 bytes, `url` is its first 200 bytes

  `status` is the HTTP status. `title`, `description`, `error_id`, `error_code`,
  `http_status`, `external_details` and `details` are the server's own error message
  (section 3.6.1), kept as sent: a server can use other types than the specification does.
  `Exception.message/1` shows `title` and `description` on one line, with control
  characters and line separators as spaces, and cuts each at 200 characters, because messages go into logs.
  `retry_after` is the wait the server asked for, in
  milliseconds. `cause` is the underlying term, such as a `Req.TransportError`.

      iex> error = %Deniro.Error{reason: :not_found, status: 404, title: "No such collection"}
      iex> Exception.message(error)
      "not found (HTTP 404): No such collection"
  """

  alias Deniro.{Resource, Timestamp}

  @type reason ::
          :bad_request
          | :unauthorized
          | :forbidden
          | :not_found
          | :not_writable
          | :not_acceptable
          | :request_too_large
          | :unprocessable
          | :partial_write
          | :timeout
          | :retry_wait_exhausted
          | :range_not_satisfiable
          | :rate_limited
          | :server_error
          | :http_error
          | :unsupported_taxii_version
          | :unexpected_media_type
          | :invalid_json
          | :invalid_response
          | :response_too_large
          | :transport
          | :pagination_loop
          | :missing_cursor
          | :not_taxii_endpoint
          | :no_default_api_root
          | :api_root_elsewhere
          | :invalid_api_root

  @type t :: %__MODULE__{
          reason: reason(),
          status: pos_integer() | nil,
          title: term(),
          description: term(),
          error_id: term(),
          error_code: term(),
          http_status: String.t() | integer() | nil,
          external_details: term(),
          details: term(),
          retry_after: non_neg_integer() | nil,
          cause: term()
        }

  @server_fields [
    :title,
    :description,
    :error_id,
    :error_code,
    :http_status,
    :external_details,
    :details
  ]

  @server_keys Resource.with_keys(@server_fields)

  defexception [:reason, :status, :retry_after, :cause | @server_fields]

  @impl true
  def message(%__MODULE__{} = error) do
    [describe(error), server_text(error.title), server_text(error.description)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(": ")
  end

  # What terminals and log viewers act on: C0, DEL, C1, the line separators U+2028 and
  # U+2029, and the marks and controls of the direction of text.
  @controls for code <-
                  Enum.concat([
                    0..0x1F,
                    0x7F..0x9F,
                    [0x200E, 0x200F, 0x2028, 0x2029],
                    0x202A..0x202E,
                    0x2066..0x2069
                  ]),
                do: <<code::utf8>>

  # The text of a server goes into logs, so it has to be one line, and not too long. Bytes
  # that are not valid UTF-8 become U+FFFD, then 200 code points are kept. Only the first
  # 804 bytes are read: 201 code points take at most that many.
  defp server_text(text) when is_binary(text) do
    points =
      text
      |> binary_part(0, min(byte_size(text), 804))
      |> String.replace_invalid()
      |> String.codepoints()

    head = points |> Enum.take(200) |> Enum.join() |> String.replace(@controls, " ")
    if length(points) > 200, do: head <> "…", else: head
  end

  defp server_text(texts) when is_list(texts), do: Enum.map(texts, &server_text/1)
  defp server_text(other), do: other

  @doc false
  @spec new(reason(), keyword()) :: {:error, t()}
  def new(reason, fields \\ []), do: {:error, struct!(__MODULE__, [{:reason, reason} | fields])}

  # Adds the error message a server sent, if it sent one.
  @doc false
  @spec put_server_message(t(), term()) :: t()
  def put_server_message(%__MODULE__{} = error, %{} = message) do
    {error, _custom} = Resource.fill(error, @server_keys, message)
    error
  end

  def put_server_message(%__MODULE__{} = error, _not_a_message), do: error

  @doc false
  @spec unwrap!(:ok | {:ok, value} | {:error, t()}) :: :ok | value when value: var
  def unwrap!(:ok), do: :ok
  def unwrap!({:ok, value}), do: value
  def unwrap!({:error, %__MODULE__{} = error}), do: raise(error)

  defp describe(%{reason: :transport, cause: %{__exception__: true} = cause}),
    do: "the request failed: #{Exception.message(cause)}"

  defp describe(%{reason: :invalid_json, cause: cause}), do: "invalid JSON: #{inspect(cause)}"

  defp describe(%{reason: :invalid_response, cause: {:expected, resource}}),
    do: "the response is not a valid #{resource}"

  defp describe(%{reason: :unsupported_taxii_version, cause: media_type}),
    do: "only TAXII 2.1 is supported, the server sent #{inspect(server_text(media_type))}"

  defp describe(%{reason: :unexpected_media_type, cause: media_type}),
    do: "expected a TAXII response, the server sent #{inspect(server_text(media_type))}"

  defp describe(%{reason: :response_too_large, cause: {:max_body_size, limit}}),
    do: "the response is larger than :max_body_size, #{limit} bytes"

  defp describe(%{reason: :pagination_loop, cause: {:empty_pages, count}}),
    do: "the server sent #{count} pages in a row without objects, and has more"

  defp describe(%{reason: :pagination_loop, cause: {:same_instant, last}}),
    do:
      "the server has more pages, without next, but the X-TAXII-Date-Added-Last of this one, " <>
        "#{Timestamp.format(last)}, is not later than the date before: either the page is " <>
        "all one instant, which a larger :limit can get past, or the server ignores added_after"

  defp describe(%{reason: :pagination_loop}), do: "the server sent the same page twice"

  defp describe(%{reason: :missing_cursor}),
    do: "the server has more pages but sent neither `next` nor X-TAXII-Date-Added-Last"

  defp describe(%{reason: :not_taxii_endpoint, cause: %{url: url}}),
    do: "#{inspect(server_text(url))} is neither a TAXII 2.1 discovery URL nor an API root"

  defp describe(%{reason: :no_default_api_root}),
    do: "the server has no default API root, choose one of its api_roots"

  defp describe(%{reason: :api_root_elsewhere, cause: %{api_root: api_root}}),
    do:
      "the default API root #{inspect(server_text(api_root))} is on another scheme, host " <>
        "or port; build a Deniro.Client for that host"

  defp describe(%{reason: :invalid_api_root, cause: %{api_root: api_root}}),
    do:
      "the default API root #{inspect(server_text(api_root))} cannot be used: it has to be " <>
        "a URL without credentials, a query or a fragment"

  defp describe(%{reason: :not_writable, status: nil}),
    do: "the collection cannot be written, its can_write is false"

  defp describe(%{reason: :request_too_large, status: nil, cause: %{id: id}}),
    do: "the object #{inspect(id)} is larger than max_content_length"

  defp describe(%{reason: :partial_write, cause: %{statuses: statuses, error: error}}),
    do: "an envelope failed after #{length(statuses)} were added: #{message(error)}"

  defp describe(%{
         reason: :retry_wait_exhausted,
         cause: %{waited: waited, max: max, error: error}
       }),
       do:
         "the stream waited #{waited} ms for retries, and the next would pass :max_retry_wait, " <>
           "#{max} ms: #{message(error)}"

  defp describe(%{reason: :timeout, cause: %{status: status}}),
    do:
      "the status #{inspect(server_text(status.id))} is still " <>
        inspect(server_text(status.status))

  defp describe(%{reason: reason, status: status}) do
    "#{reason |> Atom.to_string() |> String.replace("_", " ")} (HTTP #{status})"
  end
end
