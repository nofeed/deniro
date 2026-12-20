defmodule Deniro.Discovery do
  @moduledoc """
  A TAXII server and the API roots it advertises (section 4.1.1).

  `default` and `api_roots` are kept as sent. They can be relative to the server's
  URL, and `Deniro.Client.new/1` takes either form as its `:api_root`.
  """

  alias Deniro.{Error, Resource}
  require Resource

  @enforce_keys [:title]
  defstruct [:title, :description, :contact, :default, api_roots: [], custom: %{}]

  @type t :: %__MODULE__{
          title: String.t(),
          description: String.t() | nil,
          contact: String.t() | nil,
          default: String.t() | nil,
          api_roots: [String.t()],
          custom: %{String.t() => term()}
        }

  @doc false
  @spec from_map(term()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(%{"title" => title} = map) when title != nil do
    default = map["default"]

    if Resource.strings?(map["api_roots"]) and (is_nil(default) or is_binary(default)),
      do: {:ok, Resource.build(map)},
      else: Resource.invalid("discovery")
  end

  def from_map(_value), do: Resource.invalid("discovery")
end
