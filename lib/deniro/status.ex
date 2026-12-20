defmodule Deniro.Status do
  @moduledoc """
  The progress of a request to add objects (section 4.3.1).

  `status` is `"complete"` or `"pending"`.
  """

  alias Deniro.{Error, Resource, StatusDetails}
  require Resource

  @enforce_keys [:id, :status, :total_count, :success_count, :failure_count, :pending_count]
  defstruct [
    :id,
    :status,
    :request_timestamp,
    :total_count,
    :success_count,
    :failure_count,
    :pending_count,
    successes: [],
    failures: [],
    pendings: [],
    custom: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          status: String.t(),
          request_timestamp: DateTime.t() | nil,
          total_count: non_neg_integer(),
          success_count: non_neg_integer(),
          successes: [StatusDetails.t()],
          failure_count: non_neg_integer(),
          failures: [StatusDetails.t()],
          pending_count: non_neg_integer(),
          pendings: [StatusDetails.t()],
          custom: %{String.t() => term()}
        }

  defguardp is_count(value) when is_integer(value) and value >= 0

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(
        %{
          "id" => id,
          "status" => status,
          "total_count" => total,
          "success_count" => success,
          "failure_count" => failure,
          "pending_count" => pending
        } = map
      )
      when is_binary(id) and is_binary(status) and is_count(total) and is_count(success) and
             is_count(failure) and is_count(pending) do
    with {:ok, timestamp} <- Resource.decode_timestamp(map["request_timestamp"]),
         {:ok, successes} <- Resource.decode_list(map["successes"], &StatusDetails.from_map/1),
         {:ok, failures} <- Resource.decode_list(map["failures"], &StatusDetails.from_map/1),
         {:ok, pendings} <- Resource.decode_list(map["pendings"], &StatusDetails.from_map/1) do
      status = Resource.build(map)

      {:ok,
       %{
         status
         | request_timestamp: timestamp,
           successes: successes,
           failures: failures,
           pendings: pendings
       }}
    end
  end

  def from_map(_value), do: Resource.invalid("status")
end
