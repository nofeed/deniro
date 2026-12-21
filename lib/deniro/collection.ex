defmodule Deniro.Collection do
  @moduledoc """
  A collection of objects and what the client may do with it (section 5.2.1).

  An absent `media_types` is `nil`, which the specification defines as equal to
  `["application/stix+json"]`.
  """

  alias Deniro.{Error, Resource}
  require Resource

  @enforce_keys [:id, :title, :can_read, :can_write]
  defstruct [
    :id,
    :title,
    :description,
    :alias,
    :can_read,
    :can_write,
    :media_types,
    custom: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          title: String.t(),
          description: String.t() | nil,
          alias: String.t() | nil,
          can_read: boolean(),
          can_write: boolean(),
          media_types: [String.t()] | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"id" => id, "title" => title, "can_read" => read, "can_write" => write} = map)
      when is_binary(id) and is_binary(title) and is_boolean(read) and is_boolean(write) do
    if Resource.strings?(map["media_types"]),
      do: {:ok, Resource.build(map)},
      else: Resource.invalid("collection")
  end

  def from_map(_value), do: Resource.invalid("collection")
end
