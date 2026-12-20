defmodule Deniro.ApiRoot do
  @moduledoc """
  Information about an API root (section 4.2.1).

  `max_content_length` is kept as sent: MITRE's ATT&CK server sends a string
  instead of an integer.
  """

  alias Deniro.{Error, Resource}
  require Resource

  @enforce_keys [:title, :versions, :max_content_length]
  defstruct [:title, :description, :versions, :max_content_length, custom: %{}]

  @type t :: %__MODULE__{
          title: String.t(),
          description: String.t() | nil,
          versions: [String.t()],
          max_content_length: pos_integer() | String.t(),
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"title" => title, "versions" => versions, "max_content_length" => max} = map)
      when nil not in [title, versions, max] do
    if Resource.strings?(versions),
      do: {:ok, Resource.build(map)},
      else: Resource.invalid("api-root")
  end

  def from_map(_value), do: Resource.invalid("api-root")
end
