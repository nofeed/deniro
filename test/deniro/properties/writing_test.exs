defmodule Deniro.Properties.WritingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Deniro.{Error, Server}

  @status "4.3-status" |> Server.example() |> JSON.decode!()

  defp object do
    gen all id <- string(:utf8, max_length: 12),
            length <- integer(0..400),
            pad <- string(:utf8, length: length) do
      %{"type" => "x-thing", "id" => "x-thing--" <> id, "pad" => pad}
    end
  end

  # Any limit, or one at a byte of the size of an envelope of one or two objects.
  defp limit(objects) do
    sizes =
      for count <- [1, 2],
          chunk <- Enum.chunk_every(objects, count, 1, :discard),
          do: byte_size(JSON.encode!(%{objects: chunk}))

    one_of([
      integer(20..2_000)
      | if(sizes == [],
          do: [],
          else: [map(tuple({member_of(sizes), integer(-1..1)}), fn {size, by} -> size + by end)]
        )
    ])
  end

  property "envelopes fit max_content_length, and hold the objects in order" do
    check all objects <- list_of(object(), max_length: 30),
              limit <- limit(objects) do
      test = self()

      Req.Test.stub(Server, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, body})
        Server.respond(conn, 202, @status)
      end)

      sizes = Enum.map(objects, &byte_size(JSON.encode!(%{objects: [&1]})))
      too_large = Enum.find_index(sizes, &(&1 > limit))
      result = Deniro.add_objects(Server.client(), "c", objects, max_content_length: limit)
      bodies = received_bodies()

      if too_large do
        id = Enum.at(objects, too_large)["id"]

        assert {:error, %Error{reason: :request_too_large, cause: %{id: ^id, index: ^too_large}}} =
                 result

        assert bodies == []
      else
        assert {:ok, statuses} = result
        assert length(statuses) == length(bodies)
        for body <- bodies, do: assert(byte_size(body) <= limit)
        assert Enum.flat_map(bodies, &JSON.decode!(&1)["objects"]) == objects
      end
    end
  end

  defp received_bodies do
    receive do
      {:body, body} -> [body | received_bodies()]
    after
      0 -> []
    end
  end
end
