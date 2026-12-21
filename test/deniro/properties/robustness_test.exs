defmodule Deniro.Properties.RobustnessTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Deniro.{Error, Server}

  @keys ~w(objects more next id title description versions api_roots default collections
           status total_count success_count failure_count pending_count successes failures
           pendings version date_added media_types can_read can_write max_content_length
           contact spec_version)

  # Any JSON value, with the fields of the resources more often than chance would give.
  defp json do
    scalar = one_of([constant(nil), boolean(), integer(), float(), string(:utf8, max_length: 8)])
    key = one_of([member_of(@keys), string(:utf8, max_length: 6)])

    tree(scalar, fn child ->
      one_of([list_of(child, max_length: 4), map_of(key, child, max_length: 6)])
    end)
  end

  defp calls do
    [
      &Deniro.discover/1,
      &Deniro.get_api_root/1,
      &Deniro.get_status(&1, "s"),
      &Deniro.list_collections/1,
      &Deniro.get_collection(&1, "c"),
      &Deniro.get_objects(&1, "c"),
      &Deniro.get_object(&1, "c", "o"),
      &Deniro.get_manifest(&1, "c"),
      &Deniro.get_object_versions(&1, "c", "o")
    ]
  end

  property "any JSON answer decodes to a resource or an error, never raises" do
    check all value <- json(), max_runs: 300 do
      Req.Test.stub(Server, &Server.respond(&1, 200, JSON.encode!(value)))
      client = Server.client(req_options: [retry: false])

      for call <- calls() do
        result = call.(client)
        assert match?({:ok, _resource}, result) or match?({:error, %Error{}}, result)
      end
    end
  end

  # Bytes of any kind, and text with the characters that logs and terminals act on.
  defp server_text do
    controls =
      Enum.concat([
        0..0x1F,
        0x7F..0x9F,
        [0x200E, 0x200F, 0x2028, 0x2029],
        0x202A..0x202E,
        0x2066..0x2069
      ])

    # Lengths are chosen here: `StreamData` keeps sizes under 100, and the cut is at 200.
    gen all length <- integer(0..1200),
            text <-
              one_of([
                binary(length: length),
                string(:utf8, length: length),
                map(
                  list_of(one_of([member_of(controls), integer(0x20..0x10FFFF)]), length: length),
                  &to_text/1
                )
              ]) do
      text
    end
  end

  defp to_text(codes),
    do: for(code <- codes, code not in 0xD800..0xDFFF, into: "", do: <<code::utf8>>)

  @forbidden ~r/[\x{0}-\x{1F}\x{7F}-\x{9F}\x{200E}\x{200F}\x{2028}\x{2029}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u

  property "an error message is valid UTF-8, with no controls, and 200 code points of each text" do
    check all title <- server_text(), description <- server_text() do
      for text <- [title, description] do
        message = Exception.message(%Error{reason: :not_found, status: 404, title: text})
        assert String.valid?(message)
        refute message =~ @forbidden
        assert "not found (HTTP 404): " <> kept = message
        points = String.codepoints(kept)
        assert length(points) <= 200 or (length(points) == 201 and List.last(points) == "…")
      end

      # Media types and statuses are quoted, which can only add escapes.
      message = Exception.message(%Error{reason: :unexpected_media_type, cause: title})
      assert String.valid?(message)
      refute message =~ @forbidden
    end
  end

  property "filters with any characters come back unchanged from the query string" do
    check all next <- binary(min_length: 1),
              ids <-
                list_of(string(:utf8, min_length: 1) |> filter(&(not String.contains?(&1, ","))),
                  min_length: 1,
                  max_length: 3
                ),
              type <- binary(min_length: 1) do
      test = self()

      Req.Test.stub(Server, fn conn ->
        send(test, {:query, Server.query(conn)})
        Server.respond(conn, 404, "{}")
      end)

      Deniro.get_objects(Server.client(), "c", next: next, match: [id: ids, type: type])

      assert_received {:query, query}
      assert query["next"] == next
      assert String.split(query["match[id]"], ",") == ids
      assert query["match[type]"] == type
    end
  end
end
