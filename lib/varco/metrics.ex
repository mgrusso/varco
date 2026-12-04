defmodule Varco.Metrics do
  @moduledoc """
  ETS-backed Prometheus metrics collector for proxy request telemetry.
  """
  use GenServer

  @table :varco_http_metrics

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Renders collected HTTP request metrics in Prometheus exposition format.
  """
  @spec render_prometheus() :: String.t()
  def render_prometheus do
    if :ets.whereis(@table) == :undefined do
      ""
    else
      entries = :ets.tab2list(@table)

      req_lines =
        for {{:req, route_id, status}, count} <- entries do
          ~s(varco_http_requests_total{route="#{escape(route_id)}",status="#{status}"} #{count})
        end

      bytes_lines =
        for {{:bytes, route_id}, total} <- entries do
          ~s(varco_http_response_bytes_total{route="#{escape(route_id)}"} #{total})
        end

      dur_sum_lines =
        for {{:dur_sum, route_id}, sum_ms} <- entries do
          ~s(varco_http_request_duration_ms_sum{route="#{escape(route_id)}"} #{sum_ms})
        end

      dur_cnt_lines =
        for {{:dur_cnt, route_id}, cnt} <- entries do
          ~s(varco_http_request_duration_ms_count{route="#{escape(route_id)}"} #{cnt})
        end

      sections = [
        section("varco_http_requests_total", "counter", "Total HTTP requests proxied", req_lines),
        section(
          "varco_http_response_bytes_total",
          "counter",
          "Total response bytes sent by Varco",
          bytes_lines
        ),
        section(
          "varco_http_request_duration_ms_sum",
          "counter",
          "Sum of HTTP request durations in milliseconds",
          dur_sum_lines
        ),
        section(
          "varco_http_request_duration_ms_count",
          "counter",
          "Count of HTTP requests measured for duration",
          dur_cnt_lines
        )
      ]

      sections
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")
    end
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

    :telemetry.attach(
      "varco-prometheus-metrics",
      [:varco, :proxy, :request],
      &__MODULE__.handle_event/4,
      nil
    )

    {:ok, %{}}
  end

  @doc false
  def handle_event(_event, measurements, metadata, _config) do
    if :ets.whereis(@table) != :undefined do
      route_id = metadata.route_id || "-"
      status = metadata.status || 0
      bytes = Map.get(measurements, :bytes_sent, 0)
      duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)

      :ets.update_counter(@table, {:req, route_id, status}, {2, 1}, {{:req, route_id, status}, 0})
      :ets.update_counter(@table, {:bytes, route_id}, {2, bytes}, {{:bytes, route_id}, 0})

      :ets.update_counter(
        @table,
        {:dur_sum, route_id},
        {2, duration_ms},
        {{:dur_sum, route_id}, 0}
      )

      :ets.update_counter(@table, {:dur_cnt, route_id}, {2, 1}, {{:dur_cnt, route_id}, 0})
    end
  end

  defp section(_name, _type, _help, []), do: ""

  defp section(name, type, help, lines) do
    Enum.join(
      [
        "# HELP #{name} #{help}",
        "# TYPE #{name} #{type}"
        | Enum.sort(lines)
      ],
      "\n"
    ) <> "\n"
  end

  defp escape(val) do
    val
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end
end
