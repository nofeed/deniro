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
      `max_content_length`, so nothing was sent. `cause` is
      `%{id: id}`
    * `:partial_write` - some envelopes of `Deniro.add_objects/4` were added, then one failed,
      and the rest were not sent. `cause` is `%{statuses: statuses, unsent: count, error: error}`
    * `:timeout` - `Deniro.await_status/3` gave up. `cause` is `%{status: last_status}`
    * `:unsupported_taxii_version` - the server speaks another version, such as TAXII 2.0
    * `:unexpected_media_type` - the response is not TAXII, such as an HTML login page
    * `:invalid_json` and `:invalid_response` - the body is not JSON, or not the resource
      it should be
    * `:response_too_large` - the body is larger than the `:max_body_size` of the client
    * `:transport` - the request failed without a usable response
    * `:pagination_loop` - following the pages would not end: the server sent the same page
      twice, 10 pages in a row without objects, or a date that is not later than the last
    * `:missing_cursor` - the server has more pages but does not say how to get them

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

  alias Deniro.Resource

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

  # The text of a server goes into logs, so it has to be one line, and not too long. It
  # keeps 200 code points, and bytes that are not valid UTF-8 become U+FFFD before the
  # controls are replaced.
  defp server_text(text) when is_binary(text) do
    size = head_size(text, 200, 0)

    head =
      text |> binary_part(0, size) |> String.replace_invalid() |> String.replace(@controls, " ")

    if size == byte_size(text), do: head, else: head <> "…"
  end

  defp server_text(other), do: other

  # The bytes of the first `count` code points, where a byte that is not valid UTF-8 counts
  # as one.
  defp head_size(<<_::utf8, rest::binary>> = text, count, size) when count > 0,
    do: head_size(rest, count - 1, size + byte_size(text) - byte_size(rest))

  defp head_size(<<_byte, rest::binary>>, count, size) when count > 0,
    do: head_size(rest, count - 1, size + 1)

  defp head_size(_text, _count, size), do: size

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
    do: "only TAXII 2.1 is supported, the server sent #{inspect(media_type)}"

  defp describe(%{reason: :unexpected_media_type, cause: media_type}),
    do: "expected a TAXII response, the server sent #{inspect(media_type)}"

  defp describe(%{reason: :response_too_large, cause: {:max_body_size, limit}}),
    do: "the response is larger than :max_body_size, #{limit} bytes"

  defp describe(%{reason: :pagination_loop, cause: {:empty_pages, count}}),
    do: "the server sent #{count} pages in a row without objects, and has more"

  defp describe(%{reason: :pagination_loop, cause: :date_not_later}),
    do: "the server has more pages but its X-TAXII-Date-Added-Last is not later than before"

  defp describe(%{reason: :pagination_loop}), do: "the server sent the same page twice"

  defp describe(%{reason: :missing_cursor}),
    do: "the server has more pages but sent neither `next` nor X-TAXII-Date-Added-Last"

  defp describe(%{reason: :not_writable, status: nil}),
    do: "the collection cannot be written, its can_write is false"

  defp describe(%{reason: :request_too_large, status: nil, cause: %{id: id}}),
    do: "the object #{inspect(id)} is larger than max_content_length"

  defp describe(%{reason: :partial_write, cause: %{statuses: statuses, error: error}}),
    do: "an envelope failed after #{length(statuses)} were added: #{message(error)}"

  defp describe(%{reason: :timeout, cause: %{status: status}}),
    do: "the status #{inspect(status.id)} is still #{inspect(status.status)}"

  defp describe(%{reason: reason, status: status}) do
    "#{reason |> Atom.to_string() |> String.replace("_", " ")} (HTTP #{status})"
  end
end
