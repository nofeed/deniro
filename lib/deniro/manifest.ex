defmodule Deniro.Manifest do
  @moduledoc """
  One page of metadata about the objects of a collection (section 5.3.1).

  The dates work as in `Deniro.Envelope`.
  """

  alias Deniro.{Error, ManifestRecord, Resource}
  require Resource

  defstruct [
    :next,
    :date_added_first,
    :date_added_last,
    more: false,
    objects: [],
    custom: %{}
  ]

  @type t :: %__MODULE__{
          objects: [ManifestRecord.t()],
          more: boolean(),
          next: String.t() | nil,
          date_added_first: DateTime.t() | nil,
          date_added_last: DateTime.t() | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{} = map) do
    # Without the objects in `map`, those already decoded can be garbage collected.
    {objects, map} = Map.pop(map, "objects")

    with {:ok, records} <- Resource.decode_list(objects, &ManifestRecord.from_map/1),
         do: {:ok, %{Resource.build(map) | objects: records}}
  end

  def from_map(_value), do: Resource.invalid("manifest")
end
