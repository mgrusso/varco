defmodule Varco.Discovery.Kubernetes do
  @moduledoc """
  Kubernetes Ingress Controller for Varco.

  Watches and synchronizes Kubernetes `Ingress` resources (`networking.k8s.io/v1`) with
  `ingressClassName: varco` and dynamically synchronizes routes into `Varco.Routing.Table`.

  Also integrates with cert-manager by synchronizing Kubernetes TLS Secrets (`kubernetes.io/tls`)
  referenced by Ingress `spec.tls[*].secretName` into `Varco.TLS.CertificateStore`.
  """

  use GenServer
  require Logger

  alias Varco.Routing.{Route, Table}
  alias Varco.TLS.CertificateStore
  alias Varco.Cluster.Sync

  @ingress_class "varco"
  @default_interval 10_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Triggers an immediate synchronization cycle with the Kubernetes API.
  """
  @spec sync_once() :: {:ok, map()} | {:error, term()}
  def sync_once do
    GenServer.call(__MODULE__, :sync_once, 30_000)
  end

  @doc """
  Returns the current operational status of the Kubernetes Ingress Controller.
  """
  @spec get_status() :: map()
  def get_status do
    GenServer.call(__MODULE__, :get_status)
  end

  @doc """
  Pure translator: maps a Kubernetes Ingress JSON resource map into a list of `%Route{}` structs.
  Returns `{:ok, [Route.t()]}` or `:ignore`.
  """
  @spec ingress_to_routes(map(), String.t()) :: {:ok, [Route.t()]} | :ignore
  def ingress_to_routes(ingress, expected_ingress_class \\ @ingress_class) when is_map(ingress) do
    if matches_ingress_class?(ingress, expected_ingress_class) do
      metadata = Map.get(ingress, "metadata", %{})
      spec = Map.get(ingress, "spec", %{})

      namespace = Map.get(metadata, "namespace", "default")
      name = Map.get(metadata, "name", "ingress")
      annotations = Map.get(metadata, "annotations", %{})

      tls_hosts = extract_tls_hosts(spec)

      strip_path = Map.get(annotations, "varco.io/strip-path", "false") == "true"
      security_headers = Map.get(annotations, "varco.io/security-headers", "false") == "true"

      upstream_tls_verify =
        Map.get(annotations, "varco.io/upstream-tls-verify", "false") == "true"

      upstream_protocol =
        cond do
          p = Map.get(annotations, "varco.io/upstream-protocol") ->
            if String.downcase(p) in ["http2", "h2c", "grpc", "grpcs"], do: :http2, else: :http1

          proto = Map.get(annotations, "nginx.ingress.kubernetes.io/backend-protocol") ->
            if String.upcase(proto) in ["GRPC", "GRPCS"], do: :http2, else: :http1

          true ->
            :http1
        end

      compress = Map.get(annotations, "varco.io/compress", "false") == "true"
      rate_limit = Map.get(annotations, "varco.io/rate-limit")

      auth_url =
        Map.get(annotations, "varco.io/auth-url") ||
          Map.get(annotations, "nginx.ingress.kubernetes.io/auth-url")

      auth_response_headers =
        Map.get(annotations, "varco.io/auth-response-headers") ||
          Map.get(annotations, "nginx.ingress.kubernetes.io/auth-response-headers")

      max_body_size =
        Map.get(annotations, "varco.io/max-body-size") ||
          Map.get(annotations, "nginx.ingress.kubernetes.io/proxy-body-size")

      lb_policy =
        if Map.get(annotations, "varco.io/load-balancer") == "random",
          do: :random,
          else: :round_robin

      scheme =
        cond do
          s = Map.get(annotations, "varco.io/upstream-scheme") ->
            String.downcase(s)

          proto = Map.get(annotations, "nginx.ingress.kubernetes.io/backend-protocol") ->
            if String.upcase(proto) in ["HTTPS", "GRPCS"], do: "https", else: "http"

          true ->
            "http"
        end

      timeout =
        cond do
          val =
              Map.get(annotations, "varco.io/proxy-timeout") ||
                Map.get(annotations, "varco.io/timeout") ->
            parse_timeout_val(val, :ms)

          val =
              Map.get(annotations, "nginx.ingress.kubernetes.io/proxy-read-timeout") ||
                Map.get(annotations, "nginx.ingress.kubernetes.io/proxy-send-timeout") ->
            parse_timeout_val(val, :seconds)

          true ->
            300_000
        end

      rules = Map.get(spec, "rules", [])

      routes =
        for {rule, rule_idx} <- Enum.with_index(rules),
            host = Map.get(rule, "host"),
            paths = get_in(rule, ["http", "paths"]) || [],
            {path_obj, path_idx} <- Enum.with_index(paths) do
          path = Map.get(path_obj, "path", "/")
          path_type = if Map.get(path_obj, "pathType") == "Exact", do: :exact, else: :prefix

          service_name = get_in(path_obj, ["backend", "service", "name"])

          port = parse_port(path_obj)

          upstream_url = "#{scheme}://#{service_name}.#{namespace}.svc.cluster.local:#{port}"

          is_tls =
            cond do
              tls_hosts == [] -> true
              host && host in tls_hosts -> true
              true -> false
            end

          route_id = "k8s-#{namespace}-#{name}-r#{rule_idx}-p#{path_idx}"

          {:ok, route} =
            Route.new(%{
              id: route_id,
              hosts: if(host, do: [host], else: []),
              path: path,
              path_type: path_type,
              upstreams: [upstream_url],
              strip_path: strip_path,
              tls: is_tls,
              load_balancer: lb_policy,
              timeout: timeout,
              max_body_size: max_body_size,
              security_headers: security_headers,
              upstream_tls_verify: upstream_tls_verify,
              upstream_protocol: upstream_protocol,
              compress: compress,
              rate_limit: rate_limit,
              auth_url: auth_url,
              auth_response_headers: auth_response_headers,
              metadata: %{
                "discovery" => "kubernetes",
                "namespace" => namespace,
                "ingress_name" => name
              }
            })

          route
        end

      {:ok, routes}
    else
      :ignore
    end
  end

  @doc """
  Extracts all TLS secret references from an Ingress resource map.
  Returns a list of `%{namespace: String.t(), secret_name: String.t(), hosts: [String.t()]}`.
  """
  @spec extract_tls_secrets(map()) :: [
          %{namespace: String.t(), secret_name: String.t(), hosts: [String.t()]}
        ]
  def extract_tls_secrets(ingress) when is_map(ingress) do
    namespace = get_in(ingress, ["metadata", "namespace"]) || "default"
    tls_items = get_in(ingress, ["spec", "tls"]) || []

    Enum.flat_map(tls_items, fn item ->
      case Map.get(item, "secretName") || Map.get(item, :secretName) do
        name when is_binary(name) and name != "" ->
          hosts = Map.get(item, "hosts") || Map.get(item, :hosts) || []
          [%{namespace: namespace, secret_name: name, hosts: hosts}]

        _ ->
          []
      end
    end)
  end

  def extract_tls_secrets(_), do: []

  # Helpers

  defp parse_port(path_obj) do
    case get_in(path_obj, ["backend", "service", "port", "number"]) do
      num when is_integer(num) and num > 0 ->
        num

      _ ->
        case get_in(path_obj, ["backend", "service", "port", "name"]) do
          "http" ->
            80

          "https" ->
            443

          name when is_binary(name) ->
            case Integer.parse(name) do
              {num, ""} when num > 0 -> num
              _ -> 80
            end

          _ ->
            80
        end
    end
  end

  defp parse_timeout_val(val, unit) do
    case val do
      "infinity" ->
        :infinity

      num_str when is_binary(num_str) ->
        case Integer.parse(num_str) do
          {num, ""} when num > 0 ->
            if unit == :seconds, do: num * 1000, else: num

          _ ->
            300_000
        end

      _ ->
        300_000
    end
  end

  defp matches_ingress_class?(ingress, expected) when is_binary(expected) do
    cond do
      expected == "*" ->
        true

      String.contains?(expected, ",") ->
        classes = expected |> String.split(",") |> Enum.map(&String.trim/1)
        matches_ingress_class?(ingress, classes)

      true ->
        matches_ingress_class?(ingress, [expected])
    end
  end

  defp matches_ingress_class?(ingress, classes) when is_list(classes) do
    spec_class = get_in(ingress, ["spec", "ingressClassName"])
    annotation_class = get_in(ingress, ["metadata", "annotations", "kubernetes.io/ingress.class"])

    cond do
      spec_class in classes -> true
      annotation_class in classes -> true
      spec_class == nil and annotation_class == nil and "varco" in classes -> true
      true -> false
    end
  end

  defp extract_tls_hosts(%{"tls" => tls_list}) when is_list(tls_list) do
    tls_list
    |> Enum.flat_map(fn item -> Map.get(item, "hosts", []) end)
    |> Enum.uniq()
  end

  defp extract_tls_hosts(_), do: []

  @doc """
  Parses a comma-separated string or list of IP addresses/hostnames into a list of
  Kubernetes loadBalancer ingress maps (`%{"ip" => ...}` or `%{"hostname" => ...}`).
  """
  @spec parse_status_addresses(nil | String.t() | [map() | String.t()]) :: [map()]
  def parse_status_addresses(nil), do: []
  def parse_status_addresses(""), do: []

  def parse_status_addresses(addresses) when is_binary(addresses) do
    addresses
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&format_status_entry/1)
  end

  def parse_status_addresses(list) when is_list(list) do
    Enum.map(list, fn
      %{"ip" => _} = map -> map
      %{"hostname" => _} = map -> map
      addr when is_binary(addr) -> format_status_entry(addr)
    end)
  end

  def parse_status_addresses(_), do: []

  defp format_status_entry(addr) do
    case :inet.parse_address(String.to_charlist(addr)) do
      {:ok, _} -> %{"ip" => addr}
      {:error, _} -> %{"hostname" => addr}
    end
  end

  @doc """
  Converts a Kubernetes Gateway API `HTTPRoute` resource map into Varco `Route` structs.
  Supports `hostnames`, `rules[].matches` (`PathPrefix`, `Exact`), `backendRefs` with `weight`,
  and `RequestHeaderModifier` / `ResponseHeaderModifier` filters.
  """
  @spec http_route_to_routes(map()) :: {:ok, [Route.t()]}
  def http_route_to_routes(http_route) when is_map(http_route) do
    metadata = Map.get(http_route, "metadata", %{})
    spec = Map.get(http_route, "spec", %{})
    namespace = Map.get(metadata, "namespace", "default")
    name = Map.get(metadata, "name", "httproute")
    hosts = Map.get(spec, "hostnames", []) || []
    rules = Map.get(spec, "rules", []) || []

    routes =
      for {rule, rule_idx} <- Enum.with_index(rules),
          backend_refs = Map.get(rule, "backendRefs", []) || [],
          backend_refs != [] do
        matches = Map.get(rule, "matches", [%{}]) || [%{}]

        {upstreams, weights} =
          Enum.reduce(backend_refs, {[], %{}}, fn ref, {u_acc, w_acc} ->
            svc_name = Map.get(ref, "name")
            svc_ns = Map.get(ref, "namespace") || namespace
            port = Map.get(ref, "port", 80)
            weight = Map.get(ref, "weight", 1)

            if is_binary(svc_name) and svc_name != "" do
              url = "http://#{svc_name}.#{svc_ns}.svc.cluster.local:#{port}"

              w_acc =
                if is_integer(weight) and weight > 0, do: Map.put(w_acc, url, weight), else: w_acc

              {u_acc ++ [url], w_acc}
            else
              {u_acc, w_acc}
            end
          end)

        {req_headers, resp_headers} = extract_gateway_filters(Map.get(rule, "filters", []) || [])

        for {match, match_idx} <- Enum.with_index(matches), upstreams != [] do
          path_spec = Map.get(match, "path", %{}) || %{}
          path = Map.get(path_spec, "value", "/")
          path_type = if Map.get(path_spec, "type") == "Exact", do: :exact, else: :prefix
          route_id = "k8s-gw-#{namespace}-#{name}-r#{rule_idx}-m#{match_idx}"

          {:ok, route} =
            Route.new(%{
              id: route_id,
              hosts: hosts,
              path: path,
              path_type: path_type,
              upstreams: upstreams,
              upstream_weights: weights,
              request_headers: req_headers,
              response_headers: resp_headers,
              tls: true,
              metadata: %{
                "discovery" => "kubernetes",
                "kind" => "HTTPRoute",
                "namespace" => namespace,
                "httproute_name" => name
              }
            })

          route
        end
      end
      |> List.flatten()

    {:ok, routes}
  end

  defp extract_gateway_filters(filters) do
    Enum.reduce(filters, {[], []}, fn filter, {req_acc, resp_acc} ->
      case Map.get(filter, "type") do
        "RequestHeaderModifier" ->
          adds =
            (get_in(filter, ["requestHeaderModifier", "set"]) || []) ++
              (get_in(filter, ["requestHeaderModifier", "add"]) || [])

          headers = Enum.map(adds, fn h -> {Map.get(h, "name", ""), Map.get(h, "value", "")} end)
          {req_acc ++ headers, resp_acc}

        "ResponseHeaderModifier" ->
          adds =
            (get_in(filter, ["responseHeaderModifier", "set"]) || []) ++
              (get_in(filter, ["responseHeaderModifier", "add"]) || [])

          headers = Enum.map(adds, fn h -> {Map.get(h, "name", ""), Map.get(h, "value", "")} end)
          {req_acc, resp_acc ++ headers}

        _ ->
          {req_acc, resp_acc}
      end
    end)
  end

  defp sync_gateway_http_routes(state) do
    url = "#{state.api_url}/apis/gateway.networking.k8s.io/v1/httproutes"

    case k8s_get(url, state) do
      {:ok, 200, %{"items" => items}} when is_list(items) ->
        Enum.flat_map(items, fn hr ->
          {:ok, routes} = http_route_to_routes(hr)
          routes
        end)

      _ ->
        []
    end
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    enabled = Keyword.get(opts, :enabled, in_kubernetes?())
    interval = Keyword.get(opts, :interval, @default_interval)
    api_url = Keyword.get(opts, :api_url, default_api_url())
    token = Keyword.get(opts, :token, default_token())
    ca_cert_path = Keyword.get(opts, :ca_cert_path, default_ca_cert_path())

    insecure_skip_tls_verify =
      Keyword.get(opts, :insecure_skip_tls_verify, default_insecure_skip_verify?())

    default_class = System.get_env("VARCO_K8S_INGRESS_CLASS", @ingress_class)
    ingress_class = Keyword.get(opts, :ingress_class, default_class)

    default_publish_status =
      System.get_env("VARCO_K8S_PUBLISH_STATUS_ADDRESS") ||
        System.get_env("VARCO_K8S_STATUS_IP")

    publish_status_address = Keyword.get(opts, :publish_status_address, default_publish_status)
    status_addresses = parse_status_addresses(publish_status_address)

    state = %{
      enabled: enabled,
      interval: interval,
      api_url: api_url,
      token: token,
      ca_cert_path: ca_cert_path,
      insecure_skip_tls_verify: insecure_skip_tls_verify,
      ingress_class: ingress_class,
      status_addresses: status_addresses,
      last_sync: nil,
      last_error: nil,
      synced_secrets: %{}
    }

    if enabled do
      Logger.info(
        "Varco Kubernetes Ingress Controller discovery enabled (API: #{api_url}, class: #{ingress_class})"
      )

      Process.send_after(self(), :sync_ingresses, 500)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:sync_once, _from, state) do
    case perform_sync(state) do
      {:ok, result, new_state} ->
        {:reply, {:ok, result}, new_state}

      {:error, reason, new_state} ->
        {:reply, {:error, reason}, new_state}
    end
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    status = %{
      enabled: state.enabled,
      api_url: state.api_url,
      ingress_class: state.ingress_class,
      status_addresses: state.status_addresses,
      interval: state.interval,
      last_sync: state.last_sync,
      last_error: state.last_error
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info(:sync_ingresses, state) do
    new_state =
      if state.enabled do
        case perform_sync(state) do
          {:ok, _result, s} -> s
          {:error, _reason, s} -> s
        end
      else
        state
      end

    if new_state.enabled do
      Process.send_after(self(), :sync_ingresses, new_state.interval)
    end

    {:noreply, new_state}
  end

  # Synchronization Implementation

  @doc """
  Executes a single synchronization cycle against the Kubernetes API.
  Synchronizes matching Ingress resources into routes and TLS secrets into CertificateStore.
  """
  def perform_sync(state) do
    url = "#{state.api_url}/apis/networking.k8s.io/v1/ingresses"

    case k8s_get(url, state) do
      {:ok, 200, %{"items" => items}} ->
        # 1. Filter matching Ingresses and translate to routes
        matching_ingresses =
          Enum.filter(items, &matches_ingress_class?(&1, state.ingress_class))

        new_routes =
          Enum.flat_map(matching_ingresses, fn ing ->
            case ingress_to_routes(ing, state.ingress_class) do
              {:ok, routes} -> routes
              _ -> []
            end
          end) ++ sync_gateway_http_routes(state)

        # 2. Sync referenced TLS secrets (cert-manager support with resourceVersion caching)
        {synced_secrets_count, updated_synced_secrets} =
          sync_tls_secrets(matching_ingresses, state)

        # 3. Synchronize routes into Table (add new/updated, remove stale)
        existing_k8s_routes =
          Table.list_routes()
          |> Enum.filter(fn r -> get_in(r.metadata, ["discovery"]) == "kubernetes" end)

        new_route_ids = MapSet.new(Enum.map(new_routes, & &1.id))

        # Remove deleted routes
        for old_route <- existing_k8s_routes do
          unless MapSet.member?(new_route_ids, old_route.id) do
            Table.remove_route(old_route.id)
            Logger.info("Removed stale Kubernetes route #{old_route.id}")
          end
        end

        # Add or update routes only when modified
        for route <- new_routes do
          existing = Enum.find(existing_k8s_routes, &(&1.id == route.id))

          if existing != route do
            Table.add_route(route)
            Sync.broadcast_route_upsert(route)
          end
        end

        # 4. Synchronize Ingress loadBalancer status if configured
        sync_ingress_statuses(matching_ingresses, state)

        Logger.debug(
          "Kubernetes sync complete: #{length(new_routes)} routes active, #{synced_secrets_count} TLS secrets managed"
        )

        new_state =
          state
          |> Map.put(:synced_secrets, updated_synced_secrets)
          |> Map.put(:last_sync, DateTime.utc_now())
          |> Map.put(:last_error, nil)

        {:ok,
         %{
           routes_count: length(new_routes),
           tls_secrets_count: synced_secrets_count
         }, new_state}

      {:ok, status, body} ->
        err = "Kubernetes API responded with status #{status}: #{inspect(body)}"
        Logger.error(err)
        {:error, err, %{state | last_error: err}}

      {:error, reason} ->
        err = "Failed to connect to Kubernetes API: #{inspect(reason)}"
        Logger.error(err)
        {:error, reason, %{state | last_error: inspect(reason)}}
    end
  end

  defp sync_tls_secrets(ingresses, state) do
    secrets_to_fetch =
      ingresses
      |> Enum.flat_map(&extract_tls_secrets/1)
      |> Enum.uniq_by(&{&1.namespace, &1.secret_name})

    Enum.reduce(secrets_to_fetch, {0, Map.get(state, :synced_secrets, %{})}, fn secret,
                                                                                {count, cache} ->
      case sync_single_secret(secret, state, cache) do
        {:ok, new_cache} -> {count + 1, new_cache}
        {:skipped, cache} -> {count + 1, cache}
        _ -> {count, cache}
      end
    end)
  end

  defp sync_single_secret(secret, state, cache) do
    url = "#{state.api_url}/api/v1/namespaces/#{secret.namespace}/secrets/#{secret.secret_name}"
    cache_key = {secret.namespace, secret.secret_name}

    case k8s_get(url, state) do
      {:ok, 200, secret_body} ->
        resource_version = get_in(secret_body, ["metadata", "resourceVersion"])

        if resource_version != nil and Map.get(cache, cache_key) == resource_version do
          {:skipped, cache}
        else
          data = Map.get(secret_body, "data", %{})
          crt_b64 = Map.get(data, "tls.crt")
          key_b64 = Map.get(data, "tls.key")

          if crt_b64 && key_b64 do
            with {:ok, cert_pem} <- Base.decode64(crt_b64, ignore: :whitespace),
                 {:ok, key_pem} <- Base.decode64(key_b64, ignore: :whitespace),
                 {:ok, meta} <-
                   CertificateStore.add_custom_certificate(cert_pem, key_pem, secret.hosts) do
              Logger.info(
                "Synchronized K8s TLS secret #{secret.namespace}/#{secret.secret_name} (version #{resource_version}) for domains #{inspect(meta.domains)}"
              )

              {:ok, Map.put(cache, cache_key, resource_version)}
            else
              {:error, reason} ->
                Logger.warning(
                  "Failed to decode/install K8s TLS secret #{secret.namespace}/#{secret.secret_name}: #{inspect(reason)}"
                )

                {:error, reason}
            end
          else
            Logger.warning(
              "K8s Secret #{secret.namespace}/#{secret.secret_name} is missing tls.crt or tls.key data"
            )

            {:error, :missing_tls_keys}
          end
        end

      {:ok, 404, _} ->
        Logger.debug(
          "K8s TLS secret #{secret.namespace}/#{secret.secret_name} not found yet (cert-manager pending?)"
        )

        {:error, :not_found}

      {:ok, status, _} ->
        Logger.warning(
          "Error fetching K8s TLS secret #{secret.namespace}/#{secret.secret_name} (status #{status})"
        )

        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.warning(
          "Failed to connect to K8s API for secret #{secret.namespace}/#{secret.secret_name}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp k8s_get(url, state) do
    headers = [
      {"authorization", "Bearer " <> (state.token || "")},
      {"accept", "application/json"}
    ]

    connect_opts = k8s_connect_opts(state)

    case Req.get(url,
           headers: headers,
           connect_options: connect_opts,
           retry: false,
           receive_timeout: 10_000
         ) do
      {:ok, %Req.Response{status: status, body: body}} ->
        parsed_body =
          if is_binary(body) do
            case Jason.decode(body) do
              {:ok, decoded} -> decoded
              _ -> body
            end
          else
            body
          end

        {:ok, status, parsed_body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp k8s_patch(url, body, state) do
    headers = [
      {"authorization", "Bearer " <> (state.token || "")},
      {"content-type", "application/merge-patch+json"},
      {"accept", "application/json"}
    ]

    connect_opts = k8s_connect_opts(state)

    case Req.patch(url,
           headers: headers,
           body: body,
           connect_options: connect_opts,
           retry: false,
           receive_timeout: 10_000
         ) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, status, resp_body}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:http_error, status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp k8s_connect_opts(state) do
    cond do
      state.insecure_skip_tls_verify ->
        [transport_opts: [verify: :verify_none]]

      state.ca_cert_path && File.exists?(state.ca_cert_path) ->
        [transport_opts: [cacertfile: state.ca_cert_path]]

      true ->
        []
    end
  end

  defp sync_ingress_statuses(ingresses, state) do
    case Map.get(state, :status_addresses, []) do
      [] ->
        :ok

      desired_entries ->
        for ingress <- ingresses do
          metadata = Map.get(ingress, "metadata", %{})
          namespace = Map.get(metadata, "namespace", "default")
          name = Map.get(metadata, "name")
          current_entries = get_in(ingress, ["status", "loadBalancer", "ingress"]) || []

          if name && status_needs_update?(current_entries, desired_entries) do
            patch_ingress_status(namespace, name, desired_entries, state)
          end
        end

        :ok
    end
  end

  defp status_needs_update?(current_entries, desired_entries) do
    desired_set = MapSet.new(desired_entries)
    current_set = MapSet.new(current_entries)
    not MapSet.subset?(desired_set, current_set)
  end

  defp patch_ingress_status(namespace, name, desired_entries, state) do
    url =
      "#{state.api_url}/apis/networking.k8s.io/v1/namespaces/#{namespace}/ingresses/#{name}/status"

    body =
      Jason.encode!(%{
        "status" => %{
          "loadBalancer" => %{
            "ingress" => desired_entries
          }
        }
      })

    case k8s_patch(url, body, state) do
      {:ok, _status, _resp} ->
        Logger.info(
          "Updated status.loadBalancer for Ingress #{namespace}/#{name} to #{inspect(desired_entries)}"
        )

        :ok

      {:error, reason} ->
        Logger.warning(
          "Failed to update status for Ingress #{namespace}/#{name}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # Environment and In-Cluster Detection

  def in_kubernetes? do
    File.exists?("/var/run/secrets/kubernetes.io/serviceaccount/token") or
      System.get_env("KUBERNETES_SERVICE_HOST") != nil or
      System.get_env("KUBERNETES_API_URL") != nil
  end

  defp default_api_url do
    System.get_env("KUBERNETES_API_URL") ||
      if host = System.get_env("KUBERNETES_SERVICE_HOST") do
        port = System.get_env("KUBERNETES_SERVICE_PORT", "443")
        "https://#{host}:#{port}"
      else
        "https://kubernetes.default.svc"
      end
  end

  defp default_token do
    System.get_env("KUBERNETES_TOKEN") ||
      (
        token_path =
          System.get_env(
            "KUBERNETES_TOKEN_PATH",
            "/var/run/secrets/kubernetes.io/serviceaccount/token"
          )

        if File.exists?(token_path) do
          token_path |> File.read!() |> String.trim()
        else
          nil
        end
      )
  end

  defp default_ca_cert_path do
    System.get_env("KUBERNETES_CA_PATH", "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
  end

  defp default_insecure_skip_verify? do
    System.get_env("KUBERNETES_INSECURE_SKIP_TLS_VERIFY") in ["true", "1"]
  end
end
