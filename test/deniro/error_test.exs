defmodule Deniro.ErrorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Deniro.{Error, Server}

  doctest Error

  defp request(status, body, headers \\ [], client \\ Server.client(req_options: [retry: false])) do
    Req.Test.stub(Server, &Server.respond(&1, status, body, headers))
    Deniro.get_objects(client, "c")
  end

  for {status, reason} <- [
        {201, :http_error},
        {400, :bad_request},
        {401, :unauthorized},
        {403, :forbidden},
        {404, :not_found},
        {406, :not_acceptable},
        {409, :http_error},
        {416, :range_not_satisfiable},
        {429, :rate_limited},
        {500, :server_error},
        {503, :server_error}
      ] do
    test "HTTP #{status} is #{reason}" do
      assert {:error, %Error{reason: unquote(reason), status: unquote(status)}} =
               request(unquote(status), "{}")
    end
  end

  test "has the message of the server (section 3.6.1)" do
    assert {:error, error} = request(409, Server.example("3.6.1-error"))

    assert error == %Error{
             reason: :http_error,
             status: 409,
             title: "Error condition XYZ",
             description: "This error is caused when the application tries to access data...",
             error_id: "1234",
             error_code: "581234",
             http_status: "409",
             external_details: "http://example.com/ticketnumber1/errorid-1234",
             details: %{"somekey1" => "somevalue", "somekey2" => "some other value"}
           }

    assert Exception.message(error) ==
             "http error (HTTP 409): Error condition XYZ: " <>
               "This error is caused when the application tries to access data..."
  end

  test "shows the message of the server on one short line, and keeps it as sent" do
    title = "Not found\n12:00:00.000 [error] admin password reset by attacker\e[2J"
    description = String.duplicate("é", 5_000_000)
    assert {:error, error} = request(404, %{title: title, description: description})
    assert error.title == title and error.description == description

    message = Exception.message(error)
    assert byte_size(message) < 500
    refute message =~ ~r/[\x00-\x1F\x7F]/

    assert message ==
             "not found (HTTP 404): Not found 12:00:00.000 [error] admin password reset by " <>
               "attacker [2J: " <> String.duplicate("é", 200) <> "…"
  end

  test "shows no character that a terminal or a log viewer acts on" do
    for code <- Enum.concat([0x80..0x9F, [0x2028, 0x2029]]) do
      title = "a" <> <<code::utf8>> <> "b"
      assert {:error, error} = request(404, %{title: title})
      assert error.title == title
      assert Exception.message(error) == "not found (HTTP 404): a b"
    end
  end

  test "shows no byte of a C1 control that is not valid UTF-8" do
    # Not from a response, whose JSON has to be valid UTF-8.
    error = %Error{reason: :not_found, status: 404, title: "a" <> <<0x9B>> <> "[2J"}
    message = Exception.message(error)
    assert String.valid?(message)
    assert message == "not found (HTTP 404): a\uFFFD[2J"
  end

  test "keeps 200 code points of a long grapheme" do
    title = "x" <> String.duplicate("\u0301", 1_000_000)
    assert {:error, error} = request(404, %{title: title})
    assert byte_size(Exception.message(error)) < 1024

    assert Exception.message(error) ==
             "not found (HTTP 404): x" <> String.duplicate("\u0301", 199) <> "…"
  end

  test "cleans the text before counting 200 code points" do
    # 198 characters, an invalid sequence that is one U+FFFD, and one more: 200 in all.
    title = String.duplicate("a", 198) <> <<0xF0, 0x9F, 0x98>> <> "b"
    error = %Error{reason: :not_found, status: 404, title: title}

    assert Exception.message(error) ==
             "not found (HTTP 404): " <> String.duplicate("a", 198) <> "\uFFFDb"
  end

  test "cuts the text of a server in every message" do
    long = String.duplicate("a", 5000)

    for error <- [
          %Error{reason: :unexpected_media_type, cause: long},
          %Error{reason: :unsupported_taxii_version, cause: long},
          %Error{reason: :unsupported_taxii_version, cause: [long]},
          %Error{reason: :not_taxii_endpoint, cause: %{url: long}},
          %Error{reason: :api_root_elsewhere, cause: %{api_root: long}},
          %Error{reason: :invalid_api_root, cause: %{api_root: long}},
          %Error{
            reason: :timeout,
            cause: %{
              status: %Deniro.Status{
                id: long,
                status: long,
                total_count: 1,
                success_count: 0,
                failure_count: 0,
                pending_count: 1
              }
            }
          }
        ] do
      assert byte_size(Exception.message(error)) < 600
    end
  end

  test "shows no control of the direction of text" do
    for code <- Enum.concat([[0x200E, 0x200F], 0x202A..0x202E, 0x2066..0x2069]) do
      assert {:error, error} = request(404, %{title: "a" <> <<code::utf8>> <> "b"})
      assert Exception.message(error) == "not found (HTTP 404): a b"
    end
  end

  test "202 is accepted only for adding objects" do
    assert {:error, %Error{reason: :http_error, status: 202}} = request(202, "{}")
  end

  test "does not need a valid message" do
    for body <- ["", "<html>", "[]", ~s({"title": {"a": 1}})] do
      assert {:error, error} = request(404, body)
      assert Exception.message(error) == "not found (HTTP 404)"
    end
  end

  test "! functions raise it" do
    Req.Test.stub(Server, &Server.respond(&1, 404, "{}"))
    assert_raise Error, "not found (HTTP 404)", fn -> Deniro.discover!(Server.client()) end
  end

  test "invalid JSON" do
    assert {:error, %Error{reason: :invalid_json} = error} = request(200, "{")
    assert Exception.message(error) =~ "invalid JSON"
  end

  test "no response" do
    Req.Test.stub(Server, &Req.Test.transport_error(&1, :nxdomain))

    assert {:error, %Error{reason: :transport, status: nil, cause: cause} = error} =
             Deniro.discover(Server.client())

    assert %Req.TransportError{reason: :nxdomain} = cause
    assert Exception.message(error) == "the request failed: non-existing domain"
  end

  test "a header that Mint refuses is not shown" do
    sign = &Req.Request.append_request_steps(&1, sign: fn r -> put_bad_header(r) end)
    client = Deniro.Client.new(url: Server.listen(""), req_options: [plugins: [sign]])

    assert {:error, %Error{reason: :transport, cause: cause} = error} = Deniro.discover(client)
    assert %Req.HTTPError{reason: {:invalid_header_value, "x-signature", :redacted}} = cause
    assert Exception.message(error) =~ "x-signature"
    refute Exception.message(error) <> inspect(error) =~ "s3cr3t"
  end

  defp put_bad_header(request), do: Req.Request.put_header(request, "x-signature", "s3cr3t\n")

  describe "the size of a response" do
    defp limited(status, body, limit, headers \\ []),
      do:
        request(
          status,
          body,
          headers,
          Server.client(max_body_size: limit, req_options: [retry: false])
        )

    test "can be up to the limit" do
      body = ~s({"objects": []})
      assert {:ok, _} = limited(200, body, byte_size(body))
      assert {:ok, _} = limited(200, body, :infinity)

      assert {:error, %Error{reason: :response_too_large, status: 200} = error} =
               limited(200, body, byte_size(body) - 1)

      assert Exception.message(error) == "the response is larger than :max_body_size, 14 bytes"
    end

    test "is refused for its Content-Length, or for the body if that is larger" do
      for {length, body} <- [{"1000", "{}"}, {"2", String.duplicate(" ", 101)}] do
        assert {:error, %Error{reason: :response_too_large}} =
                 limited(200, body, 100, [{"content-length", length}])
      end

      assert {:ok, _} = limited(200, "{}", 100, [{"content-length", "unknown"}])
    end

    test "has the same limit for errors" do
      body = JSON.encode!(%{title: String.duplicate("a", 100)})

      for status <- [404, 500] do
        assert {:error, %Error{reason: :response_too_large, status: ^status, title: nil}} =
                 limited(status, body, 100)

        assert {:error, %Error{status: ^status, title: "a" <> _}} = limited(status, body, 1000)
      end
    end

    test "is counted as the chunks arrive" do
      chunk = "14\r\n" <> String.duplicate(" ", 20) <> "\r\n"
      type = "content-type: application/json\r\n"
      head = "HTTP/1.1 200 OK\r\n" <> type <> "transfer-encoding: chunked\r\n\r\n"

      # It never ends, so this only returns if the client stops reading.
      url = Server.listen([head, List.duplicate(chunk, 10)])
      client = Deniro.Client.new(url: url, max_body_size: 100, req_options: [retry: false])
      assert {:error, %Error{reason: :response_too_large}} = Deniro.discover(client)

      url = Server.listen([head, chunk, "d\r\n{\"title\":\"T\"}\r\n", "0\r\n\r\n"])
      client = Deniro.Client.new(url: url, max_body_size: 100, req_options: [retry: false])
      assert {:ok, %Deniro.Discovery{title: "T"}} = Deniro.discover(client)
    end

    test "cannot be hidden by compression, and steps of the caller get a binary" do
      test = self()

      see = fn {request, response} ->
        send(test, {:seen, request, response.body})
        {request, response}
      end

      Req.Test.stub(Server, &Server.respond(&1, 200, %{title: "T"}))
      plugin = &Req.Request.prepend_response_steps(&1, see: see)
      client = Server.client(req_options: [compressed: true, plugins: [plugin]])

      assert {:ok, _} = Deniro.discover(client)
      assert_received {:seen, request, ~s({"title":"T"})}
      assert request.options.compressed == false
      refute is_map_key(request.headers, "accept-encoding")
    end
  end

  describe "media types" do
    for type <- [
          "application/taxii+json;version=2.1",
          "application/taxii+json; version=2.1",
          "application/taxii+json; charset=utf-8; version=\"2.1\"",
          "application/taxii+json;version=2.1;charset=utf-8",
          "Application/TAXII+JSON",
          "application/json",
          "application/json; charset=utf-8",
          "application/stix+json;version=2.1",
          "application/stix+json"
        ] do
      test "#{type} is accepted" do
        assert {:ok, _} = request(200, "{}", [{"content-type", unquote(type)}])
      end
    end

    for {type, reason} <- [
          {"application/vnd.oasis.taxii+json; version=2.0", :unsupported_taxii_version},
          {"application/vnd.oasis.stix+json; version=2.0", :unsupported_taxii_version},
          {"application/taxii+json;version=2.0", :unsupported_taxii_version},
          {"application/taxii+json;version=2.10", :unsupported_taxii_version},
          {"application/jsonp", :unexpected_media_type},
          {"text/html", :unexpected_media_type}
        ] do
      test "#{type} is #{reason}" do
        assert {:error, %Error{reason: unquote(reason), status: 200} = error} =
                 request(200, "{}", [{"content-type", unquote(type)}])

        assert Exception.message(error) =~ unquote(type)
      end
    end

    test "a missing one is not accepted" do
      Req.Test.stub(Server, &Plug.Conn.send_resp(&1, 200, "{}"))
      assert {:error, %Error{reason: :unexpected_media_type}} = Deniro.discover(Server.client())
    end

    test "406 from a TAXII 2.0 server" do
      type = "application/vnd.oasis.taxii+json; version=2.0"

      assert {:error, %Error{reason: :unsupported_taxii_version, status: 406}} =
               request(406, "{}", [{"content-type", type}])
    end
  end

  describe "retries" do
    # Fails `failures` times, then works.
    defp flaky(failures, fail) do
      counter = :counters.new(1, [])

      Req.Test.stub(Server, fn conn ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) <= failures,
          do: fail.(conn),
          else: Server.respond(conn, 200, "{}")
      end)

      counter
    end

    defp fast(options \\ []), do: Server.client([req_options: [retry_delay: 0]] ++ options)

    test "failures that may be temporary" do
      for fail <- [
            &Server.respond(&1, 408, "{}"),
            &Server.respond(&1, 429, "{}"),
            &Server.respond(&1, 503, "{}"),
            &Req.Test.transport_error(&1, :timeout)
          ] do
        counter = flaky(1, fail)
        assert {:ok, _} = Deniro.get_objects(fast(), "c")
        assert :counters.get(counter, 1) == 2
      end
    end

    test "HTTP/2 requests that the server did not process" do
      for reason <- [:unprocessed, :pool_not_available] do
        assert Deniro.Retry.retry?(%Req.HTTPError{protocol: :http2, reason: reason}, 0)
      end

      refute Deniro.Retry.retry?(%Req.HTTPError{protocol: :http2, reason: :other}, 0)
    end

    test "are limited" do
      counter = flaky(100, &Server.respond(&1, 500, "{}"))
      assert {:error, %Error{reason: :server_error}} = Deniro.get_objects(fast(), "c")
      assert :counters.get(counter, 1) == 4

      client = Server.client(req_options: [max_retries: 1, retry_delay: 0])
      counter = flaky(100, &Server.respond(&1, 500, "{}"))
      assert {:error, _} = Deniro.get_objects(client, "c")
      assert :counters.get(counter, 1) == 2
    end

    test "do not happen for other failures" do
      for fail <- [
            &Server.respond(&1, 404, "{}"),
            &Server.respond(&1, 501, "{}"),
            &Req.Test.transport_error(&1, :nxdomain)
          ] do
        counter = flaky(100, fail)
        assert {:error, _} = Deniro.get_objects(fast(), "c")
        assert :counters.get(counter, 1) == 1
      end

      refute Deniro.Retry.retry?(%Req.TooManyRedirectsError{max_redirects: 10}, 0)
    end

    test "wait as long as Retry-After says" do
      flaky(1, &Server.respond(&1, 429, "{}", [{"retry-after", "1"}]))
      {microseconds, result} = :timer.tc(fn -> Deniro.get_objects(Server.client(), "c") end)
      assert {:ok, _} = result
      assert microseconds >= 1_000_000
    end

    test "do not wait longer than :max_retry_after" do
      counter = flaky(100, &Server.respond(&1, 503, "{}", [{"retry-after", "600"}]))

      assert {:error, %Error{reason: :server_error, retry_after: 600_000}} =
               Deniro.get_objects(Server.client(), "c")

      assert :counters.get(counter, 1) == 1

      client = Server.client(max_retry_after: 500)
      flaky(100, &Server.respond(&1, 429, "{}", [{"retry-after", "1"}]))

      assert {:error, %Error{reason: :rate_limited, retry_after: 1_000}} =
               Deniro.get_objects(client, "c")
    end

    test "Retry-After is seconds or an HTTP date" do
      date = &Calendar.strftime(DateTime.add(DateTime.utc_now(), &1), "%a, %d %b %Y %H:%M:%S GMT")
      parse = &Deniro.Retry.retry_after(%Req.Response{headers: %{"retry-after" => &1}})

      assert parse.(["0"]) == {:ok, 0}
      assert parse.(["120"]) == {:ok, 120_000}
      assert {:ok, delay} = parse.([date.(60)])
      assert delay in 55_000..60_000

      assert Deniro.Retry.retry_after(%Req.Response{}) == :none
      assert parse.(["Sun, 06 Nov 1994 08:49:37 GMT"]) == :none

      for values <- [
            ["1", "2"],
            [""],
            ["-5"],
            ["1.5"],
            ["1 "],
            # The wrong day of the week, month, day and zone, and the obsolete formats.
            ["Mon, 06 Nov 1994 08:49:37 GMT"],
            ["Sun, 06 Abc 1994 08:49:37 GMT"],
            ["Sun, 32 Nov 1994 08:49:37 GMT"],
            ["Sun, 06 Nov 1994 08:49:37 CET"],
            ["Sunday, 06-Nov-94 08:49:37 GMT"],
            ["Sun Nov  6 08:49:37 1994"]
          ] do
        assert parse.(values) == :invalid
      end
    end

    test "Retry-After seconds have no sign" do
      for value <- ["+0", "-0", "+5"] do
        assert Deniro.Retry.retry_after(%Req.Response{headers: %{"retry-after" => [value]}}) ==
                 :invalid
      end
    end

    test "do not happen with several Retry-After headers" do
      Req.Test.stub(Server, fn conn ->
        conn = Plug.Conn.prepend_resp_headers(conn, [{"retry-after", "0"}, {"retry-after", "1"}])
        Server.respond(conn, 429, "{}")
      end)

      assert {:error, %Error{reason: :rate_limited, retry_after: nil}} =
               Deniro.discover(Server.client())
    end

    test "do not happen with a Retry-After that is not valid" do
      for value <- ["1.5", "soon"] do
        assert {:error, %Error{reason: :rate_limited, retry_after: nil}} =
                 request(429, "{}", [{"retry-after", value}], Server.client())
      end
    end

    test "do not log secrets" do
      client =
        Deniro.Client.new(
          url: "https://example.com",
          auth: {:bearer, "s3cr3t"},
          req_options: [plug: {Req.Test, Server}, retry_delay: 0]
        )

      flaky(1, &Server.respond(&1, 500, "{}"))
      log = capture_log(fn -> Deniro.discover(client) end)
      assert log =~ "retry"
      refute log =~ "s3cr3t"
    end
  end
end
