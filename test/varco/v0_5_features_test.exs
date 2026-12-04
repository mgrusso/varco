defmodule Varco.V05FeaturesTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  alias Varco.Routing.Table
  alias Varco.Proxy.Handler
  alias Varco.API.Router

  defmodule MockBackend do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts) do
      case conn.request_path do
        "/auth-ok" ->
          conn
          |> put_resp_header("x-auth-user", "marco")
          |> send_resp(200, "ok")

        "/auth-deny" ->
          conn
          |> put_resp_header("location", "https://auth.marus.dev/login")
          |> send_resp(302, "redirect")

        "/protected" ->
          user = List.first(get_req_header(conn, "x-auth-user")) || "none"
          send_resp(conn, 200, "hello #{user}")

        "/compressible" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, String.duplicate(~s({"ok":true}), 50))

        _ ->
          send_resp(conn, 200, "ok")
      end
    end
  end

  setup_all do
    {:ok, pid} = Bandit.start_link(plug: MockBackend, port: 0)
    listener = ThousandIsland.Server.listener_pid(pid)
    {_, port} = ThousandIsland.Listener.listener_info(listener)
    %{upstream_url: "http://127.0.0.1:#{port}"}
  end

  setup do
    Table.clear_routes()
    :ok
  end

  test "enforces max_body_size with 413 Payload Too Large", %{upstream_url: upstream_url} do
    {:ok, _} =
      Table.add_route(%{
        id: "body-limit-route",
        host: "limit.local",
        path: "/",
        upstreams: [upstream_url],
        tls: false,
        max_body_size: "10"
      })

    conn =
      Plug.Test.conn(:post, "/", "0123456789abcdef")
      |> Map.put(:host, "limit.local")
      |> put_req_header("content-length", "16")
      |> Handler.call([])

    assert conn.status == 413
  end

  test "applies security headers when enabled", %{upstream_url: upstream_url} do
    {:ok, _} =
      Table.add_route(%{
        id: "sec-route",
        host: "sec.local",
        path: "/",
        upstreams: [upstream_url],
        security_headers: true
      })

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:host, "sec.local")
      |> Map.put(:scheme, :https)
      |> Handler.call([])

    assert conn.status == 200
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(conn, "strict-transport-security") == [
             "max-age=31536000; includeSubDomains"
           ]
  end

  test "enforces per-route rate_limit with 429 Too Many Requests", %{upstream_url: upstream_url} do
    {:ok, _} =
      Table.add_route(%{
        id: "rl-route",
        host: "rl.local",
        path: "/",
        upstreams: [upstream_url],
        tls: false,
        rate_limit: "2/10s"
      })

    for _ <- 1..2 do
      conn = Plug.Test.conn(:get, "/") |> Map.put(:host, "rl.local") |> Handler.call([])
      assert conn.status == 200
    end

    conn3 = Plug.Test.conn(:get, "/") |> Map.put(:host, "rl.local") |> Handler.call([])
    assert conn3.status == 429
    assert get_resp_header(conn3, "retry-after") != []
  end

  test "retries next healthy upstream when first upstream refuses connection", %{
    upstream_url: upstream_url
  } do
    {:ok, _} =
      Table.add_route(%{
        id: "retry-route",
        host: "retry.local",
        path: "/",
        upstreams: ["http://127.0.0.1:1", upstream_url],
        tls: false,
        load_balancer: :round_robin
      })

    conn = Plug.Test.conn(:get, "/") |> Map.put(:host, "retry.local") |> Handler.call([])
    assert conn.status == 200
    assert conn.resp_body == "ok"
  end

  test "compresses response with gzip when enabled and accepted", %{upstream_url: upstream_url} do
    {:ok, _} =
      Table.add_route(%{
        id: "gzip-route",
        host: "gzip.local",
        path: "/compressible",
        upstreams: [upstream_url],
        tls: false,
        compress: true
      })

    conn =
      Plug.Test.conn(:get, "/compressible")
      |> Map.put(:host, "gzip.local")
      |> put_req_header("accept-encoding", "gzip, deflate")
      |> Handler.call([])

    assert conn.status == 200
    assert get_resp_header(conn, "content-encoding") == ["gzip"]
    assert :zlib.gunzip(conn.resp_body) == String.duplicate(~s({"ok":true}), 50)
  end

  test "ForwardAuth allows and forwards auth headers or denies on non-2xx", %{
    upstream_url: upstream_url
  } do
    {:ok, _} =
      Table.add_route(%{
        id: "auth-allow-route",
        host: "allow.local",
        path: "/protected",
        upstreams: [upstream_url],
        tls: false,
        auth_url: upstream_url <> "/auth-ok",
        auth_response_headers: ["x-auth-user"]
      })

    conn_ok =
      Plug.Test.conn(:get, "/protected")
      |> Map.put(:host, "allow.local")
      |> Handler.call([])

    assert conn_ok.status == 200
    assert conn_ok.resp_body == "hello marco"

    {:ok, _} =
      Table.add_route(%{
        id: "auth-deny-route",
        host: "deny.local",
        path: "/protected",
        upstreams: [upstream_url],
        tls: false,
        auth_url: upstream_url <> "/auth-deny"
      })

    conn_deny =
      Plug.Test.conn(:get, "/protected")
      |> Map.put(:host, "deny.local")
      |> Handler.call([])

    assert conn_deny.status == 302
    assert get_resp_header(conn_deny, "location") == ["https://auth.marus.dev/login"]
  end

  test "Prometheus /metrics includes HTTP request counters after proxying", %{
    upstream_url: upstream_url
  } do
    {:ok, _} =
      Table.add_route(%{
        id: "metrics-test-route",
        host: "metrics.local",
        path: "/",
        upstreams: [upstream_url],
        tls: false
      })

    _ = Plug.Test.conn(:get, "/") |> Map.put(:host, "metrics.local") |> Handler.call([])

    conn = Plug.Test.conn(:get, "/metrics") |> Router.call([])
    assert conn.status == 200

    assert conn.resp_body =~
             ~s(varco_http_requests_total{route="metrics-test-route",status="200"})

    assert conn.resp_body =~ ~s(varco_http_request_duration_ms_count{route="metrics-test-route"})
  end
end
