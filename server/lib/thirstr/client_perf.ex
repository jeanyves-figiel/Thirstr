defmodule Thirstr.ClientPerf do
  @moduledoc """
  EN-23 OB-3 (#343): anonymous speed stats from the apps (`POST /v1/client/perf`).

  A batch is `{platform, build, net, metrics}`: per allowlisted name either bucket counts on the
  fixed edges below (plus one overflow slot) or a plain count. Nothing is stored: each batch is
  folded into Prometheus counters (`thirstr_client_perf_bucket{name,platform,net,le}` cumulative,
  so `histogram_quantile` works, and `thirstr_client_perf_counter{name,platform}`). No account,
  device or install id reaches the server. Unknown names are dropped, builds below `min_build`
  are dropped whole.
  """

  @edges [50, 100, 250, 500, 1000, 2500, 5000, 10_000, 30_000]
  @les Enum.map(@edges, &Integer.to_string/1) ++ ["+Inf"]
  @groups ~w(auth explore chat profile media other)
  @histograms ~w(app_start explore_first map_tiles profile_open send_ack send_delivered chat_open socket_connect) ++
                Enum.flat_map(@groups, &["api_#{&1}", "api_#{&1}_net"])
  @counters ~w(socket_reconnects outbox_retry outbox_gave_up dup_dropped decrypt_pending decrypt_gave_up expired_notices offline_minutes)
  @platforms ~w(ios android web)
  @nets ~w(wifi cell other)
  # One phone, one batch: more than this in one slot is not a real phone.
  @max_n 100_000

  def histograms, do: @histograms
  def counters, do: @counters

  @doc "Folds one batch into the counters. `{:error, _}` only for a malformed envelope."
  def record(%{"platform" => p, "metrics" => m} = params) when p in @platforms and is_map(m) do
    net = if params["net"] in @nets, do: params["net"], else: "other"
    build = Thirstr.Flags.parse_build(params["build"])

    unless Thirstr.Flags.too_old?(%{platform: p, build: build}) do
      m |> Enum.take(64) |> Enum.each(fn {name, v} -> fold(name, v, p, net) end)
    end

    :ok
  end

  def record(_),
    do: {:error, {:validation, %{platform: ["ios, android or web"], metrics: ["required"]}}}

  defp fold(name, counts, p, net) when name in @histograms and is_list(counts) do
    if length(counts) == length(@les) and Enum.all?(counts, &valid?/1) do
      counts
      |> Enum.scan(&+/2)
      |> Enum.zip(@les)
      |> Enum.each(fn {n, le} ->
        if n > 0,
          do:
            :telemetry.execute([:thirstr, :client, :perf], %{n: n}, %{
              name: name,
              platform: p,
              net: net,
              le: le
            })
      end)
    end
  end

  defp fold(name, n, p, _net) when name in @counters do
    if valid?(n) and n > 0,
      do:
        :telemetry.execute([:thirstr, :client, :perf_counter], %{n: n}, %{name: name, platform: p})
  end

  defp fold(_, _, _, _), do: :skip

  defp valid?(n), do: is_integer(n) and n >= 0 and n <= @max_n
end
