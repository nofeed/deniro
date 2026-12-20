defmodule Deniro.StatusDetails do
  @moduledoc "One object of a `Deniro.Status` (section 4.3.1)."

  alias Deniro.{Error, Resource}
  require Resource

  @enforce_keys [:id, :version]
  defstruct [:id, :version, :message, custom: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          version: String.t(),
          message: String.t() | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"id" => id, "version" => version} = map) when nil not in [id, version],
    do: {:ok, Resource.build(map)}

  def from_map(_value), do: Resource.invalid("status-details")
end
