defmodule Deniro.UpcaseDecoder do
  @moduledoc "A decoder that only knows indicators."

  @behaviour Deniro.Decoder

  @impl true
  def decode(%{"type" => "indicator", "id" => id}), do: {:ok, String.upcase(id)}
  def decode(_object), do: {:error, :not_an_indicator}
end
