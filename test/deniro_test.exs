defmodule DeniroTest do
  use ExUnit.Case, async: true

  import Deniro.Server, only: [client: 0, client: 1, example: 1, query: 1, respond: 3, respond: 4]

  alias Deniro.{
    ApiRoot,
    Collection,
    Discovery,
    Envelope,
    Error,
    Manifest,
    ManifestRecord,
    Server,
    Status,
    StatusDetails,
    UpcaseDecoder,
    Versions
  }

  setup do
    Req.Test.stub(Deniro, &Server.examples/1)
    Req.Test.stub(Server, &Server.examples/1)
  end

  doctest Deniro

  @collection "91a7b528-80eb-42ed-a74d-c6fbd5a26116"
  @indicator "indicator--252c7c11-daf2-42bd-843b-be65edca9f61"

  defp stub(fun), do: Req.Test.stub(Server, fun)
  defp stub_body(body, headers \\ []), do: stub(&respond(&1, 200, body, headers))

  # Answers everything with an empty page and reports the request.
  defp capture do
    test = self()

    stub(fn conn ->
      send(test, {:request, conn})
      respond(conn, 200, %{})
    end)
  end

  describe "resources" do
    test "discovery (section 4.1)" do
      assert {:ok,
              %Discovery{
                title: "Some TAXII Server",
                contact: "string containing contact information",
                default: "https://example.com/api2/",
                api_roots: [_, _, "https://example.net/trustgroup1/"]
              }} = Deniro.discover(client())

      assert %Discovery{} = Deniro.discover!(client())
    end

    test "discovery is at the root of the server and needs no API root" do
      capture()
      client = client(url: "https://example.com/some/path", api_root: nil)
      assert {:error, %Error{reason: :invalid_response}} = Deniro.discover(client)
      assert_received {:request, %{request_path: "/taxii2/", method: "GET"}}
    end

    test "API root (section 4.2)" do
      assert {:ok, %ApiRoot{max_content_length: 104_857_600} = api_root} =
               Deniro.get_api_root(client())

      assert Deniro.get_api_root!(client()) == api_root
    end

    test "API root of MITRE, whose max_content_length is a string" do
      stub_body(%{title: "ATT&CK", versions: [], max_content_length: "0"})
      assert {:ok, %ApiRoot{max_content_length: "0"}} = Deniro.get_api_root(client())
    end

    test "status (section 4.3)" do
      id = "2d086da7-4bdc-4f91-900e-d77486753710"

      assert {:ok,
              %Status{
                id: ^id,
                status: "pending",
                request_timestamp: ~U[2016-11-02 12:34:34.12345Z],
                total_count: 4,
                successes: [%StatusDetails{message: nil}],
                failures: [%StatusDetails{message: "Unable to process object"}],
                pendings: [%StatusDetails{}, %StatusDetails{}]
              } = status} = Deniro.get_status(client(), id)

      assert Deniro.get_status!(client(), id) == status
    end

    test "status without details or timestamp" do
      stub_body(%{
        id: "1",
        status: "complete",
        total_count: 0,
        success_count: 0,
        failure_count: 0,
        pending_count: 0
      })

      assert {:ok, %Status{request_timestamp: nil, successes: [], failures: [], pendings: []}} =
               Deniro.get_status(client(), "1")
    end

    test "collections (section 5.1)" do
      assert {:ok, [%Collection{id: @collection}, %Collection{}] = collections} =
               Deniro.list_collections(client())

      assert Deniro.list_collections!(client()) == collections
    end

    test "no collections" do
      stub_body(%{})
      assert Deniro.list_collections(client()) == {:ok, []}
    end

    test "collection (section 5.2)" do
      assert {:ok, %Collection{can_read: true, can_write: false, alias: nil} = collection} =
               Deniro.get_collection(client(), @collection)

      assert Deniro.get_collection!(client(), @collection) == collection
    end

    test "manifest (section 5.3)" do
      assert {:ok, %Manifest{more: false, objects: [first, _]} = manifest} =
               Deniro.get_manifest(client(), @collection)

      assert %ManifestRecord{
               date_added: ~U[2016-11-04 03:04:05.100000Z],
               version: "2016-11-03T12:30:59.000Z",
               media_type: "application/stix+json;version=2.1"
             } = first

      assert Deniro.get_manifest!(client(), @collection) == manifest
    end

    test "envelope (sections 3.7, 5.4 and 5.6)" do
      assert {:ok,
              %Envelope{
                more: true,
                next: "123456789",
                objects: [%{"type" => "indicator", "id" => @indicator}],
                errors: []
              } = envelope} = Deniro.get_objects(client(), @collection)

      assert Deniro.get_objects!(client(), @collection) == envelope
      assert Deniro.get_object(client(), @collection, @indicator) == {:ok, envelope}
      assert Deniro.get_object!(client(), @collection, @indicator) == envelope
    end

    test "versions (section 5.8)" do
      assert {:ok, %Versions{more: false, versions: [_, "2016-11-03T12:31:00.000Z"]} = versions} =
               Deniro.get_object_versions(client(), @collection, @indicator)

      assert Deniro.get_object_versions!(client(), @collection, @indicator) == versions
    end

    test "empty pages" do
      stub_body(%{})
      assert Deniro.get_objects(client(), "c") == {:ok, %Envelope{}}
      assert Deniro.get_manifest(client(), "c") == {:ok, %Manifest{}}
      assert Deniro.get_object_versions(client(), "c", "o") == {:ok, %Versions{}}

      stub_body(%{objects: nil})
      assert Deniro.get_objects(client(), "c") == {:ok, %Envelope{}}
    end

    test "unknown properties are kept in custom (section 7.1)" do
      stub_body(%{title: "T", x_acmeinc_scoring: %{impact: "high"}, description: nil})

      assert {:ok, %Discovery{description: nil, custom: custom}} = Deniro.discover(client())
      assert custom == %{"x_acmeinc_scoring" => %{"impact" => "high"}}
    end

    test "properties named like fields that this library adds are custom too" do
      custom = %{"errors" => 1, "date_added_first" => 2, "date_added_last" => 3}
      stub_body(custom)

      for {:ok, page} <- [
            Deniro.get_objects(client(), "c"),
            Deniro.get_manifest(client(), "c"),
            Deniro.get_object_versions(client(), "c", "o")
          ] do
        assert page.custom == custom
        assert page.date_added_last == nil
      end
    end

    test "dates of the page come from the headers (section 3.2)" do
      headers = [
        {"x-taxii-date-added-first", "2016-11-03T12:30:59.000001Z"},
        {"x-taxii-date-added-last", "2016-11-03T14:30:59.5+02:00"}
      ]

      stub_body(%{}, headers)

      for {:ok, page} <- [
            Deniro.get_objects(client(), "c"),
            Deniro.get_manifest(client(), "c"),
            Deniro.get_object_versions(client(), "c", "o")
          ] do
        assert page.date_added_first == ~U[2016-11-03 12:30:59.000001Z]
        assert page.date_added_last == ~U[2016-11-03 12:30:59.5Z]
      end
    end

    test "date headers can be ISO 8601 that is not RFC 3339" do
      stub_body(%{}, [{"x-taxii-date-added-last", "2016-11-03 14:30:59+02"}])

      assert {:ok, %Envelope{date_added_last: ~U[2016-11-03 12:30:59Z]}} =
               Deniro.get_objects(client(), "c")
    end

    test "a date header that is not a timestamp is nil" do
      stub_body(%{}, [{"x-taxii-date-added-last", "timestamp"}])
      assert {:ok, %Envelope{date_added_last: nil}} = Deniro.get_objects(client(), "c")
    end
  end

  describe "invalid resources" do
    for {body, resource, call} <- [
          {[], "discovery", quote(do: Deniro.discover())},
          {%{}, "api-root", quote(do: Deniro.get_api_root())},
          {%{}, "status", quote(do: Deniro.get_status("1"))},
          {[], "collections", quote(do: Deniro.list_collections())},
          {%{collections: %{}}, "list", quote(do: Deniro.list_collections())},
          {%{collections: [%{}]}, "collection", quote(do: Deniro.list_collections())},
          {%{id: "1", title: "T", can_read: "yes", can_write: true}, "collection",
           quote(do: Deniro.get_collection("1"))},
          {[], "envelope", quote(do: Deniro.get_objects("1"))},
          {%{objects: "none"}, "envelope", quote(do: Deniro.get_objects("1"))},
          {[], "manifest", quote(do: Deniro.get_manifest("1"))},
          {%{objects: [%{}]}, "manifest-record", quote(do: Deniro.get_manifest("1"))},
          {%{objects: [%{id: "1", version: "1", date_added: "now"}]}, "timestamp",
           quote(do: Deniro.get_manifest("1"))},
          {[], "versions", quote(do: Deniro.get_object_versions("1", "2"))}
        ] do
      test "#{inspect(body)} is not a valid #{resource}" do
        stub_body(unquote(Macro.escape(body)))
        assert {:error, error} = client() |> unquote(call)
        assert %Error{reason: :invalid_response, cause: {:expected, unquote(resource)}} = error
        assert Exception.message(error) == "the response is not a valid #{unquote(resource)}"
      end
    end

    test "fields of the wrong type" do
      discovery = %{"title" => "T", "default" => "/a/", "api_roots" => ["/a/"]}
      status = "4.3-status" |> example() |> JSON.decode!()
      record = %{"id" => "1", "version" => "1", "date_added" => "2026-01-01T00:00:00Z"}
      api_root = %{"title" => "T", "versions" => ["a"], "max_content_length" => "0"}

      collection = %{
        "id" => "1",
        "title" => "T",
        "can_read" => true,
        "can_write" => true,
        "media_types" => ["a"]
      }

      counts =
        for name <- ~w(total_count success_count failure_count pending_count),
            value <- [-1, 1.5, "1"],
            do: {name, value}

      for {valid, wrong, wrap, call} <- [
            {discovery,
             [{"api_roots", "/a/"}, {"api_roots", [1]}, {"default", 1}] ++
               [{"default", ["/a/"]}, {"title", 5}], & &1, &Deniro.discover/1},
            {api_root, [{"versions", "x"}, {"versions", [1]}], & &1, &Deniro.get_api_root/1},
            {%{"versions" => ["1"]}, [{"versions", "1"}, {"versions", [1]}], & &1,
             &Deniro.get_object_versions(&1, "c", "o")},
            {status, [{"id", 1}, {"status", 1} | counts], & &1, &Deniro.get_status(&1, "1")},
            {collection,
             [{"id", 1}, {"title", %{}}, {"media_types", "a"}, {"media_types", [nil]}], & &1,
             &Deniro.get_collection(&1, "1")},
            {record, [{"id", 1}, {"version", 1}, {"media_type", 3}], &%{objects: [&1]},
             &Deniro.get_manifest(&1, "1")}
          ],
          {name, value} <- wrong do
        stub_body(wrap.(valid))
        assert {:ok, _} = call.(client())

        stub_body(wrap.(Map.put(valid, name, value)))
        assert {:error, %Error{reason: :invalid_response}} = call.(client())
      end
    end

    test "pages whose more or next has the wrong type" do
      calls = [
        &Deniro.get_objects(&1, "1"),
        &Deniro.get_manifest(&1, "1"),
        &Deniro.get_object_versions(&1, "1", "2")
      ]

      for {body, calls} <- [
            {%{more: "true"}, calls},
            {%{more: true, next: %{}}, Enum.take(calls, 2)},
            {%{more: false, next: 5}, Enum.take(calls, 2)}
          ],
          call <- calls do
        stub_body(body)
        assert {:error, %Error{cause: {:expected, "page"}}} = call.(client())
      end
    end

    test "a required property that is null is missing" do
      status = "4.3-status" |> example() |> JSON.decode!()
      collection = %{"id" => "1", "title" => "T", "can_read" => true, "can_write" => true}
      api_root = %{"title" => "T", "versions" => [], "max_content_length" => 1}
      record = %{"id" => "1", "version" => "1", "date_added" => "2026-01-01T00:00:00Z"}
      counts = ~w(total_count success_count failure_count pending_count)

      for {valid, required, wrap, call} <- [
            {%{"title" => "T"}, ~w(title), & &1, &Deniro.discover/1},
            {api_root, Map.keys(api_root), & &1, &Deniro.get_api_root/1},
            {collection, Map.keys(collection), & &1, &Deniro.get_collection(&1, "1")},
            {record, Map.keys(record), &%{objects: [&1]}, &Deniro.get_manifest(&1, "1")},
            {status, ~w(id status) ++ counts, & &1, &Deniro.get_status(&1, "1")},
            {%{"id" => "1", "version" => "1"}, ~w(id version), &Map.put(status, "failures", [&1]),
             &Deniro.get_status(&1, "1")}
          ],
          name <- required do
        stub_body(wrap.(valid))
        assert {:ok, _} = call.(client())

        stub_body(wrap.(%{valid | name => nil}))
        assert {:error, %Error{reason: :invalid_response}} = call.(client())
      end
    end

    test "status details" do
      body = "4.3-status" |> example() |> JSON.decode!() |> Map.put("failures", [%{}])
      stub_body(body)

      assert {:error, %Error{cause: {:expected, "status-details"}}} =
               Deniro.get_status(client(), "1")
    end
  end

  describe "decoder" do
    setup do
      stub_body(%{objects: [%{type: "malware", id: "a"}, %{type: "indicator", id: "b"}, "junk"]})
    end

    test "objects are untouched without one, except what is not an object" do
      assert {:ok, %Envelope{objects: objects, errors: errors}} =
               Deniro.get_objects(client(), "c")

      assert objects == [
               %{"type" => "malware", "id" => "a"},
               %{"type" => "indicator", "id" => "b"}
             ]

      assert errors == [{2, "junk", :not_an_object}]
    end

    test "a module on the client, with an error for each object it rejects" do
      client = client(decoder: UpcaseDecoder)
      assert {:ok, %Envelope{objects: ["B"], errors: errors}} = Deniro.get_objects(client, "c")

      assert errors == [
               {0, %{"type" => "malware", "id" => "a"}, :not_an_indicator},
               {2, "junk", :not_an_object}
             ]

      assert {:ok, %Envelope{objects: ["B"]}} = Deniro.get_object(client, "c", "o")
      assert [%Envelope{objects: ["B"]}] = client |> Deniro.stream_objects("c") |> Enum.to_list()
    end

    test "a function for one call, or nil to turn it off" do
      client = client(decoder: UpcaseDecoder)
      ids = fn object -> {:ok, object["id"]} end

      assert {:ok, %Envelope{objects: ["a", "b"]}} =
               Deniro.get_objects(client, "c", decoder: ids)

      assert {:ok, %Envelope{objects: [%{}, %{}]}} =
               Deniro.get_objects(client, "c", decoder: nil)
    end

    test "one that breaks its contract raises, instead of losing objects" do
      error =
        assert_raise ArgumentError, ~r/has to return {:ok, term}/, fn ->
          Deniro.get_objects(client(), "c", decoder: & &1["type"])
        end

      refute Exception.message(error) =~ "malware"
    end

    test "one that is not a function or a decoder module raises" do
      capture()

      for decoder <- ["x", 1, true, fn -> :ok end, NoSuchModule, String] do
        assert_raise ArgumentError, ~r/:decoder/, fn -> client(decoder: decoder) end

        for get <- [&Deniro.get_objects/3, &Deniro.stream_objects/3] do
          assert_raise ArgumentError, ~r/:decoder/, fn ->
            get.(client(), "c", decoder: decoder)
          end
        end
      end

      refute_received {:request, _conn}
    end

    # Run without stix by the "none" job of CI.
    test "the stix adapter is there only with stix" do
      assert Code.ensure_loaded?(Deniro.Decoder.Stix) == Code.ensure_loaded?(Stix.V21)
    end
  end

  describe "requests" do
    test "every endpoint has its path, ending in a slash (section 3.1)" do
      capture()
      client = client()

      for {call, path} <- [
            {&Deniro.get_api_root/1, "/api1/"},
            {&Deniro.get_status(&1, "s"), "/api1/status/s/"},
            {&Deniro.list_collections/1, "/api1/collections/"},
            {&Deniro.get_collection(&1, "c"), "/api1/collections/c/"},
            {&Deniro.get_manifest(&1, "c"), "/api1/collections/c/manifest/"},
            {&Deniro.get_objects(&1, "c"), "/api1/collections/c/objects/"},
            {&Deniro.get_object(&1, "c", "o"), "/api1/collections/c/objects/o/"},
            {&Deniro.get_object_versions(&1, "c", "o"), "/api1/collections/c/objects/o/versions/"}
          ] do
        call.(client)
        assert_received {:request, conn}
        assert {conn.method, conn.request_path, conn.query_string} == {"GET", path, ""}
        assert Plug.Conn.get_req_header(conn, "accept") == ["application/taxii+json;version=2.1"]
        assert ["deniro/" <> _] = Plug.Conn.get_req_header(conn, "user-agent")
      end
    end

    test "identifiers are escaped" do
      capture()
      Deniro.get_collection(client(), "a/../b?c")
      assert_received {:request, %{request_path: "/api1/collections/a%2F..%2Fb%3Fc/"}}
    end

    test "identifiers that would change the path raise" do
      capture()

      for id <- ["", ".", ".."] do
        assert_raise ArgumentError, ~r/identifier/, fn -> Deniro.get_collection(client(), id) end
        assert_raise ArgumentError, fn -> Deniro.get_object(client(), "c", id) end
      end

      refute_received {:request, _conn}
    end

    test "identifiers that are not strings raise" do
      for id <- [nil, 1, :a, ~c"c"] do
        assert_raise ArgumentError, ~r/identifier/, fn -> Deniro.get_collection(client(), id) end
        assert_raise ArgumentError, ~r/identifier/, fn -> Deniro.get_object(client(), "c", id) end
        assert_raise ArgumentError, ~r/identifier/, fn -> Deniro.get_status(client(), id) end
      end
    end

    test "the API root needs a host if it is a full URL" do
      client = %{client() | api_root: "https:///api1/"}
      assert_raise ArgumentError, ~r/host/, fn -> Deniro.list_collections(client) end
    end

    test "the API root can be relative or a full URL, with or without a final slash" do
      capture()

      for {api_root, host} <- [
            {"/api/v21", "example.com"},
            {"/api/v21/", "example.com"},
            {"https://example.com:443/api/v21", "example.com"},
            {"https://EXAMPLE.com/api/v21", "EXAMPLE.com"},
            {"//example.com/api/v21", "example.com"}
          ] do
        Deniro.list_collections(client(api_root: api_root))
        assert_received {:request, %{host: ^host, request_path: "/api/v21/collections/"}}
      end
    end

    test "credentials are not sent to another scheme, host or port" do
      capture()

      for api_root <- [
            "https://evil.example.net/api1/",
            "//evil.example.net/api1/",
            "https://example.com:8443/api1/",
            "https://example.com.evil.net/api1/",
            "http://localhost/api1/"
          ] do
        client = client(auth: {:bearer, "s3cr3t"})

        for use_root <- [
              &Deniro.Client.put_api_root(&1, api_root),
              &Deniro.list_collections(%{&1 | api_root: api_root})
            ] do
          assert_raise ArgumentError, ~r/on another host/, fn -> use_root.(client) end
        end
      end

      refute_received {:request, _conn}
    end

    test "the scheme counts even if the host and port are the same" do
      client = client(url: "https://localhost:8443")

      assert_raise ArgumentError, ~r/on another host/, fn ->
        Deniro.Client.put_api_root(client, "http://localhost:8443/api1/")
      end
    end

    test "put_api_root/2 and new/1 make the same checks as a request" do
      for {api_root, message} <- [
            {"http://example.com/api1/", ~r/needs HTTPS/},
            {"https://user:s3cr3t@example.com/", ~r/cannot have credentials/},
            {"https:///api1/", ~r/host/},
            {"//evil.example.net/api1/", ~r/on another host/},
            {1, ~r/expected :api_root to be a string/}
          ],
          use_root <- [&Deniro.Client.put_api_root(client(), &1), &client(api_root: &1)] do
        error = assert_raise ArgumentError, message, fn -> use_root.(api_root) end
        refute Exception.message(error) =~ "s3cr3t"
      end

      assert_raise ArgumentError, "expected :api_root to be a string", fn ->
        Deniro.Client.put_api_root(client(), nil)
      end

      capture()
      client(api_root: nil) |> Deniro.Client.put_api_root("/api2") |> Deniro.list_collections()
      assert_received {:request, %{request_path: "/api2/collections/"}}
    end

    test "discovery is at the URL itself if it ends in /taxii2" do
      test = self()

      stub(fn conn ->
        send(test, {:request, conn.request_path})
        respond(conn, 200, %{title: "T", api_roots: ["/api/services/taxii/v2/taxii/api1/"]})
      end)

      for {url, path} <- [
            {"/api/services/taxii/v2/taxii/taxii2", "/api/services/taxii/v2/taxii/taxii2"},
            {"/prefix/taxii2/", "/prefix/taxii2/"},
            {"/taxii2/", "/taxii2/"},
            {"/taxii2", "/taxii2/"},
            {"", "/taxii2/"},
            {"/prefix", "/taxii2/"},
            {"/nottaxii2", "/taxii2/"}
          ] do
        client = client(url: "https://example.com" <> url)
        assert {:ok, discovery} = Deniro.discover(client)
        assert_received {:request, ^path}

        client |> Deniro.Client.put_api_root(hd(discovery.api_roots)) |> Deniro.list_collections()
        assert_received {:request, "/api/services/taxii/v2/taxii/api1/collections/"}
      end
    end

    test "an API root is needed" do
      assert_raise ArgumentError, ~r/no :api_root/, fn ->
        Deniro.list_collections(client(api_root: nil))
      end
    end

    test "discovery checks the URL, which a struct update can change" do
      capture()

      for {url, message} <- [
            {"http://evil.example.net", ~r/needs HTTPS/},
            {"https://user:s3cr3t@example.com", ~r/cannot have credentials/}
          ] do
        client = %{client(auth: {:bearer, "s3cr3t"}) | url: url}
        error = assert_raise ArgumentError, message, fn -> Deniro.discover(client) end
        refute Exception.message(error) =~ "s3cr3t"
      end

      refute_received {:request, _conn}
    end

    test "the API root cannot be plain HTTP" do
      capture()
      client = %{client(auth: {:bearer, "s3cr3t"}) | api_root: "http://example.com/api1/"}
      assert_raise ArgumentError, ~r/needs HTTPS/, fn -> Deniro.list_collections(client) end
      refute_received {:request, _conn}
    end

    test "the API root cannot have credentials, as the URL cannot" do
      capture()
      client = %{client() | api_root: "https://user:s3cr3t@example.com/api1/"}
      error = assert_raise ArgumentError, fn -> Deniro.list_collections(client) end
      refute Exception.message(error) =~ "s3cr3t"
      refute_received {:request, _conn}
    end

    test "filters become query parameters (section 3.4)" do
      capture()

      options = [
        added_after: DateTime.new!(~D[2026-01-02], ~T[03:04:05]),
        limit: 10,
        next: "abc",
        match: [
          id: "indicator--1",
          type: ["indicator", "malware"],
          version: [:first, ~U[2018-03-02 01:01:01Z], "2018-03-02T01:01:01.123Z", :last],
          spec_version: ["2.0", "2.1"]
        ]
      ]

      for get <- [&Deniro.get_objects/3, &Deniro.get_manifest/3] do
        get.(client(), "c", options)
        assert_received {:request, conn}

        assert query(conn) == %{
                 "added_after" => "2026-01-02T03:04:05.000000Z",
                 "limit" => "10",
                 "next" => "abc",
                 "match[id]" => "indicator--1",
                 "match[type]" => "indicator,malware",
                 "match[version]" =>
                   "first,2018-03-02T01:01:01.000Z,2018-03-02T01:01:01.123Z,last",
                 "match[spec_version]" => "2.0,2.1"
               }
      end
    end

    test "filters of one object and its versions" do
      capture()
      Deniro.get_object(client(), "c", "o", match: [version: :all, spec_version: "2.1"])
      assert_received {:request, conn}
      assert query(conn) == %{"match[version]" => "all", "match[spec_version]" => "2.1"}

      Deniro.get_object_versions(client(), "c", "o", limit: 1, match: [spec_version: "2.1"])
      assert_received {:request, conn}
      assert query(conn) == %{"limit" => "1", "match[spec_version]" => "2.1"}
    end

    test "added_after can be a string, in any time zone, and nil filters are left out" do
      capture()

      Deniro.get_objects(client(), "c",
        added_after: "2026-01-02T03:04:05.5+02:00",
        limit: nil,
        match: [type: nil]
      )

      assert_received {:request, conn}
      assert query(conn) == %{"added_after" => "2026-01-02T01:04:05.500000Z"}
    end

    test "added_after takes every form of an RFC 3339 date-time" do
      capture()

      for {string, sent} <- [
            {"2026-01-01t00:00:00z", "2026-01-01T00:00:00.000000Z"},
            {"2026-01-01T00:00:00-00:00", "2026-01-01T00:00:00.000000Z"},
            {"2026-01-01T00:00:00.123456999999-05:30", "2026-01-01T05:30:00.123456Z"},
            {"0000-01-01T00:00:00Z", "0000-01-01T00:00:00.000000Z"},
            {"9999-12-31T23:59:59Z", "9999-12-31T23:59:59.000000Z"}
          ] do
        Deniro.get_objects(client(), "c", added_after: string)
        assert_received {:request, conn}
        assert query(conn) == %{"added_after" => sent}
      end
    end

    test "added_after that is not an RFC 3339 date-time, or not one in UTC, raises" do
      capture()

      for value <- [
            "2026-01-01T00:00:00+00",
            "2026-01-01T00:00:00+0000",
            "2026-01-01 00:00:00Z",
            "-2026-01-01T00:00:00Z",
            "+2026-01-01T00:00:00Z",
            "2026-01-01T00:00:00,5Z",
            "2026-01-01T00:00:00.Z",
            "2026-01-01T00:00:00Z\n",
            "0000-01-01T00:00:00+01:00",
            "9999-12-31T23:59:59-01:00",
            ~U[-2026-01-01 00:00:00Z],
            DateTime.add(~U[9999-12-31 23:59:59Z], 1, :second)
          ] do
        assert_raise ArgumentError, ~r/:added_after/, fn ->
          Deniro.get_objects(client(), "c", added_after: value)
        end
      end

      refute_received {:request, _conn}
    end

    test "options that are not valid raise" do
      for options <- [
            [added_after: "yesterday"],
            [added_after: 1],
            [limit: 0],
            [limit: "10"],
            [foo: 1],
            [match: [name: "x"]],
            [match: %{type: "indicator"}],
            [match: "indicator"],
            [match: [version: :newest]],
            [match: [version: [:last, nil]]]
          ] do
        assert_raise ArgumentError, fn -> Deniro.get_objects(client(), "c", options) end
      end

      assert_raise ArgumentError, fn ->
        Deniro.get_object(client(), "c", "o", match: [type: "indicator"])
      end

      assert_raise ArgumentError, fn ->
        Deniro.get_object_versions(client(), "c", "o", match: [version: :all])
      end
    end
  end
end
