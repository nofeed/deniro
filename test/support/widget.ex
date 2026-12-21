if Code.ensure_loaded?(Stix.V21.CustomObject) do
  defmodule Deniro.Widget do
    @moduledoc "A custom STIX type, for the tests of `stix` 0.4."

    use Stix.V21.CustomObject,
      type: "x-acme-widget",
      kind: :domain,
      required: [name: :string]
  end
end
