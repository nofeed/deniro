defmodule Deniro.Server do
  @moduledoc "Canned TAXII responses, for `Req.Test` stubs."

  import Plug.Conn

  alias Deniro.Client

  @taxii "application/taxii+json;version=2.1"
  @collection "/api1/collections/91a7b528-80eb-42ed-a74d-c6fbd5a26116/"
  @indicator @collection <> "objects/indicator--252c7c11-daf2-42bd-843b-be65edca9f61/"

  @examples %{
    "/taxii2/" => "4.1-discovery",
    "/api1/" => "4.2-api-root",
    "/api1/status/2d086da7-4bdc-4f91-900e-d77486753710/" => "4.3-status",
    "/api1/collections/" => "5.1-collections",
    "/api2/collections/" => "5.1-collections",
    @collection => "5.2-collection",
    (@collection <> "manifest/") => "5.3-manifest",
    (@collection <> "objects/") => "3.7-envelope",
    "/api2/collections/91a7b528-80eb-42ed-a74d-c6fbd5a26116/objects/" => "3.7-envelope",
    @indicator => "3.7-envelope",
    (@indicator <> "versions/") => "5.8-versions"
  }

  @doc "Answers with the examples of the specification."
  def examples(conn), do: respond(conn, 200, example(Map.fetch!(@examples, conn.request_path)))

  def example(name), do: File.read!("test/fixtures/taxii-2.1/#{name}.json")

  @doc "Sends a body, encoding it unless it is text already."
  def respond(conn, status, body, headers \\ []) do
    body = if is_binary(body), do: body, else: JSON.encode!(body)

    [{"content-type", @taxii} | headers]
    |> Enum.reduce(conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)
    |> send_resp(status, body)
  end

  @doc """
  Listens on a free port, and sends `response` to the first request, in a linked process.
  Each part of a list is sent `delay` milliseconds after the one before.

  `Req.Test` has no connection, so this is for what happens on one. The client may close
  it without a request.
  """
  def listen(response, delay \\ 0) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)

    spawn_link(fn ->
      {:ok, connection} = :gen_tcp.accept(socket)

      with {:ok, _request} <- :gen_tcp.recv(connection, 0),
           :ok <- send_parts(connection, List.wrap(response), delay),
           do: :gen_tcp.recv(connection, 0)
    end)

    "http://127.0.0.1:#{port}"
  end

  defp send_parts(connection, parts, delay) do
    Enum.reduce_while(parts, :ok, fn part, :ok ->
      Process.sleep(delay)
      result = :gen_tcp.send(connection, part)
      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  @doc "The query parameters of a request."
  def query(conn), do: URI.decode_query(conn.query_string)

  @doc "A client of the stub of the current test."
  def client(options \\ []) do
    {req_options, options} = Keyword.pop(options, :req_options, [])

    [
      url: "https://example.com",
      api_root: "/api1/",
      req_options: [plug: {Req.Test, __MODULE__}, retry_log_level: false] ++ req_options
    ]
    |> Keyword.merge(options)
    |> Client.new()
  end
end
