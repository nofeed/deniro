defmodule Deniro.ManifestRecord do
  @moduledoc "Metadata about one version of an object (section 5.3.1)."

  alias Deniro.{Error, Resource}
  require Resource

  @enforce_keys [:id, :date_added, :version]
  defstruct [:id, :date_added, :version, :media_type, custom: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          date_added: DateTime.t(),
          version: String.t(),
          media_type: String.t() | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"id" => id, "date_added" => date_added, "version" => version} = map)
      when is_binary(id) and is_binary(version) and is_binary(date_added) do
    with {:ok, datetime} <- Resource.decode_timestamp(date_added),
         do: {:ok, %{Resource.build(map) | date_added: datetime}}
  end

  def from_map(_value), do: Resource.invalid("manifest-record")
end
