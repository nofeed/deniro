defmodule Deniro.Envelope do
  @moduledoc """
  One page of objects (section 3.7).

  `objects` are plain maps, or what the `Deniro.Decoder` returned. `errors` has
  the objects it rejected, as `{index, object, reason}`.

  `date_added_first` and `date_added_last` come from the `X-TAXII-Date-Added-*`
  headers, and are `nil` if the server did not send a valid timestamp.
  The `date_added_last` of the last page is the cursor to resume from later, with
  `:added_after`.
  """

  alias Deniro.{Error, Resource}
  require Resource

  defstruct [
    :next,
    :date_added_first,
    :date_added_last,
    more: false,
    objects: [],
    errors: [],
    custom: %{}
  ]

  @typedoc "The position in the page, the object as received, and the decoder's reason."
  @type error :: {index :: non_neg_integer(), object :: term(), reason :: term()}

  @type t :: %__MODULE__{
          objects: [term()],
          errors: [error()],
          more: boolean(),
          next: String.t() | nil,
          date_added_first: DateTime.t() | nil,
          date_added_last: DateTime.t() | nil,
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"objects" => objects}) when not is_list(objects) and objects != nil,
    do: Resource.invalid("envelope")

  def from_map(%{} = map), do: {:ok, Resource.build(map)}
  def from_map(_value), do: Resource.invalid("envelope")
end
