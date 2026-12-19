defmodule Deniro.Options do
  @moduledoc false

  # `Keyword.validate!/2` prints all the options when one is unknown, and a
  # client's options include its secrets.
  @spec validate!(keyword(), [atom() | {atom(), term()}]) :: keyword()
  def validate!(options, allowed) do
    case Keyword.validate(options, allowed) do
      {:ok, options} -> options
      {:error, unknown} -> raise ArgumentError, "unknown options: #{inspect(unknown)}"
    end
  end
end
