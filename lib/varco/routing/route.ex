defmodule Varco.Routing.Route do
  @moduledoc """
  Defines a Varco reverse proxy route configuration.

  A route maps an incoming HTTP/HTTPS request (by Host header and Path)
  to one or more upstream backend servers with load balancing and TLS policies.
  """

  @enforce_keys [:id, :upstreams]
  defstruct id: nil,
            hosts: [],
            path: "/",
            path_type: :prefix,
            upstreams: [],
            strip_path: false,
            tls: true,
            load_balancer: :round_robin,
            request_headers: [],
            response_headers: [],
            timeout: 300_000,
            max_body_size: 104_857_600,
            security_headers: false,
            upstream_tls_verify: false,
            upstream_protocol: :http1,
            upstream_weights: %{},
            compress: false,
            rate_limit: nil,
            auth_url: nil,
            auth_response_headers: [],
            metadata: %{}

  @type t :: %__MODULE__{
          id: String.t(),
          hosts: [String.t()],
          path: String.t(),
          path_type: :prefix | :exact,
          upstreams: [String.t()],
          strip_path: boolean(),
          tls: boolean(),
          load_balancer: :round_robin | :random,
          request_headers: [{String.t(), String.t()}],
          response_headers: [{String.t(), String.t()}],
          timeout: pos_integer() | :infinity,
          max_body_size: pos_integer() | :infinity,
          security_headers: boolean(),
          upstream_tls_verify: boolean(),
          upstream_protocol: :http1 | :http2,
          upstream_weights: %{optional(String.t()) => pos_integer()},
          compress: boolean(),
          rate_limit: %{requests: pos_integer(), window_ms: pos_integer()} | nil,
          auth_url: String.t() | nil,
          auth_response_headers: [String.t()],
          metadata: map()
        }

  @doc """
  Constructs and normalizes a new Route struct from a map or keyword list.
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs), do: attrs |> Enum.into(%{}) |> new()

  def new(%{} = attrs) do
    id = get_string(attrs, :id) || get_string(attrs, "id") || generate_id()

    upstreams =
      get_list(attrs, :upstreams) ||
        get_list(attrs, "upstreams") ||
        case get_string(attrs, :upstream) || get_string(attrs, "upstream") do
          nil -> []
          single -> [single]
        end

    if upstreams == [] do
      {:error, :missing_upstreams}
    else
      hosts = normalize_hosts(attrs)
      path = get_string(attrs, :path) || get_string(attrs, "path") || "/"
      path = if String.starts_with?(path, "/"), do: path, else: "/" <> path

      path_type =
        case get_val(attrs, :path_type) || get_val(attrs, "path_type") do
          "exact" -> :exact
          :exact -> :exact
          _ -> :prefix
        end

      strip_path = get_bool(attrs, :strip_path, false)
      tls = get_bool(attrs, :tls, true)

      load_balancer =
        case get_val(attrs, :load_balancer) || get_val(attrs, "load_balancer") do
          "random" -> :random
          :random -> :random
          _ -> :round_robin
        end

      timeout =
        case get_val(attrs, :timeout) || get_val(attrs, "timeout") do
          :infinity ->
            :infinity

          "infinity" ->
            :infinity

          int when is_integer(int) and int > 0 ->
            int

          bin when is_binary(bin) ->
            case Integer.parse(bin) do
              {val, ""} when val > 0 -> val
              _ -> 300_000
            end

          _ ->
            300_000
        end

      normalized_upstreams = Enum.map(upstreams, &normalize_upstream_url/1)

      max_body_size =
        parse_max_body_size(get_val(attrs, :max_body_size) || get_val(attrs, "max_body_size"))

      security_headers = get_bool(attrs, :security_headers, false)
      upstream_tls_verify = get_bool(attrs, :upstream_tls_verify, false)

      upstream_protocol =
        case get_val(attrs, :upstream_protocol) || get_val(attrs, "upstream_protocol") do
          p when p in [:http2, "http2", "h2c", "grpc", "grpcs"] -> :http2
          _ -> :http1
        end

      upstream_weights =
        case get_val(attrs, :upstream_weights) || get_val(attrs, "upstream_weights") do
          %{} = w ->
            Map.new(w, fn {k, v} -> {normalize_upstream_url(to_string(k)), v} end)

          _ ->
            %{}
        end

      compress = get_bool(attrs, :compress, false)
      rate_limit = parse_rate_limit(get_val(attrs, :rate_limit) || get_val(attrs, "rate_limit"))
      auth_url = get_string(attrs, :auth_url) || get_string(attrs, "auth_url")

      auth_response_headers =
        (get_list(attrs, :auth_response_headers) || get_list(attrs, "auth_response_headers") || [])
        |> Enum.map(&String.downcase(to_string(&1)))
        |> Enum.reject(&(&1 == ""))

      route = %__MODULE__{
        id: to_string(id),
        hosts: hosts,
        path: path,
        path_type: path_type,
        upstreams: normalized_upstreams,
        strip_path: strip_path,
        tls: tls,
        load_balancer: load_balancer,
        request_headers: get_headers(attrs, :request_headers),
        response_headers: get_headers(attrs, :response_headers),
        timeout: timeout,
        max_body_size: max_body_size,
        security_headers: security_headers,
        upstream_tls_verify: upstream_tls_verify,
        upstream_protocol: upstream_protocol,
        upstream_weights: upstream_weights,
        compress: compress,
        rate_limit: rate_limit,
        auth_url: auth_url,
        auth_response_headers: auth_response_headers,
        metadata: get_map(attrs, :metadata)
      }

      {:ok, route}
    end
  end

  defp normalize_hosts(attrs) do
    raw =
      get_list(attrs, :hosts) ||
        get_list(attrs, "hosts") ||
        case get_string(attrs, :host) || get_string(attrs, "host") do
          nil -> []
          single -> [single]
        end

    raw
    |> Enum.map(&String.downcase(to_string(&1)))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_upstream_url(url) when is_binary(url) do
    url = String.trim(url)

    if String.starts_with?(url, "http://") or String.starts_with?(url, "https://") do
      url
    else
      "http://" <> url
    end
  end

  defp get_string(map, key) do
    case Map.get(map, key) do
      val when is_binary(val) and val != "" -> String.trim(val)
      val when is_atom(val) and val != nil -> Atom.to_string(val)
      _ -> nil
    end
  end

  defp get_list(map, key) do
    case Map.get(map, key) do
      list when is_list(list) -> list
      val when is_binary(val) -> String.split(val, ",") |> Enum.map(&String.trim/1)
      _ -> nil
    end
  end

  defp get_bool(map, key, default) do
    val =
      cond do
        Map.has_key?(map, key) -> Map.get(map, key)
        Map.has_key?(map, to_string(key)) -> Map.get(map, to_string(key))
        true -> default
      end

    case val do
      true -> true
      false -> false
      "true" -> true
      "false" -> false
      _ -> default
    end
  end

  defp get_val(map, key), do: Map.get(map, key)

  defp get_headers(map, key) do
    case Map.get(map, key) || Map.get(map, to_string(key)) do
      list when is_list(list) ->
        Enum.map(list, fn
          {k, v} -> {to_string(k), to_string(v)}
          %{key: k, value: v} -> {to_string(k), to_string(v)}
          %{"key" => k, "value" => v} -> {to_string(k), to_string(v)}
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)

      map when is_map(map) ->
        Enum.map(map, fn {k, v} -> {to_string(k), to_string(v)} end)

      _ ->
        []
    end
  end

  defp get_map(map, key) do
    case Map.get(map, key) || Map.get(map, to_string(key)) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp generate_id do
    "route-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
  end

  defp parse_max_body_size(nil), do: 104_857_600
  defp parse_max_body_size(:infinity), do: :infinity
  defp parse_max_body_size("0"), do: :infinity
  defp parse_max_body_size(0), do: :infinity
  defp parse_max_body_size("infinity"), do: :infinity
  defp parse_max_body_size(int) when is_integer(int) and int > 0, do: int

  defp parse_max_body_size(bin) when is_binary(bin) do
    trimmed = bin |> String.trim() |> String.downcase()

    case Regex.run(~r/^(\d+)([kmg]?)$/, trimmed) do
      [_, num_str, unit] ->
        num = String.to_integer(num_str)

        if num == 0 do
          :infinity
        else
          multiplier =
            case unit do
              "k" -> 1024
              "m" -> 1024 * 1024
              "g" -> 1024 * 1024 * 1024
              "" -> 1
            end

          num * multiplier
        end

      _ ->
        104_857_600
    end
  end

  defp parse_max_body_size(_), do: 104_857_600

  defp parse_rate_limit(nil), do: nil

  defp parse_rate_limit(%{requests: r, window_ms: w})
       when is_integer(r) and r > 0 and is_integer(w) and w > 0 do
    %{requests: r, window_ms: w}
  end

  defp parse_rate_limit(%{"requests" => r, "window_ms" => w})
       when is_integer(r) and r > 0 and is_integer(w) and w > 0 do
    %{requests: r, window_ms: w}
  end

  defp parse_rate_limit(bin) when is_binary(bin) do
    case Regex.run(~r/^\s*(\d+)\s*\/\s*(\d*)\s*(ms|s|m|h)?\s*$/i, bin) do
      [_, req_str, win_num_str, unit] ->
        requests = String.to_integer(req_str)
        win_num = if win_num_str == "", do: 1, else: String.to_integer(win_num_str)

        multiplier =
          case String.downcase(unit) do
            "ms" -> 1
            "s" -> 1000
            "m" -> 60_000
            "h" -> 3_600_000
            "" -> 1000
          end

        if requests > 0 and win_num > 0 do
          %{requests: requests, window_ms: win_num * multiplier}
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp parse_rate_limit(_), do: nil
end
