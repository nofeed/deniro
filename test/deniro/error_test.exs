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
