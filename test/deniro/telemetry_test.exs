defmodule Deniro.TelemetryTest do
  use ExUnit.Case, async: true

  alias Deniro.Server

  # Handlers run in the process that makes the request, so others do not interfere.
  def handle([:deniro, :request, event], measurements, metadata, test) do
    if self() == test, do: send(test, {event, measurements, metadata})
  end

  setup context do
    events = for event <- [:start, :stop, :exception], do: [:deniro, :request, event]
    :ok = :telemetry.attach_many(context.test, events, &__MODULE__.handle/4, self())
    on_exit(fn -> :telemetry.detach(context.test) end)
  end

  defp client(options \\ []), do: Server.client([auth: {:bearer, "s3cr3t"}] ++ options)

  test "reports the path, status and duration of requests, and no secrets" do
    Req.Test.stub(Server, &Server.respond(&1, 404, "{}"))
    Deniro.get_objects(client(), "c", next: "s3cr3t")

    path = "/api1/collections/c/objects/"
    assert_received {:start, _, %{path: ^path} = start}
    assert_received {:stop, %{duration: duration}, %{path: ^path, status: 404} = stop}
    assert is_integer(duration)
    assert {start.host, stop.host} == {"example.com", "example.com"}
    refute inspect({start, stop}) =~ "s3cr3t"
  end

  test "reports the method" do
    Req.Test.stub(Server, &Server.respond(&1, 404, "{}"))
    Deniro.get_objects(client(), "c")
    Deniro.add_objects(client(), "c", [%{}], max_content_length: 100)
    Deniro.delete_object(client(), "c", "o")

    for method <- [:get, :post, :delete] do
      assert_received {:start, _, %{method: ^method}}
      assert_received {:stop, _, %{method: ^method, status: 404}}
    end
  end

  test "has no status without a response" do
    Req.Test.stub(Server, &Req.Test.transport_error(&1, :nxdomain))
    Deniro.discover(client())
    assert_received {:stop, _, %{path: "/taxii2/", status: nil}}
  end

  test "reports exceptions" do
    broken = &Req.Request.append_request_steps(&1, broken: fn _request -> raise "broken" end)

    assert_raise RuntimeError, fn ->
      Deniro.discover(client(req_options: [plugins: [broken]]))
    end

    assert_received {:exception, %{duration: _}, %{path: "/taxii2/", kind: :error} = metadata}
    assert metadata.host == "example.com"
    refute inspect(metadata) =~ "s3cr3t"
  end
end
