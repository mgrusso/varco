defmodule Varco.Proxy.RateLimiter do
  @moduledoc """
  Lock-free ETS-backed fixed-window rate limiter for Varco routes.
  """
  use GenServer

  @table :varco_rate_limits
  @cleanup_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Checks whether a request for `{route_id, client_ip}` is within the configured
  `%{requests: limit, window_ms: window_ms}` budget.
  Returns `:ok` or `{:error, :rate_limited, retry_after_seconds}`.
  """
  @spec check(String.t(), String.t(), map() | nil) ::
          :ok | {:error, :rate_limited, pos_integer()}
  def check(_route_id, _client_ip, nil), do: :ok

  def check(route_id, client_ip, %{requests: limit, window_ms: window_ms})
      when is_integer(limit) and limit > 0 and is_integer(window_ms) and window_ms > 0 do
    now_ms = System.monotonic_time(:millisecond)
    window_id = div(now_ms, window_ms)
    key = {route_id, client_ip, window_id}
    expires_at = (window_id + 1) * window_ms

    count =
      :ets.update_counter(@table, key, {2, 1}, {key, 0, expires_at})

    if Node.list() != [] do
      Varco.Cluster.Sync.broadcast_rate_limit_hit(key, expires_at)
    end

    if count <= limit do
      :ok
    else
      retry_after = max(div(expires_at - now_ms + 999, 1000), 1)
      {:error, :rate_limited, retry_after}
    end
  end

  def check(_route_id, _client_ip, _), do: :ok

  @doc """
  Records a rate-limit hit received from a remote cluster peer.
  """
  def record_remote_hit(key, expires_at) do
    if :ets.info(@table) != :undefined do
      :ets.update_counter(@table, key, {2, 1}, {key, 0, expires_at})
    end

    :ok
  catch
    _, _ -> :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    schedule_cleanup()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    now_ms = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now_ms}], [true]}])
    schedule_cleanup()
    {:noreply, state}
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, @cleanup_interval_ms)
  end
end
