defmodule Deniro.ClientTest do
  use ExUnit.Case, async: true

  alias Deniro.{Client, Server}

  doctest Client

  @secret "s3cr3t"

  defp headers(client) do
    test = self()

    Req.Test.stub(Server, fn conn ->
      send(test, {:headers, conn.req_headers})
      Server.respond(conn, 200, %{title: "T"})
    end)

    assert {:ok, _} = Deniro.discover(client)
    assert_received {:headers, headers}
    Map.new(headers)
  end

  describe "auth" do
    test "none" do
      refute is_map_key(headers(Server.client()), "authorization")
    end

    test "basic" do
      client = Server.client(auth: {:basic, "user", @secret})
      assert headers(client)["authorization"] == "Basic " <> Base.encode64("user:#{@secret}")
    end

    test "bearer" do
      client = Server.client(auth: {:bearer, @secret})
      assert headers(client)["authorization"] == "Bearer #{@secret}"
    end

    test "a custom header" do
      client = Server.client(auth: {:header, "X-Api-Key", @secret})
      assert headers(client)["x-api-key"] == @secret
    end

    test "mutual TLS, next to the caller's own connect options" do
      client =
        Server.client(
          auth: {:mtls, certfile: "cert.pem", keyfile: "key.pem"},
          req_options: [connect_options: [timeout: 5, transport_opts: [cacertfile: "ca.pem"]]]
        )

      assert Req.Request.get_option(client.request, :connect_options) == [
               timeout: 5,
               transport_opts: [cacertfile: "ca.pem", certfile: "cert.pem", keyfile: "key.pem"]
             ]
    end

    test "several kinds" do
      client =
        Server.client(
          auth: [
            {:mtls, certfile: "cert.pem"},
            {:basic, "user", @secret},
            {:header, "x-api-key", @secret}
          ]
        )

      assert Req.Request.get_option(client.request, :connect_options) ==
               [transport_opts: [certfile: "cert.pem"]]

      headers = headers(client)
      assert headers["authorization"] == "Basic " <> Base.encode64("user:#{@secret}")
      assert headers["x-api-key"] == @secret
    end

    test "takes the place of the caller's own" do
      for auth <- [{:bearer, "a"}, {:header, "authorization", "Bearer a"}],
          own <- [[headers: [{"authorization", "Bearer b"}]]] do
        assert headers(Server.client(auth: auth, req_options: own))["authorization"] == "Bearer a"
      end

      client = Server.client(auth: {:bearer, "a"}, req_options: [auth: {:bearer, "b"}])
      assert headers(client)["authorization"] == "Bearer a"
    end

    test "is there for the caller's own Req steps" do
      test = self()

      see =
        &Req.Request.append_request_steps(&1,
          see: fn request ->
            send(test, {:seen, request.headers})
            request
          end
        )

      auth = [{:bearer, "a"}, {:header, "X-Api-Key", "b"}]
      headers(Server.client(auth: auth, req_options: [plugins: [see]]))
      assert_received {:seen, %{"authorization" => ["Bearer a"], "x-api-key" => ["b"]}}
    end

    test "an mTLS password can be a function, as for :ssl" do
      for password <- [@secret, String.to_charlist(@secret), fn -> @secret end] do
        client = Server.client(auth: {:mtls, password: password})
        [transport_opts: [password: fun]] = client.request.options.connect_options
        assert to_string(fun.()) == @secret
      end
    end

    test "a custom Req step" do
      sign = fn request ->
        Req.Request.append_request_steps(request,
          sign: &Req.Request.put_header(&1, "x-signature", "signed #{&1.url.path}")
        )
      end

      client = Server.client(req_options: [plugins: [sign]])
      assert headers(client)["x-signature"] == "signed /taxii2/"
    end
  end

  test "redirects are not followed, whatever the credentials and options" do
    test = self()

    Req.Test.stub(Server, fn conn ->
      send(test, {:requested, conn.host})

      conn
      |> Plug.Conn.put_resp_header("location", "http://evil.example.net/")
      |> Plug.Conn.send_resp(302, "")
    end)

    for auth <- [nil, {:bearer, @secret}, {:header, "x-api-key", @secret}] do
      client = Server.client(auth: auth, req_options: [redirect: true])
      assert {:error, %Deniro.Error{reason: :http_error, status: 302}} = Deniro.discover(client)
      assert_received {:requested, "example.com"}
      refute_received {:requested, _host}
    end
  end

  describe "new/1" do
    test "keeps secrets out of everything inspect/1 can show" do
      basic = Base.encode64("user:#{@secret}")

      for auth <- [
            {:basic, "user", @secret},
            {:bearer, @secret},
            {:header, "x-api-key", @secret},
            {:mtls, password: @secret},
            {:mtls, password: String.to_charlist(@secret)},
            [{:mtls, password: @secret}, {:basic, "user", @secret}]
          ] do
        client = Server.client(auth: auth)

        for shown <- [inspect(client.request), inspect(client, structs: false, limit: :infinity)],
            secret <- [@secret, basic, inspect(String.to_charlist(@secret), charlists: :as_lists)] do
          refute shown =~ secret
        end
      end
    end

    test "raises for credentials that a header cannot have, without showing them" do
      for {auth, message} <- [
            {{:basic, "user", "#{@secret}\n"}, "the Basic password contains a control character"},
            {{:basic, "#{@secret}\n", "p"}, "the Basic user contains a control character"},
            {{:basic, "#{@secret}:x", "p"}, "the Basic user contains a colon"},
            {{:bearer, "#{@secret}\n"}, "the bearer token contains a control character"},
            {{:bearer, "#{@secret}\d"}, "the bearer token contains a control character"},
            {{:bearer, " #{@secret}"}, "the bearer token starts or ends with whitespace"},
            {{:bearer, "#{@secret}\t"}, "the bearer token starts or ends with whitespace"},
            {{:header, "x-api-key", "#{@secret}\n"},
             "the header value contains a control character"},
            {{:header, "#{@secret} x", "v"}, "the header name is not valid"},
            {{:header, "#{@secret}\n", "v"}, "the header name is not valid"},
            {{:header, "", @secret}, "the header name is not valid"},
            {[{:bearer, @secret}, {:bearer, @secret}], "only one of"},
            {[{:bearer, @secret}, {:basic, "u", @secret}], "only one of"},
            {[{:header, "a", @secret}, {:header, "b", @secret}], "only one of"},
            {[{:header, "Authorization", @secret}, {:basic, "u", @secret}], "only one of"},
            {[{:bearer, @secret}, {:header, "authorization", @secret}], "only one of"},
            {[{:bearer, @secret}, :other], "see t:"}
          ] do
        error = assert_raise ArgumentError, fn -> Server.client(auth: auth) end
        assert Exception.message(error) =~ "invalid :auth: " <> message
        refute Exception.message(error) =~ @secret
      end

      assert %Client{} = Server.client(auth: {:basic, "us er", "a\tb:c é"})
    end

    test "raises for limits that are not valid" do
      for options <- [
            [max_retry_after: -1],
            [max_retry_after: :infinity],
            [max_retry_after: 1.5],
            [max_body_size: 0],
            [max_body_size: "1"],
            [max_body_size: nil]
          ] do
        assert_raise ArgumentError, ~r/expected :max_/, fn -> Server.client(options) end
      end
    end

    test "never shows secrets" do
      for auth <- [
            {:basic, "user", @secret},
            {:bearer, @secret},
            {:header, "x-api-key", @secret},
            {:mtls, password: @secret}
          ] do
        client = Server.client(auth: auth, req_options: [headers: [{"x-other", @secret}]])
        refute inspect(client, structs: true) =~ @secret
      end
    end

    test "never shows credentials in an API root, even malformed ones" do
      for api_root <- ["https://user:#{@secret}@example.com/", "https://user:/#{@secret}@x/"] do
        client = %{Server.client() | api_root: api_root}
        refute inspect(client) =~ @secret
        assert inspect(client) =~ ~s(url: "https://example.com", api_root: "[redacted]")
      end

      refute inspect(Server.client(url: "https://user:/#{@secret}@x/")) =~ @secret
      assert inspect(Server.client(api_root: nil)) =~ "api_root: nil"
    end

    test "accepts plain HTTP on this computer only" do
      for host <- ["localhost:5005", "127.0.0.1", "[::1]:5005"] do
        assert %Client{} = Client.new(url: "http://#{host}", api_root: "/api1/")
      end
    end

    test "raises for options that are not valid, without showing the others" do
      for options <- [
            [auth: {:bearer, @secret}],
            [url: "https://user:#{@secret}@example.com"],
            [url: "ftp://example.com/#{@secret}"],
            [url: "https://"],
            [url: "https://exa mple.com/#{@secret}"],
            [url: "http://example.com/#{@secret}"],
            [url: "http://localhost.example.com"],
            [url: "example.com"],
            [url: "https://example.com", auth: {:token, @secret}],
            [url: "https://example.com", auth: {:bearer, {@secret}}],
            [url: "https://example.com", auth: {:bearer, @secret}, foo: 1]
          ] do
        error = assert_raise ArgumentError, fn -> Client.new(options) end
        refute Exception.message(error) =~ @secret
      end
    end
  end
end
