defmodule Deniro.Error do
  @moduledoc """
  The single error type returned (or raised, by `!` functions and streams) by this library.

  `reason` is meant to be matched on:

    * `:bad_request` (400), `:unauthorized` (401), `:forbidden` (403), `:not_found` (404),
      `:not_acceptable` (406), `:range_not_satisfiable` (416), `:rate_limited` (429),
      `:server_error` (5xx) and `:http_error` (any other status) - the server refused
    * `:unsupported_taxii_version` - the server speaks another version, such as TAXII 2.0
    * `:unexpected_media_type` - the response is not TAXII, such as an HTML login page
    * `:invalid_json` and `:invalid_response` - the body is not JSON, or not the resource
      it should be
    * `:transport` - the request failed without a usable response
    * `:pagination_loop` - the server sent the same page twice
    * `:missing_cursor` - the server has more pages but does not say how to get them

  `status` is the HTTP status. `title`, `description`, `error_id`, `error_code`,
  `http_status`, `external_details` and `details` are the server's own error message
  (section 3.6.1), unchecked. `retry_after` is the wait the server asked for, in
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
          | :not_acceptable
          | :range_not_satisfiable
          | :rate_limited
          | :server_error
          | :http_error
          | :unsupported_taxii_version
          | :unexpected_media_type
          | :invalid_json
          | :invalid_response
          | :transport
          | :pagination_loop
          | :missing_cursor

  @type t :: %__MODULE__{
          reason: reason(),
          status: pos_integer() | nil,
          title: String.t() | nil,
          description: String.t() | nil,
          error_id: String.t() | nil,
          error_code: String.t() | nil,
          http_status: String.t() | nil,
          external_details: String.t() | nil,
          details: map() | nil,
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

  defexception [:reason, :status, :retry_after, :cause | @server_fields]

  @impl true
  def message(%__MODULE__{} = error) do
    [describe(error), error.title, error.description]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(": ")
  end

  @doc false
  @spec new(reason(), keyword()) :: {:error, t()}
  def new(reason, fields \\ []), do: {:error, struct!(__MODULE__, [{:reason, reason} | fields])}

  # Adds the error message a server sent, if it sent one.
  @doc false
  @spec put_server_message(t(), term()) :: t()
  def put_server_message(%__MODULE__{} = error, %{} = message) do
    {fields, _custom} = Resource.split(message, @server_fields)
    struct!(error, fields)
  end

  def put_server_message(%__MODULE__{} = error, _not_a_message), do: error

  @doc false
  @spec unwrap!({:ok, value} | {:error, t()}) :: value when value: var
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

  defp describe(%{reason: :pagination_loop}), do: "the server sent the same page twice"

  defp describe(%{reason: :missing_cursor}),
    do: "the server has more pages but sent neither `next` nor X-TAXII-Date-Added-Last"

  defp describe(%{reason: reason, status: status}) do
    "#{reason |> Atom.to_string() |> String.replace("_", " ")} (HTTP #{status})"
  end
end
