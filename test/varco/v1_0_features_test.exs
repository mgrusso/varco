defmodule Varco.V10FeaturesTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  alias Varco.Routing.{Route, Table, LoadBalancer, HealthChecker}
  alias Varco.Proxy.{Handler, TrustedProxies}
  alias Varco.Discovery.Kubernetes
  alias Varco.API.Router
  alias Varco.Shutdown

  defmodule MockUpstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts) do
      case conn.request_path do
        "/echo-headers" ->
          xff = List.first(get_req_header(conn, "x-forwarded-for")) || ""
          fwd = List.first(get_req_header(conn, "forwarded")) || ""

          conn
          |> put_resp_header("x-seen-xff", xff)
          |> put_resp_header("x-seen-fwd", fwd)
          |> send_resp(200, "ok")

        "/upload" ->
          {:ok, body, conn} = read_body(conn)
          send_resp(conn, 200, "size:#{byte_size(body)}")

        _ ->
          send_resp(conn, 200, "ok")
      end
    end
  end

  setup_all do
    {:ok, pid} = Bandit.start_link(plug: MockUpstream, port: 0)
    listener = ThousandIsland.Server.listener_pid(pid)
    {_, port} = ThousandIsland.Listener.listener_info(listener)
    %{upstream_url: "http://127.0.0.1:#{port}"}
  end

  setup do
    Table.clear_routes()
    Shutdown.reset()
    System.delete_env("VARCO_TRUSTED_PROXIES")
    on_exit(fn -> System.delete_env("VARCO_TRUSTED_PROXIES") end)
    :ok
  end

  test "TrustedProxies matches IPv4/IPv6 CIDRs and strips untrusted forwarded headers", %{
    upstream_url: upstream_url
  } do
    assert TrustedProxies.trusted?({10, 42, 0, 5}, ["10.0.0.0/8"])
    refute TrustedProxies.trusted?({203, 0, 113, 9}, ["10.0.0.0/8"])

    System.put_env("VARCO_TRUSTED_PROXIES", "10.0.0.0/8")

    {:ok, _} =
      Table.add_route(%{
        id: "tp-route",
        host: "tp.local",
        path: "/",
        upstreams: [upstream_url],
        tls: false
      })

    conn =
      Plug.Test.conn(:get, "/echo-headers")
      |> Map.put(:host, "tp.local")
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> put_req_header("x-forwarded-for", "1.2.3.4")
      |> Handler.call([])

    assert conn.status == 200
    assert get_resp_header(conn, "x-seen-xff") == ["203.0.113.9"]

    assert List.first(get_resp_header(conn, "x-seen-fwd")) =~
             ~s(for=203.0.113.9;proto=http;host="tp.local")
  end

  test "HealthChecker passive circuit breaker marks upstream unhealthy after threshold" do
    u = "http://127.0.0.1:59999"
    HealthChecker.set_health(u, :healthy)
    assert HealthChecker.healthy?(u)

    HealthChecker.record_failure(u, :timeout, 3)
    HealthChecker.record_failure(u, :timeout, 3)
    assert HealthChecker.healthy?(u)

    HealthChecker.record_failure(u, :timeout, 3)
    refute HealthChecker.healthy?(u)

    HealthChecker.set_health(u, :healthy)
    assert HealthChecker.healthy?(u)
  end

  test "Shutdown draining turns /api/v1/ping to 503" do
    conn_ok = Plug.Test.conn(:get, "/api/v1/ping") |> Router.call([])
    assert conn_ok.status == 200

    Shutdown.start_draining()
    conn_draining = Plug.Test.conn(:get, "/api/v1/ping") |> Router.call([])
    assert conn_draining.status == 503
  end

  test "LoadBalancer respects upstream_weights" do
    {:ok, route} =
      Route.new(%{
        id: "weighted-route",
        host: "w.local",
        upstreams: ["http://127.0.0.1:4001", "http://127.0.0.1:4002"],
        upstream_weights: %{"http://127.0.0.1:4001" => 9, "http://127.0.0.1:4002" => 1}
      })

    picks =
      for _ <- 1..10 do
        {:ok, u} = LoadBalancer.select_upstream(route)
        u
      end

    assert Enum.count(picks, &(&1 == "http://127.0.0.1:4001")) == 9
    assert Enum.count(picks, &(&1 == "http://127.0.0.1:4002")) == 1
  end

  test "Kubernetes Gateway API HTTPRoute translates hostnames, matches, weights, and filters" do
    hr = %{
      "metadata" => %{"name" => "web-gw-route", "namespace" => "apps"},
      "spec" => %{
        "hostnames" => ["gw.marus.dev"],
        "rules" => [
          %{
            "matches" => [%{"path" => %{"type" => "PathPrefix", "value" => "/v2"}}],
            "filters" => [
              %{
                "type" => "ResponseHeaderModifier",
                "responseHeaderModifier" => %{"add" => [%{"name" => "x-gw", "value" => "1"}]}
              }
            ],
            "backendRefs" => [
              %{"name" => "svc-a", "port" => 8080, "weight" => 80},
              %{"name" => "svc-b", "port" => 8080, "weight" => 20}
            ]
          }
        ]
      }
    }

    {:ok, [route]} = Kubernetes.http_route_to_routes(hr)
    assert route.hosts == ["gw.marus.dev"]
    assert route.path == "/v2"
    assert route.path_type == :prefix
    assert length(route.upstreams) == 2
    assert route.upstream_weights["http://svc-a.apps.svc.cluster.local:8080"] == 80
    assert route.response_headers == [{"x-gw", "1"}]
  end

  test "OpenAPI endpoint returns valid spec" do
    conn = Plug.Test.conn(:get, "/api/v1/openapi.json") |> Router.call([])
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["openapi"] == "3.0.3"
    assert Map.has_key?(body["paths"], "/api/v1/routes")
  end

  test "streams request body to single upstream without buffering failure", %{
    upstream_url: upstream_url
  } do
    {:ok, _} =
      Table.add_route(%{
        id: "stream-req-route",
        host: "stream.local",
        path: "/upload",
        upstreams: [upstream_url],
        tls: false
      })

    payload = String.duplicate("Z", 128_000)

    conn =
      Plug.Test.conn(:post, "/upload", payload)
      |> Map.put(:host, "stream.local")
      |> Handler.call([])

    assert conn.status == 200
    assert conn.resp_body == "size:128000"
  end
end
