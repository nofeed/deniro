defmodule Deniro.Versions do
  @moduledoc """
  The versions of an object (section 5.8.1).

  For STIX objects they are `modified` timestamps, kept as sent because they have to
  match exactly. The dates work as in `Deniro.Envelope`. The specification
  defines no `next` for this resource; if `more` is true, pass `date_added_last`
  as `:added_after`.
  """

  alias Deniro.{Error, Resource}
  require Resource

  defstruct [:date_added_first, :date_added_last, more: false, versions: [], custom: %{}]

  @type t :: %__MODULE__{
          versions: [String.t()],
          more: boolean(),
          date_added_first: DateTime.t() | nil,
          date_added_last: DateTime.t() | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{} = map) do
    if Resource.strings?(map["versions"]),
      do: {:ok, Resource.build(map)},
      else: Resource.invalid("versions")
  end

  def from_map(_value), do: Resource.invalid("versions")
end
