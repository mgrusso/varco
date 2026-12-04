defmodule Varco.Proxy.TrustedProxies do
  @moduledoc """
  CIDR and IP matching for `VARCO_TRUSTED_PROXIES`.

  When `VARCO_TRUSTED_PROXIES` is configured, incoming `X-Forwarded-*` and `X-Real-IP`
  headers are only trusted when `conn.remote_ip` matches a configured CIDR/IP.
  """

  import Bitwise

  @doc """
  Returns true if `VARCO_TRUSTED_PROXIES` is set and non-empty.
  """
  @spec configured?() :: boolean()
  def configured? do
    case System.get_env("VARCO_TRUSTED_PROXIES") do
      nil -> false
      val -> String.trim(val) != ""
    end
  end

  @doc """
  Checks whether `remote_ip` matches any CIDR/IP in `VARCO_TRUSTED_PROXIES` (or `list`).
  """
  @spec trusted?(tuple(), [String.t()] | nil) :: boolean()
  def trusted?(remote_ip, list \\ nil) do
    entries = list || parse_env()
    Enum.any?(entries, &match_cidr?(remote_ip, &1))
  end

  defp parse_env do
    case System.get_env("VARCO_TRUSTED_PROXIES") do
      nil -> []
      val -> val |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end
  end

  defp match_cidr?(ip, cidr_str) do
    case String.split(cidr_str, "/", parts: 2) do
      [ip_str, prefix_str] ->
        with {:ok, net_ip} <- :inet.parse_address(String.to_charlist(ip_str)),
             {prefix, ""} <- Integer.parse(prefix_str),
             true <- tuple_size(ip) == tuple_size(net_ip) do
          bits = if tuple_size(ip) == 4, do: 32, else: 128
          ip_int = ip_to_int(ip)
          net_int = ip_to_int(net_ip)
          shift = max(bits - prefix, 0)
          ip_int >>> shift == net_int >>> shift
        else
          _ -> false
        end

      [ip_str] ->
        case :inet.parse_address(String.to_charlist(ip_str)) do
          {:ok, target_ip} -> ip == target_ip
          _ -> false
        end
    end
  end

  defp ip_to_int({a, b, c, d}) do
    (a <<< 24) + (b <<< 16) + (c <<< 8) + d
  end

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    (a <<< 112) + (b <<< 96) + (c <<< 80) + (d <<< 64) +
      (e <<< 48) + (f <<< 32) + (g <<< 16) + h
  end
end
