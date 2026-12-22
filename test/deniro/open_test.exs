defmodule Deniro.OpenTest do
  use ExUnit.Case, async: true

  import Deniro.Server, only: [example: 1, respond: 3]

  alias Deniro.{Client, Error, Server}

  @api_root "4.2-api-root" |> example() |> JSON.decode!()

  # Answers each path with its body, or 404, and reports every request.
  defp serve(routes) do
    test = self()

    Req.Test.stub(Server, fn conn ->
      send(test, {:request, "#{conn.scheme}://#{conn.host}:#{conn.port}#{conn.request_path}"})

      case Map.fetch(routes, conn.request_path) do
        {:ok, {status, body}} -> respond(conn, status, body)
        {:ok, body} -> respond(conn, 200, body)
        :error -> respond(conn, 404, %{title: "Not found"})
      end
    end)
  end

  defp requests do
    receive do
      {:request, url} -> [url | requests()]
    after
      0 -> []
    end
  end

  # Errors are sent to the test process, to check what they show.
  defp assert_no_credentials do
    receive do
      {:error, error} ->
        refute inspect(error) =~ ~r/pw|user|s3cr3t/
        refute Exception.message(error) =~ ~r/pw|user|s3cr3t/
        assert_no_credentials()
    after
      0 -> :ok
    end
  end

  defp open(url, options \\ []) do
    result =
      Deniro.open(
        url,
        [req_options: [plug: {Req.Test, Server}, retry_log_level: false]] ++ options
      )

    with {:error, error} <- result, do: send(self(), {:error, error})
    result
  end

  @discovery "https://example.com:443/taxii2/"

  describe "from discovery" do
    test "an absolute default on the same host, after 2 requests" do
      serve(%{
        "/taxii2/" => %{title: "T", default: "https://example.com/api2/"},
        "/api2/" => @api_root
      })

      assert {:ok, %Client{url: "https://example.com/taxii2/", api_root: api_root} = client} =
               open("https://example.com/taxii2/")

      assert api_root == "https://example.com/api2/"
      assert requests() == [@discovery, "https://example.com:443/api2/"]

      Deniro.list_collections(client)
      assert requests() == ["https://example.com:443/api2/collections/"]
    end

    test "a relative default, resolved against the URL that was fetched" do
      for {default, api_root} <- [
            {"/api1/", "https://example.com/api1/"},
            {"api1/", "https://example.com/taxii2/api1/"},
            {"../api1", "https://example.com/api1/"},
            {"//example.com/api1/", "https://example.com/api1/"}
          ] do
        serve(%{
          "/taxii2/" => %{title: "T", default: default},
          "/api1/" => @api_root,
          "/taxii2/api1/" => @api_root
        })

        assert {:ok, %Client{api_root: ^api_root}} = open("https://example.com/taxii2/")
        assert [@discovery, second] = requests()
        assert second == String.replace(api_root, "example.com", "example.com:443")
      end
    end

    test "a default without a final slash gets one, as MITRE's /api/v21" do
      serve(%{
        "/taxii2/" => %{title: "T", default: "/api/v21", api_roots: ["/api/v21"]},
        "/api/v21/" => %{
          title: "ATT&CK",
          versions: @api_root["versions"],
          max_content_length: "0"
        }
      })

      assert {:ok, %Client{api_root: "https://example.com/api/v21/"}} =
               open("https://example.com")

      assert requests() == [@discovery, "https://example.com:443/api/v21/"]
    end

    test "without a default, the API roots are in the error, as absolute URLs" do
      api_roots = ["/a/", "https://user:pw@example.com/b/", "c/", 5]

      for discovery <- [
            %{title: "T", api_roots: api_roots},
            %{title: "T", api_roots: api_roots, default: ""},
            %{title: "T", api_roots: api_roots, default: nil}
          ] do
        serve(%{"/taxii2/" => discovery})

        assert {:error, %Error{reason: :no_default_api_root, cause: cause}} =
                 open("https://example.com/taxii2/")

        assert cause == %{
                 api_roots: [
                   "https://example.com/a/",
                   "https://example.com/b/",
                   "https://example.com/taxii2/c/"
                 ]
               }

        assert requests() == [@discovery]
      end

      assert_no_credentials()

      serve(%{"/taxii2/" => %{title: "T"}})
      assert {:error, error} = open("https://example.com/taxii2/")
      assert error.cause == %{api_roots: []}
      assert Exception.message(error) =~ "no default API root"
    end

    test "a default elsewhere is not requested" do
      for {default, api_root} <- [
            {"https://evil.example.net/api1/", "https://evil.example.net/api1/"},
            {"https://example.com:8443/api1/", "https://example.com:8443/api1/"},
            {"http://example.com/api1/", "http://example.com/api1/"},
            {"//evil.example.net/api1/", "https://evil.example.net/api1/"},
            # Another host wins over what cannot be used in itself.
            {"https://user:pw@evil.example.net/api1?a=1#b",
             "https://evil.example.net/api1/?a=1#b"},
            {"http://example.com/api 1/", "http://example.com/api 1/"},
            {"https://exa mple.com/api1/", "https://exa mple.com/api1/"}
          ] do
        serve(%{"/taxii2/" => %{title: "T", default: default}})

        assert {:error, %Error{reason: :api_root_elsewhere, cause: cause} = error} =
                 open("https://example.com/taxii2/", auth: {:bearer, "s3cr3t"})

        assert cause == %{api_root: api_root}
        assert Exception.message(error) =~ "build a Deniro.Client"
        assert requests() == [@discovery]
      end

      assert_no_credentials()
    end

    test "a default that cannot be used in itself is not requested" do
      for {default, api_root} <- [
            {"/api1/?a=1", "https://example.com/api1/?a=1"},
            {"/api1?", "https://example.com/api1/?"},
            {"/api1/#top", "https://example.com/api1/#top"},
            {"https://user:pw@example.com/api1", "https://example.com/api1/"},
            {"//user@example.com/api1/", "https://example.com/api1/"},
            {"/api 1/", "https://example.com/api 1/"},
            {"https:///api1/", "https:///api1/"},
            {"//", "https://"},
            {5, 5},
            {["/api1/"], ["/api1/"]},
            {%{"url" => "/api1/"}, %{"url" => "/api1/"}},
            {true, true}
          ] do
        serve(%{"/taxii2/" => %{title: "T", default: default}, "/api1/" => @api_root})

        assert {:error, %Error{reason: :invalid_api_root, cause: cause} = error} =
                 open("https://example.com/taxii2/", auth: {:bearer, "s3cr3t"})

        assert cause == %{api_root: api_root}
        assert Exception.message(error) =~ "cannot be used"
        assert requests() == [@discovery]
      end

      assert_no_credentials()
    end

    test "a default over 2,048 bytes is not requested, and its cause is cut to 200 bytes" do
      # 29 + 2,020 bytes: without userinfo, 200 bytes would end inside an é.
      long = "https://user:pw@example.com/a" <> String.duplicate("é", 1010)
      far = "https://evil.example.net/" <> String.duplicate("a", 2024)

      for {default, api_root} <- [
            {long, "https://example.com/a" <> String.duplicate("é", 89)},
            {"/" <> String.duplicate("a", 2048), "/" <> String.duplicate("a", 199)},
            {"https://" <> String.duplicate("u", 2026) <> "@example.com/a/",
             "https://example.com/a/"},
            # Checked before it is resolved, so before another host.
            {far, binary_part(far, 0, 200)}
          ] do
        assert byte_size(default) == 2049
        serve(%{"/taxii2/" => %{title: "T", default: default}})

        assert {:error, %Error{reason: :invalid_api_root, cause: cause} = error} =
                 open("https://example.com/taxii2/", auth: {:bearer, "s3cr3t"})

        assert cause == %{api_root: api_root}
        assert byte_size(Exception.message(error)) < 1000
        assert requests() == [@discovery]
      end

      assert_no_credentials()
    end

    test "a default of 2,048 bytes is used" do
      default = "/" <> String.duplicate("a", 2046) <> "/"
      serve(%{"/taxii2/" => %{title: "T", default: default}, default => @api_root})

      assert {:ok, client} = open("https://example.com/taxii2/")
      assert client.api_root == "https://example.com" <> default
      assert requests() == [@discovery, "https://example.com:443" <> default]
    end

    test "a default on plain HTTP is allowed on this computer, as the URL is" do
      serve(%{"/taxii2/" => %{title: "T", default: "/api1/"}, "/api1/" => @api_root})
      assert {:ok, client} = open("http://localhost:5005/taxii2/")
      assert client.api_root == "http://localhost:5005/api1/"
      assert requests() == ["http://localhost:5005/taxii2/", "http://localhost:5005/api1/"]
    end

    test "a default that is not an API root" do
      for body <- [%{title: "T", default: "/api1/"}, [], %{}] do
        serve(%{"/taxii2/" => %{title: "T", default: "/api1/"}, "/api1/" => body})

        assert {:error, %Error{reason: :not_taxii_endpoint, cause: cause}} =
                 open("https://example.com/taxii2/")

        assert cause == %{url: "https://example.com/api1/"}
        assert length(requests()) == 2
      end
    end

    test "an error of the API root is returned as it is" do
      serve(%{"/taxii2/" => %{title: "T", default: "/api1/"}})
      assert {:error, %Error{reason: :not_found}} = open("https://example.com/taxii2/")
    end
  end

  describe "from an API root" do
    test "1 request, with the URL as api_root" do
      serve(%{"/api1/" => @api_root})

      assert {:ok, %Client{url: "https://example.com/api1/", api_root: api_root}} =
               open("https://example.com/api1/")

      assert api_root == "https://example.com/api1/"
      assert requests() == ["https://example.com:443/api1/"]
    end

    test "a final slash is added to the path" do
      serve(%{"/api1/" => @api_root, "/prefix/api/v21/" => @api_root})

      for {url, path} <- [
            {"https://example.com/api1", "/api1/"},
            {"https://example.com/prefix/api/v21", "/prefix/api/v21/"},
            {"HTTPS://example.com:443/api1", "/api1/"}
          ] do
        assert {:ok, %Client{url: client_url, api_root: api_root}} = open(url)
        assert client_url == url <> "/"
        assert api_root == "https://example.com" <> path
        assert requests() == ["https://example.com:443" <> path]
      end
    end

    test "with the fields of discovery too, it is still an API root" do
      serve(%{"/api1/" => Map.merge(@api_root, %{"default" => "/api2/", "api_roots" => []})})

      assert {:ok, %Client{api_root: "https://example.com/api1/"}} =
               open("https://example.com/api1/")

      assert length(requests()) == 1
    end

    test "max_content_length can be a string, as MITRE's" do
      serve(%{"/api1/" => %{@api_root | "max_content_length" => "0"}})
      assert {:ok, %Client{}} = open("https://example.com/api1/")
    end

    test "versions has to have TAXII 2.1, matched as the media type of a response" do
      for versions <- [
            ["application/taxii+json;version=2.0", "Application/TAXII+JSON; Version=\"2.1\""],
            ["application/taxii+json;charset=utf-8;version=2.1"]
          ] do
        serve(%{"/api1/" => %{@api_root | "versions" => versions}})
        assert {:ok, %Client{}} = open("https://example.com/api1/")
      end

      for versions <- [
            [],
            ["application/taxii+json;version=2.0"],
            ["application/taxii+json"],
            ["application/json", "application/stix+json;version=2.1"],
            ["application/taxii+json;version=2.1x", 2.1, nil]
          ] do
        serve(%{"/api1/" => %{@api_root | "versions" => versions}})

        assert {:error, %Error{reason: :unsupported_taxii_version, cause: ^versions} = error} =
                 open("https://example.com/api1/")

        assert Exception.message(error) =~ "only TAXII 2.1 is supported"
      end
    end
  end

  describe "which URL is requested" do
    test "a bare host, or its root, is discovery at /taxii2/" do
      serve(%{"/taxii2/" => %{title: "T", default: "/api1/"}, "/api1/" => @api_root})

      for url <- ["https://example.com", "https://example.com/"] do
        assert {:ok, %Client{url: ^url, api_root: "https://example.com/api1/"}} = open(url)
        assert requests() == [@discovery, "https://example.com:443/api1/"]
      end
    end

    test "/taxii2 under a prefix is requested as given, as discover/1 does" do
      path = "/api/services/taxii/v2/taxii/taxii2"

      serve(%{
        path => %{title: "T", default: "api1/"},
        "/api/services/taxii/v2/taxii/api1/" => @api_root
      })

      assert {:ok, client} = open("https://example.com" <> path)
      assert client.url == "https://example.com" <> path
      assert client.api_root == "https://example.com/api/services/taxii/v2/taxii/api1/"
      assert [first, _api_root] = requests()
      assert first == "https://example.com:443" <> path

      assert {:ok, _discovery} = Deniro.discover(client)
      assert requests() == [first]
    end

    test "/taxii2 at the root gets its slash" do
      serve(%{"/taxii2/" => %{title: "T", default: "/api1/"}, "/api1/" => @api_root})

      assert {:ok, %Client{url: "https://example.com/taxii2/"}} =
               open("https://example.com/taxii2")

      assert hd(requests()) == @discovery
    end
  end

  describe "errors" do
    test "a reply that is neither discovery nor an API root" do
      for body <- [[], %{a: 1}, %{title: 5}, ~s("text"), %{versions: [], max_content_length: nil}] do
        serve(%{"/api1/" => body, "/taxii2/" => body})

        for {url, fetched} <- [
              {"https://example.com/api1", "https://example.com/api1/"},
              {"https://example.com", "https://example.com/taxii2/"}
            ] do
          assert {:error, %Error{reason: :not_taxii_endpoint, cause: %{url: ^fetched}} = error} =
                   open(url)

          assert Exception.message(error) ==
                   "#{inspect(fetched)} is neither a TAXII 2.1 discovery URL nor an API root"

          assert length(requests()) == 1
        end
      end
    end

    test "401 on the first request, without the secret" do
      serve(%{"/taxii2/" => {401, %{title: "Unauthorized"}}})

      for auth <- [{:basic, "nicholas", "s3cr3t"}, {:bearer, "s3cr3t"}] do
        assert {:error, %Error{reason: :unauthorized, status: 401} = error} =
                 open("https://example.com/taxii2/", auth: auth)

        refute inspect(error) =~ "s3cr3t"
        refute Exception.message(error) =~ "s3cr3t"
        assert requests() == [@discovery]
      end
    end

    test "options and URLs that are not valid raise, without a request" do
      serve(%{})

      for {url, options, message} <- [
            {"https://example.com", [url: "https://example.com"], ~r/:url/},
            {"https://example.com", [api_root: "/api1/"], ~r/:api_root/},
            {"https://example.com/taxii2/?a=1", [], ~r/query or a fragment/},
            {"https://example.com/taxii2/?", [], ~r/query or a fragment/},
            {"https://example.com/taxii2/#top", [], ~r/query or a fragment/},
            {"http://example.com/taxii2/", [], ~r/needs HTTPS/},
            {"https://user:s3cr3t@example.com/taxii2/", [], ~r/cannot have credentials/},
            {"https:///taxii2/", [], ~r/host/},
            {"example.com", [], ~r/host/},
            {"https://exa mple.com", [], ~r/HTTPS URL/},
            {:url, [], ~r/string/},
            {"https://example.com", [page_interval: -1], ~r/:page_interval/}
          ] do
        error = assert_raise ArgumentError, message, fn -> open(url, options) end
        refute Exception.message(error) =~ "s3cr3t"
      end

      assert requests() == []
    end

    test "open!/2 returns the client or raises Deniro.Error" do
      serve(%{"/api1/" => @api_root})
      assert %Client{api_root: "https://example.com/api1/"} = open!("https://example.com/api1")

      serve(%{"/api1/" => []})

      assert_raise Error, ~r/neither a TAXII 2.1 discovery URL/, fn ->
        open!("https://example.com/api1")
      end
    end
  end

  defp open!(url),
    do: Deniro.open!(url, req_options: [plug: {Req.Test, Server}, retry_log_level: false])
end
