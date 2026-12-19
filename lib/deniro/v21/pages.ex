defmodule Deniro.V21.Pages do
  @moduledoc false
  # Pagination (section 3.5).

  alias Deniro.{Envelope, Error, Manifest}

  @type page :: Envelope.t() | Manifest.t()

  @doc "Streams the pages that `fetch` returns for the options, raising its errors."
  @spec stream(keyword(), (keyword() -> {:ok, page()} | {:error, Error.t()})) :: Enumerable.t()
  def stream(options, fetch) do
    Stream.unfold({{:ok, options}, MapSet.new()}, fn
      {:done, _seen} ->
        nil

      {options, seen} ->
        options = Error.unwrap!(options)
        page = options |> fetch.() |> Error.unwrap!()
        {page, {next_options(page, options), check_new!(seen, page)}}
    end)
  end

  defp next_options(%{more: false}, _options), do: :done

  defp next_options(%{next: next}, options) when next not in [nil, ""],
    do: {:ok, Keyword.put(options, :next, next)}

  defp next_options(%{date_added_last: %DateTime{} = last}, options),
    do: {:ok, options |> Keyword.delete(:next) |> Keyword.put(:added_after, last)}

  defp next_options(_page, _options), do: Error.new(:missing_cursor)

  # Pages are compared, not cursors: a server may use the same `next` for every
  # page, as medallion does. Hashes keep a long stream from holding its pages.
  defp check_new!(seen, page) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(page, [:deterministic]))
    if hash in seen, do: raise(%Error{reason: :pagination_loop}), else: MapSet.put(seen, hash)
  end
end
