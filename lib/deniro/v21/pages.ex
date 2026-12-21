defmodule Deniro.V21.Pages do
  @moduledoc false
  # Pagination (section 3.5).

  alias Deniro.{Client, Clock, Envelope, Error, Manifest, Timestamp}

  @type page :: Envelope.t() | Manifest.t()

  # A server may filter out all the objects of a page, but hardly of this many.
  @max_empty_pages 10

  @doc """
  Streams the pages that `fetch` returns for the client and options, raising its errors.

  Takes `:page_interval` and `:max_retry_wait`, which default to the client's. Each time
  the stream is run, it counts its retry waits from 0. `fetch` also returns the body of
  the response, to recognise a page that repeats.
  """
  @spec stream(
          Client.t(),
          keyword(),
          (Client.t(), keyword() -> {:ok, {page(), binary()}} | {:error, Error.t()})
        ) :: Enumerable.t()
  def stream(client, options, fetch) do
    # Only the values of the call are checked: the client's were when it was built.
    {interval, options} = Keyword.pop(options, :page_interval)
    {max, options} = Keyword.pop(options, :max_retry_wait)
    interval = if interval, do: Client.check_page_interval!(interval), else: client.page_interval
    max = if max, do: Client.check_max_retry_wait!(max), else: client.max_retry_wait

    Stream.resource(
      fn ->
        waits = {:counters.new(1, []), max}

        client = %{
          client
          | request: Req.Request.put_private(client.request, :deniro_waits, waits)
        }

        {client, {:ok, options}, MapSet.new(), 0, nil}
      end,
      fn
        {_client, :done, _seen, _empty, _started} = state ->
          {:halt, state}

        {client, options, seen, empty, previous} ->
          options = Error.unwrap!(options)
          started = pause(client.request, previous, interval)
          {page, body} = client |> fetch.(options) |> Error.unwrap!()
          seen = check_new!(seen, page, body)
          empty = if page.objects == [], do: empty + 1, else: 0
          {[page], {client, next_options(page, options, empty), seen, empty, started}}
      end,
      fn _state -> :ok end
    )
  end

  # Waits until the interval has passed since the start of the previous page, not counting
  # its waits for retries. Returns the start of this page, with the waits so far.
  defp pause(request, previous, interval) do
    {counter, _max} = Req.Request.get_private(request, :deniro_waits)

    with {started, waited} <- previous do
      wait = started + interval + :counters.get(counter, 1) - waited - Clock.now(request)
      if wait > 0, do: Clock.sleep(request, wait)
    end

    {Clock.now(request), :counters.get(counter, 1)}
  end

  defp next_options(%{more: false}, _options, _empty), do: :done

  defp next_options(_page, _options, @max_empty_pages),
    do: Error.new(:pagination_loop, cause: {:empty_pages, @max_empty_pages})

  defp next_options(%{next: next}, options, _empty) when next not in [nil, ""],
    do: {:ok, Keyword.put(options, :next, next)}

  defp next_options(%{date_added_last: %DateTime{} = last}, options, _empty) do
    if later?(last, options[:added_after]),
      do: {:ok, options |> Keyword.delete(:next) |> Keyword.put(:added_after, last)},
      else: Error.new(:pagination_loop, cause: :date_not_later)
  end

  defp next_options(_page, _options, _empty), do: Error.new(:missing_cursor)

  defp later?(_last, nil), do: true

  defp later?(last, added_after) do
    {:ok, previous} = Timestamp.parse(added_after)
    DateTime.after?(last, previous)
  end

  # Pages are compared, not cursors: a server may use the same `next` for every
  # page, as medallion does. Hashes keep a long stream from holding its pages. The
  # dates are part of a page, but come from the headers.
  #
  # The last page cannot repeat one, as their `more` differs.
  defp check_new!(seen, %{more: false}, _body), do: seen

  defp check_new!(seen, page, body) do
    key = {page.date_added_first, page.date_added_last, :crypto.hash(:sha256, body)}
    if key in seen, do: raise(%Error{reason: :pagination_loop}), else: MapSet.put(seen, key)
  end
end
