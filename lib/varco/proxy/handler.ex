defmodule Varco.Proxy.Handler do
  @moduledoc """
  Core reverse proxy request handler and streaming pipeline.

  Implements `Plug` to bridge client requests and backend upstreams with
  sub-millisecond routing, zero-buffering response streaming, and automatic HTTPS redirection.
  """

  @behaviour Plug
  import Plug.Conn
  require Logger

  alias Varco.Routing.{Table, LoadBalancer, HealthChecker}
  alias Varco.Proxy.{RateLimiter, TrustedProxies}
  alias Varco.TLS.ACME

  @hop_by_hop_headers [
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade"
  ]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{request_path: "/.well-known/acme-challenge/" <> token} = conn, _opts) do
    case ACME.get_challenge_response(token) do
      {:ok, key_auth} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, key_auth)
        |> halt()

      :error ->
        route_request(conn)
    end
  end

  def call(%Plug.Conn{request_path: "/__varco/ping"} = conn, _opts) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, "pong")
    |> halt()
  end

  def call(conn, _opts) do
    route_request(conn)
  end

  defp route_request(conn) do
    start_time = System.monotonic_time()

    # Extract Host and Path
    host = get_request_host(conn)
    path = conn.request_path

    case Table.match_request(host, path) do
      nil ->
        emit_telemetry(start_time, conn, 404, nil, nil)
        render_not_found(conn, host, path)

      route ->
        # Check automatic HTTPS redirect
        if should_redirect_to_https?(conn, route) do
          redirect_to_https(conn, host)
        else
          case RateLimiter.check(route.id, client_ip(conn), route.rate_limit) do
            :ok ->
              case verify_forward_auth(conn, route) do
                {:ok, conn} ->
                  if websocket_upgrade?(conn) do
                    proxy_websocket(conn, route, start_time)
                  else
                    proxy_request(conn, route, start_time)
                  end

                {:deny, resp_conn, status} ->
                  emit_telemetry(start_time, resp_conn, status, route.id, nil)
                  halt(resp_conn)
              end

            {:error, :rate_limited, retry_after} ->
              emit_telemetry(start_time, conn, 429, route.id, nil)

              conn
              |> put_resp_header("retry-after", to_string(retry_after))
              |> put_resp_content_type("text/plain")
              |> send_resp(429, "Too Many Requests")
              |> halt()
          end
        end
    end
  end

  # Proxy Pipeline

  defp proxy_request(conn, route, start_time) do
    case LoadBalancer.select_upstream(route) do
      {:ok, first_upstream} ->
        timeout = route.timeout || 300_000
        max_body_size = route.max_body_size || 104_857_600

        case check_content_length(conn, max_body_size) do
          :payload_too_large ->
            emit_telemetry(start_time, conn, 413, route.id, first_upstream, 0)

            conn
            |> put_resp_content_type("text/plain")
            |> send_resp(413, "Payload Too Large")
            |> halt()

          :ok ->
            if should_stream_request_body?(conn, route) do
              stream = build_request_body_stream(conn, timeout, max_body_size)

              forward_to_upstream(
                conn,
                route,
                first_upstream,
                {:stream, stream},
                timeout,
                start_time
              )
            else
              case read_client_body(conn, timeout, max_body_size) do
                {:error, :payload_too_large, err_conn} ->
                  emit_telemetry(start_time, err_conn, 413, route.id, first_upstream, 0)

                  err_conn
                  |> put_resp_content_type("text/plain")
                  |> send_resp(413, "Payload Too Large")
                  |> halt()

                {:ok, body, conn} ->
                  remaining = Enum.reject(route.upstreams, &(&1 == first_upstream))

                  attempt_upstreams(
                    conn,
                    route,
                    [first_upstream | remaining],
                    body,
                    timeout,
                    start_time
                  )
              end
            end
        end

      {:error, :no_upstreams} ->
        emit_telemetry(start_time, conn, 502, route.id, nil)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(502, "Bad Gateway: No upstreams available for route #{route.id}")
        |> halt()
    end
  end

  defp attempt_upstreams(conn, route, [upstream | rest], body, timeout, start_time) do
    case forward_to_upstream(conn, route, upstream, body, timeout, start_time) do
      {:retry, reason} when rest != [] ->
        Logger.warning(
          "Upstream #{upstream} failed (#{inspect(reason)}), retrying next upstream..."
        )

        attempt_upstreams(conn, route, rest, body, timeout, start_time)

      {:retry, reason} ->
        Logger.error("Upstream connection error (#{upstream}): #{inspect(reason)}")
        emit_telemetry(start_time, conn, 502, route.id, upstream, 0)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(502, "Bad Gateway: Upstream connection failed")
        |> halt()

      %Plug.Conn{} = completed_conn ->
        completed_conn
    end
  end

  defp proxy_websocket(conn, route, start_time) do
    case LoadBalancer.select_upstream(route) do
      {:ok, upstream} ->
        forward_websocket_to_upstream(conn, route, upstream, start_time)

      {:error, :no_upstreams} ->
        emit_telemetry(start_time, conn, 502, route.id, nil)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(502, "Bad Gateway: No upstreams available for route #{route.id}")
        |> halt()
    end
  end

  defp forward_websocket_to_upstream(conn, route, upstream, start_time) do
    upstream_uri = URI.parse(upstream)

    {conn_scheme, ws_scheme, default_port} =
      case upstream_uri.scheme do
        "https" -> {:https, :wss, 443}
        "wss" -> {:https, :wss, 443}
        _ -> {:http, :ws, 80}
      end

    port = upstream_uri.port || default_port
    host = upstream_uri.host || "127.0.0.1"

    target_path = calculate_target_path(conn.request_path, route)
    base_path = upstream_uri.path || ""

    full_path =
      if base_path in ["", "/"], do: target_path, else: Path.join(base_path, target_path)

    query_str = if conn.query_string != "", do: "?" <> conn.query_string, else: ""
    upstream_path = full_path <> query_str

    headers = prepare_websocket_upstream_headers(conn, route)

    subprotocols =
      case get_req_header(conn, "sec-websocket-protocol") do
        [proto | _] -> String.split(proto, ",") |> Enum.map(&String.trim/1)
        [] -> []
      end

    upgrade_opts = if subprotocols != [], do: [subprotocols: subprotocols], else: []

    connect_opts =
      if conn_scheme == :https do
        if route.upstream_tls_verify do
          [transport_opts: [verify: :verify_peer, cacertfile: CAStore.file_path()]]
        else
          [transport_opts: [verify: :verify_none]]
        end
      else
        []
      end

    timeout = route.timeout || 300_000

    with {:ok, mint_conn} <- Mint.HTTP.connect(conn_scheme, host, port, connect_opts),
         {:ok, mint_conn, ref} <-
           Mint.WebSocket.upgrade(ws_scheme, mint_conn, upstream_path, headers, upgrade_opts) do
      case await_websocket_upgrade(mint_conn, ref, timeout) do
        {:ok, mint_conn, 101, resp_headers} ->
          {:ok, mint_conn, ws} = Mint.WebSocket.new(mint_conn, ref, 101, resp_headers)

          resp_subproto =
            case List.keyfind(resp_headers, "sec-websocket-protocol", 0) do
              {_, val} -> val
              nil -> nil
            end

          conn =
            if resp_subproto do
              put_resp_header(conn, "sec-websocket-protocol", resp_subproto)
            else
              conn
            end

          conn =
            Enum.reduce(route.response_headers, conn, fn {k, v}, c ->
              put_resp_header(c, String.downcase(k), v)
            end)

          emit_telemetry(start_time, conn, 101, route.id, upstream, 0)

          Plug.Conn.upgrade_adapter(
            conn,
            :websocket,
            {Varco.Proxy.WebSocketHandler,
             %{
               conn: mint_conn,
               ref: ref,
               ws: ws,
               route_id: route.id,
               upstream: upstream
             }, []}
          )

        {:ok, mint_conn, status, _resp_headers} ->
          Mint.HTTP.close(mint_conn)
          emit_telemetry(start_time, conn, status, route.id, upstream, 0)

          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(status, "Upstream rejected WebSocket upgrade with status #{status}")
          |> halt()

        {:error, reason} ->
          Mint.HTTP.close(mint_conn)

          Logger.error(
            "Failed to upgrade WebSocket with upstream (#{upstream}): #{inspect(reason)}"
          )

          emit_telemetry(start_time, conn, 502, route.id, upstream, 0)

          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(502, "Bad Gateway: Upstream WebSocket upgrade failed")
          |> halt()
      end
    else
      {:error, reason} ->
        Logger.error("Failed to connect to upstream WebSocket (#{upstream}): #{inspect(reason)}")
        emit_telemetry(start_time, conn, 502, route.id, upstream, 0)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(502, "Bad Gateway: Upstream connection failed")
        |> halt()
    end
  end

  defp await_websocket_upgrade(mint_conn, ref, timeout, acc_status \\ nil, acc_headers \\ []) do
    receive do
      message ->
        case Mint.WebSocket.stream(mint_conn, message) do
          {:ok, mint_conn, entries} ->
            {status, headers} =
              Enum.reduce(entries, {acc_status, acc_headers}, fn
                {:status, ^ref, s}, {_, h} -> {s, h}
                {:headers, ^ref, h}, {s, existing_h} -> {s, existing_h ++ h}
                _other, acc -> acc
              end)

            if status != nil and headers != [] do
              {:ok, mint_conn, status, headers}
            else
              await_websocket_upgrade(mint_conn, ref, timeout, status, headers)
            end

          {:error, _mint_conn, reason, _} ->
            {:error, reason}

          :unknown ->
            await_websocket_upgrade(mint_conn, ref, timeout, acc_status, acc_headers)
        end
    after
      timeout ->
        {:error, :timeout}
    end
  end

  defp forward_to_upstream(conn, route, upstream, body, timeout, start_time) do
    # Prepare target URL and path
    target_path = calculate_target_path(conn.request_path, route)
    query_str = if conn.query_string != "", do: "?" <> conn.query_string, else: ""
    base_upstream = String.trim_trailing(upstream, "/")
    target_url = base_upstream <> target_path <> query_str

    # Prepare Headers
    headers = prepare_upstream_headers(conn, route)

    do_forward_to_upstream(conn, route, upstream, target_url, headers, body, timeout, start_time)
  end

  defp do_forward_to_upstream(
         conn,
         route,
         upstream,
         target_url,
         headers,
         body,
         timeout,
         start_time
       ) do
    case parse_method(conn.method) do
      {:ok, method} ->
        finch_name =
          case {route.upstream_protocol, route.upstream_tls_verify} do
            {:http2, true} -> Varco.FinchH2Verified
            {:http2, false} -> Varco.FinchH2
            {_, true} -> Varco.FinchVerified
            {_, false} -> Varco.Finch
          end

        finch_req = Finch.build(method, target_url, headers, body)
        should_compress = (route.compress || compress_global?()) && accepts_gzip?(conn)

        acc_init = %{
          conn: conn,
          status: nil,
          started: false,
          bytes: 0,
          custom_resp_headers: route.response_headers,
          security_headers: route.security_headers || security_headers_global?(),
          should_compress: should_compress,
          zstream: nil
        }

        result =
          try do
            Finch.stream(
              finch_req,
              finch_name,
              acc_init,
              fn
                {:status, status}, acc ->
                  %{acc | status: status}

                {:headers, upstream_headers}, acc ->
                  cleaned_headers = filter_hop_by_hop(upstream_headers)
                  has_encoding = header_present?(cleaned_headers, "content-encoding")

                  compress_now =
                    acc.should_compress and not has_encoding and acc.status in 200..299

                  cleaned_headers =
                    if compress_now do
                      Enum.reject(cleaned_headers, fn {k, _} ->
                        String.downcase(k) == "content-length"
                      end)
                    else
                      cleaned_headers
                    end

                  c =
                    Enum.reduce(cleaned_headers, acc.conn, fn {k, v}, current_conn ->
                      key = String.downcase(k)

                      if key in [
                           "set-cookie",
                           "www-authenticate",
                           "proxy-authenticate",
                           "link",
                           "warning"
                         ] do
                        prepend_resp_headers(current_conn, [{key, v}])
                      else
                        put_resp_header(current_conn, key, v)
                      end
                    end)

                  {c, zstream} =
                    if compress_now do
                      z = :zlib.open()
                      :ok = :zlib.deflateInit(z, :default, :deflated, 16 + 15, 8, :default)

                      c =
                        c
                        |> put_resp_header("content-encoding", "gzip")
                        |> put_resp_header("vary", "accept-encoding")

                      {c, z}
                    else
                      {c, nil}
                    end

                  c =
                    if acc.security_headers do
                      apply_security_headers(c)
                    else
                      c
                    end

                  c =
                    Enum.reduce(acc.custom_resp_headers, c, fn {k, v}, current_conn ->
                      put_resp_header(current_conn, String.downcase(k), v)
                    end)

                  # Send chunked header to client
                  c = send_chunked(c, acc.status)
                  %{acc | conn: c, started: true, zstream: zstream}

                {:data, chunk}, acc ->
                  payload =
                    case acc.zstream do
                      nil -> chunk
                      z -> IO.iodata_to_binary(:zlib.deflate(z, chunk))
                    end

                  if byte_size(payload) > 0 do
                    case chunk(acc.conn, payload) do
                      {:ok, c} ->
                        %{acc | conn: c, bytes: acc.bytes + byte_size(payload)}

                      {:error, :closed} ->
                        acc
                    end
                  else
                    acc
                  end

                {:trailers, _trailers}, acc ->
                  acc
              end,
              receive_timeout: timeout,
              request_timeout: timeout
            )
          catch
            {:varco_stream_abort, :payload_too_large} ->
              {:error, :payload_too_large}
          end

        case result do
          {:ok, %{conn: completed_conn, status: status, bytes: bytes, zstream: zstream}} ->
            HealthChecker.record_success(upstream)
            {completed_conn, bytes} = finish_gzip_stream(completed_conn, zstream, bytes)
            emit_telemetry(start_time, completed_conn, status, route.id, upstream, bytes)
            halt(completed_conn)

          {:error, :payload_too_large} ->
            emit_telemetry(start_time, conn, 413, route.id, upstream, 0)

            conn
            |> put_resp_content_type("text/plain")
            |> send_resp(413, "Payload Too Large")
            |> halt()

          {:error, reason, %{started: false, zstream: zstream}} ->
            close_gzip_stream(zstream)
            Process.delete(:varco_last_conn)
            HealthChecker.record_failure(upstream, extract_error_reason(reason))

            if retryable_error?(reason) do
              {:retry, reason}
            else
              Logger.error("Upstream connection error (#{upstream}): #{inspect(reason)}")
              emit_telemetry(start_time, conn, 502, route.id, upstream, 0)

              conn
              |> put_resp_content_type("text/plain")
              |> send_resp(502, "Bad Gateway: Upstream connection failed")
              |> halt()
            end

          {:error, reason, %{conn: error_conn, started: true, zstream: zstream}} ->
            close_gzip_stream(zstream)
            Process.delete(:varco_last_conn)
            HealthChecker.record_failure(upstream, extract_error_reason(reason))
            Logger.error("Upstream connection error mid-stream (#{upstream}): #{inspect(reason)}")
            emit_telemetry(start_time, error_conn, 502, route.id, upstream, 0)
            halt(error_conn)

          {:error, reason} ->
            Process.delete(:varco_last_conn)
            HealthChecker.record_failure(upstream, extract_error_reason(reason))

            if retryable_error?(reason) do
              {:retry, reason}
            else
              Logger.error("Upstream connection error (#{upstream}): #{inspect(reason)}")
              emit_telemetry(start_time, conn, 502, route.id, upstream, 0)

              conn
              |> put_resp_content_type("text/plain")
              |> send_resp(502, "Bad Gateway: Upstream connection failed")
              |> halt()
            end
        end

      {:error, :unsupported_method} ->
        emit_telemetry(start_time, conn, 405, route.id, upstream, 0)

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(405, "Method Not Allowed")
        |> halt()
    end
  end

  @supported_methods %{
    "get" => :get,
    "post" => :post,
    "put" => :put,
    "delete" => :delete,
    "patch" => :patch,
    "head" => :head,
    "options" => :options,
    "trace" => :trace,
    "connect" => :connect,
    # WebDAV methods
    "propfind" => "PROPFIND",
    "proppatch" => "PROPPATCH",
    "mkcol" => "MKCOL",
    "copy" => "COPY",
    "move" => "MOVE",
    "lock" => "LOCK",
    "unlock" => "UNLOCK",
    "report" => "REPORT",
    "search" => "SEARCH"
  }

  defp parse_method(method) when is_binary(method) do
    case Map.get(@supported_methods, String.downcase(method)) do
      nil -> {:error, :unsupported_method}
      atom -> {:ok, atom}
    end
  end

  defp parse_method(_), do: {:error, :unsupported_method}

  # Helpers

  defp get_request_host(conn) do
    case get_req_header(conn, "host") do
      [h | _] -> h
      [] -> conn.host
    end
  end

  defp should_redirect_to_https?(conn, route) do
    if route.tls and not String.starts_with?(conn.request_path, "/.well-known/acme-challenge/") do
      case get_req_header(conn, "x-forwarded-proto") do
        [proto | _] ->
          proto
          |> String.split(",")
          |> List.first()
          |> to_string()
          |> String.trim()
          |> String.downcase() != "https" and conn.scheme == :http

        [] ->
          conn.scheme == :http
      end
    else
      false
    end
  end

  defp redirect_to_https(conn, host) do
    clean_host =
      case String.split(host, ":", parts: 2) do
        [h, _port] -> h
        [h] -> h
      end

    query = if conn.query_string != "", do: "?" <> conn.query_string, else: ""
    dest = "https://#{clean_host}#{conn.request_path}#{query}"

    conn
    |> put_resp_header("location", dest)
    |> send_resp(308, "")
    |> halt()
  end

  defp calculate_target_path(path, %{strip_path: true, path: route_path}) do
    sub_path = String.replace_prefix(path, route_path, "")

    if sub_path == "" or not String.starts_with?(sub_path, "/") do
      "/" <> sub_path
    else
      sub_path
    end
  end

  defp calculate_target_path(path, _route), do: path

  defp prepare_upstream_headers(conn, route) do
    conn.req_headers
    |> filter_hop_by_hop()
    |> apply_forwarded_headers(conn, route)
  end

  defp filter_hop_by_hop(headers) do
    Enum.reject(headers, fn {key, _val} ->
      String.downcase(to_string(key)) in @hop_by_hop_headers
    end)
  end

  defp has_request_body?(conn) do
    cond do
      match?({Plug.Adapters.Test.Conn, body} when body not in ["", nil], conn.adapter) ->
        true

      conn.method in ["GET", "HEAD"] and get_req_header(conn, "content-length") in [[], ["0"]] and
          get_req_header(conn, "transfer-encoding") == [] ->
        false

      get_req_header(conn, "content-length") not in [[], ["0"]] ->
        true

      get_req_header(conn, "transfer-encoding") != [] ->
        true

      true ->
        false
    end
  end

  defp read_client_body(conn, timeout, max_size) do
    if has_request_body?(conn) do
      case check_content_length(conn, max_size) do
        :ok ->
          chunk_size = 1024 * 1024

          read_opts =
            case max_size do
              :infinity ->
                [length: 100 * 1024 * 1024, read_length: chunk_size, read_timeout: timeout]

              limit ->
                [length: limit, read_length: chunk_size, read_timeout: timeout]
            end

          case read_body(conn, read_opts) do
            {:ok, body, conn} ->
              if max_size != :infinity and byte_size(body) > max_size do
                {:error, :payload_too_large, conn}
              else
                {:ok, body, conn}
              end

            {:more, chunk, conn} ->
              read_more_client_body(
                conn,
                [chunk],
                byte_size(chunk),
                max_size,
                chunk_size,
                timeout
              )

            {:error, reason} ->
              Logger.warning("Error reading client request body: #{inspect(reason)}")
              {:ok, "", conn}
          end

        :payload_too_large ->
          {:error, :payload_too_large, conn}
      end
    else
      {:ok, nil, conn}
    end
  end

  defp check_content_length(_conn, :infinity), do: :ok

  defp check_content_length(conn, max_size) do
    case get_req_header(conn, "content-length") do
      [val | _] ->
        case Integer.parse(val) do
          {len, ""} when len > max_size -> :payload_too_large
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  defp read_more_client_body(conn, _acc, total, max_size, _chunk_size, _timeout)
       when max_size != :infinity and total > max_size do
    {:error, :payload_too_large, conn}
  end

  defp read_more_client_body(conn, acc, total, max_size, chunk_size, timeout) do
    read_opts =
      case max_size do
        :infinity -> [length: 100 * 1024 * 1024, read_length: chunk_size, read_timeout: timeout]
        limit -> [length: limit, read_length: chunk_size, read_timeout: timeout]
      end

    case read_body(conn, read_opts) do
      {:ok, chunk, conn} ->
        new_total = total + byte_size(chunk)

        if max_size != :infinity and new_total > max_size do
          {:error, :payload_too_large, conn}
        else
          full = IO.iodata_to_binary(Enum.reverse([chunk | acc]))
          {:ok, full, conn}
        end

      {:more, chunk, conn} ->
        read_more_client_body(
          conn,
          [chunk | acc],
          total + byte_size(chunk),
          max_size,
          chunk_size,
          timeout
        )

      {:error, reason} ->
        Logger.warning("Error reading client request body chunk: #{inspect(reason)}")
        full = IO.iodata_to_binary(Enum.reverse(acc))
        {:ok, full, conn}
    end
  end

  defp security_headers_global? do
    System.get_env("VARCO_SECURITY_HEADERS") in ["true", "1"]
  end

  defp apply_security_headers(conn) do
    conn =
      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("x-frame-options", "SAMEORIGIN")
      |> put_resp_header("referrer-policy", "strict-origin-when-cross-origin")

    if conn.scheme == :https do
      put_resp_header(conn, "strict-transport-security", "max-age=31536000; includeSubDomains")
    else
      conn
    end
  end

  defp client_ip(conn) do
    conn.remote_ip |> :inet.ntoa() |> to_string()
  end

  defp compress_global? do
    System.get_env("VARCO_COMPRESS") in ["true", "1"]
  end

  defp accepts_gzip?(conn) do
    case get_req_header(conn, "accept-encoding") do
      [val | _] -> String.contains?(String.downcase(val), "gzip")
      _ -> false
    end
  end

  defp header_present?(headers, target) do
    Enum.any?(headers, fn {k, _v} -> String.downcase(k) == target end)
  end

  defp finish_gzip_stream(conn, nil, bytes), do: {conn, bytes}

  defp finish_gzip_stream(conn, zstream, bytes) do
    tail = IO.iodata_to_binary(:zlib.deflate(zstream, "", :finish))
    close_gzip_stream(zstream)

    if byte_size(tail) > 0 do
      case chunk(conn, tail) do
        {:ok, c} -> {c, bytes + byte_size(tail)}
        {:error, :closed} -> {conn, bytes}
      end
    else
      {conn, bytes}
    end
  end

  defp close_gzip_stream(nil), do: :ok

  defp close_gzip_stream(zstream) do
    :zlib.deflateEnd(zstream)
    :zlib.close(zstream)
  catch
    _, _ -> :ok
  end

  defp retryable_error?(%Finch.Error{reason: reason}), do: reason in [:econnrefused, :closed]

  defp retryable_error?(%Mint.TransportError{reason: reason}),
    do: reason in [:econnrefused, :closed]

  defp retryable_error?(%{reason: reason}) when reason in [:econnrefused, :closed], do: true
  defp retryable_error?(_), do: false

  defp extract_error_reason(%{reason: reason}), do: reason
  defp extract_error_reason(reason), do: reason

  defp should_stream_request_body?(conn, route) do
    has_request_body?(conn) and
      (length(route.upstreams) <= 1 or content_length_gt?(conn, 1_048_576))
  end

  defp content_length_gt?(conn, threshold) do
    case get_req_header(conn, "content-length") do
      [val | _] ->
        case Integer.parse(val) do
          {len, ""} -> len > threshold
          _ -> false
        end

      _ ->
        false
    end
  end

  defp build_request_body_stream(conn, timeout, max_size) do
    Stream.resource(
      fn -> {conn, 0, :cont} end,
      fn
        {_c, _total, :done} ->
          {:halt, nil}

        {c, total, :cont} ->
          chunk_size = 1024 * 1024

          case read_body(c, length: chunk_size, read_length: chunk_size, read_timeout: timeout) do
            {:ok, "", next_c} ->
              {:halt, {next_c, total, :done}}

            {:ok, chunk, next_c} ->
              new_total = total + byte_size(chunk)

              if max_size != :infinity and new_total > max_size do
                throw({:varco_stream_abort, :payload_too_large})
              end

              {[chunk], {next_c, new_total, :done}}

            {:more, chunk, next_c} ->
              new_total = total + byte_size(chunk)

              if max_size != :infinity and new_total > max_size do
                throw({:varco_stream_abort, :payload_too_large})
              end

              {[chunk], {next_c, new_total, :cont}}

            {:error, _reason} ->
              {:halt, nil}
          end
      end,
      fn _ -> :ok end
    )
  end

  defp verify_forward_auth(conn, %{auth_url: nil}), do: {:ok, conn}

  defp verify_forward_auth(conn, %{auth_url: auth_url} = route) when is_binary(auth_url) do
    fwd_headers =
      [
        {"x-forwarded-method", conn.method},
        {"x-forwarded-proto", to_string(conn.scheme)},
        {"x-forwarded-host", get_request_host(conn)},
        {"x-forwarded-uri",
         conn.request_path <> if(conn.query_string != "", do: "?" <> conn.query_string, else: "")},
        {"x-real-ip", client_ip(conn)}
      ] ++
        Enum.filter(conn.req_headers, fn {k, _v} ->
          String.downcase(k) in ["cookie", "authorization"]
        end)

    req = Finch.build(:get, auth_url, fwd_headers)

    case Finch.request(req, Varco.Finch, receive_timeout: 5_000) do
      {:ok, %Finch.Response{status: status, headers: resp_headers}} when status in 200..299 ->
        updated_req_headers =
          Enum.reduce(route.auth_response_headers || [], conn.req_headers, fn hdr, acc ->
            case Enum.find(resp_headers, fn {k, _} -> String.downcase(k) == hdr end) do
              {_, val} -> List.keystore(acc, hdr, 0, {hdr, val})
              nil -> acc
            end
          end)

        {:ok, %{conn | req_headers: updated_req_headers}}

      {:ok, %Finch.Response{status: status, headers: resp_headers, body: body}} ->
        resp_conn =
          Enum.reduce(resp_headers, conn, fn {k, v}, acc ->
            key = String.downcase(k)

            if key in ["location", "www-authenticate", "set-cookie", "content-type"] do
              put_resp_header(acc, key, v)
            else
              acc
            end
          end)

        {:deny, send_resp(resp_conn, status, body || ""), status}

      {:error, reason} ->
        Logger.error("ForwardAuth request failed (#{auth_url}): #{inspect(reason)}")
        {:deny, send_resp(conn, 502, "Bad Gateway: Auth verification failed"), 502}
    end
  end

  defp websocket_upgrade?(conn) do
    conn.method == "GET" and
      header_has_token?(conn, "connection", "upgrade") and
      header_has_token?(conn, "upgrade", "websocket")
  end

  defp header_has_token?(conn, header_name, token) do
    case get_req_header(conn, header_name) do
      [] ->
        false

      headers ->
        token_down = String.downcase(token)

        Enum.any?(headers, fn value ->
          value
          |> String.downcase()
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.member?(token_down)
        end)
    end
  end

  defp prepare_websocket_upstream_headers(conn, route) do
    excluded = [
      "connection",
      "upgrade",
      "keep-alive",
      "proxy-authenticate",
      "proxy-authorization",
      "te",
      "trailers",
      "transfer-encoding",
      "sec-websocket-key",
      "sec-websocket-version",
      "sec-websocket-extensions",
      "host"
    ]

    conn.req_headers
    |> Enum.reject(fn {k, _v} -> String.downcase(k) in excluded end)
    |> apply_forwarded_headers(conn, route)
  end

  defp apply_forwarded_headers(headers, conn, route) do
    client_ip =
      conn.remote_ip
      |> :inet.ntoa()
      |> to_string()

    trust_incoming? = not TrustedProxies.configured?() or TrustedProxies.trusted?(conn.remote_ip)

    headers =
      if trust_incoming? do
        headers
      else
        Enum.reject(headers, fn {k, _} ->
          String.downcase(k) in [
            "x-forwarded-for",
            "x-forwarded-proto",
            "x-forwarded-host",
            "x-forwarded-port",
            "x-real-ip",
            "forwarded"
          ]
        end)
      end

    existing_xff =
      case List.keyfind(headers, "x-forwarded-for", 0) do
        {_, val} -> val <> ", " <> client_ip
        nil -> client_ip
      end

    request_host = get_request_host(conn)
    proto = to_string(conn.scheme)
    port_str = to_string(conn.port)
    rfc_forwarded = ~s(for=#{client_ip};proto=#{proto};host="#{request_host}")

    headers =
      headers
      |> List.keystore("host", 0, {"host", request_host})
      |> List.keystore("x-forwarded-for", 0, {"x-forwarded-for", existing_xff})
      |> List.keystore("x-forwarded-proto", 0, {"x-forwarded-proto", proto})
      |> List.keystore("x-forwarded-host", 0, {"x-forwarded-host", request_host})
      |> List.keystore("x-forwarded-port", 0, {"x-forwarded-port", port_str})
      |> List.keystore("x-real-ip", 0, {"x-real-ip", client_ip})
      |> List.keystore("forwarded", 0, {"forwarded", rfc_forwarded})

    Enum.reduce(route.request_headers, headers, fn {k, v}, acc ->
      List.keystore(acc, String.downcase(k), 0, {String.downcase(k), v})
    end)
  end

  defp render_not_found(conn, host, path) do
    body = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <title>404 Not Found - Varco</title>
      <style>
        body { font-family: system-ui, -apple-system, sans-serif; background: #0f172a; color: #f8fafc; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }
        .card { background: #1e293b; padding: 2.5rem; border-radius: 0.75rem; box-shadow: 0 10px 25px rgba(0,0,0,0.5); max-width: 500px; text-align: center; border: 1px solid #334155; }
        h1 { color: #f43f5e; margin-top: 0; font-size: 2rem; }
        code { background: #0f172a; padding: 0.2rem 0.4rem; border-radius: 0.25rem; color: #38bdf8; font-size: 0.9em; }
        p { color: #94a3b8; line-height: 1.6; }
        .logo { font-weight: 800; font-size: 1.1rem; color: #64748b; margin-top: 2rem; letter-spacing: 0.05em; text-transform: uppercase; }
      </style>
    </head>
    <body>
      <div class="card">
        <h1>404 Not Found</h1>
        <p>No Varco route configured for:</p>
        <p><code>#{Plug.HTML.html_escape(host)}#{Plug.HTML.html_escape(path)}</code></p>
        <div class="logo">Varco Reverse Proxy</div>
      </div>
    </body>
    </html>
    """

    conn
    |> put_resp_content_type("text/html")
    |> send_resp(404, body)
    |> halt()
  end

  defp emit_telemetry(start_time, conn, status, route_id, upstream, bytes \\ 0) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:varco, :proxy, :request],
      %{duration: duration, bytes_sent: bytes},
      %{
        method: conn.method,
        host: get_request_host(conn),
        path: conn.request_path,
        status: status,
        route_id: route_id,
        upstream: upstream
      }
    )
  end
end
