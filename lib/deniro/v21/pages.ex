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

        # The first page has to be later than the caller's `:added_after`.
        previous_last =
          case Timestamp.parse_input(options[:added_after]) do
            {:ok, date} -> date
            :error -> nil
          end

        {client, {:ok, options}, MapSet.new(), 0, nil, previous_last}
      end,
      fn
        {_client, :done, _seen, _empty, _started, _previous_last} = state ->
          {:halt, state}

        {client, options, seen, empty, previous, previous_last} ->
          options = Error.unwrap!(options)
          started = pause(client.request, previous, interval)
          {page, body} = client |> fetch.(options) |> Error.unwrap!()
          empty = if page.objects == [], do: empty + 1, else: 0
          next = next_options(page, options, empty, previous_last)
          seen = check_new!(seen, page, body, next)
          {[page], {client, next, seen, empty, started, page.date_added_last}}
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

  defp next_options(%{more: false}, _options, _empty, _previous_last), do: :done

  defp next_options(_page, _options, @max_empty_pages, _previous_last),
    do: Error.new(:pagination_loop, cause: {:empty_pages, @max_empty_pages})

  defp next_options(%{next: next}, options, _empty, _previous_last) when next not in [nil, ""],
    do: {:ok, Keyword.put(options, :next, next)}

  # From the cursor, so that the objects of the last instant that did not fit come again.
  # A page that is not later than the one before is all one instant, which a larger
  # `:limit` can get past, or the server ignores `added_after`.
  defp next_options(%{date_added_last: %DateTime{} = last} = page, options, _empty, before) do
    if before == nil or DateTime.after?(last, before),
      do:
        {:ok, options |> Keyword.delete(:next) |> Keyword.put(:added_after, Deniro.cursor(page))},
      else: Error.new(:pagination_loop, cause: {:same_instant, last})
  end

  defp next_options(_page, _options, _empty, _previous_last), do: Error.new(:missing_cursor)

  # Pages are compared, not cursors: a server may use the same `next` for every
  # page, as medallion does. Hashes keep a long stream from holding its pages. The
  # dates are part of a page, but come from the headers.
  #
  # The last page cannot repeat one, as their `more` differs. Without `next`, a page that
  # comes again is not later than the one before, and that error says why.
  defp check_new!(seen, %{more: false}, _body, _next), do: seen

  defp check_new!(seen, page, body, next) do
    key = {page.date_added_first, page.date_added_last, :crypto.hash(:sha256, body)}

    cond do
      key not in seen -> MapSet.put(seen, key)
      match?({:error, %Error{cause: {:same_instant, _last}}}, next) -> Error.unwrap!(next)
      true -> raise %Error{reason: :pagination_loop}
    end
  end
end
