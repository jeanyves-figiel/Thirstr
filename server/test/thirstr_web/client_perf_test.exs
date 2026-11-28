defmodule ThirstrWeb.ClientPerfTest do
  # EN-23 OB-3 (#343): anonymous speed stats are folded into counters, nothing stored.
  use ThirstrWeb.ConnCase, async: false

  setup do
    ref = make_ref()
    me = self()

    :telemetry.attach_many(
      inspect(ref),
      [[:thirstr, :client, :perf], [:thirstr, :client, :perf_counter]],
      fn ev, m, md, _ -> send(me, {:t, ev, m, md}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(inspect(ref)) end)
  end

  defp events(acc \\ []) do
    receive do
      {:t, ev, m, md} -> events([{List.last(ev), m.n, md} | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  test "buckets become cumulative le counts; unknown names and bad values are dropped", %{
    conn: conn
  } do
    body = %{
      platform: "ios",
      build: 130,
      net: "wifi",
      metrics: %{
        send_ack: [1, 0, 2, 0, 0, 0, 0, 0, 0, 1],
        api_chat_net: [0, 0, 0, 0, 0, 0, 0, 0, 0, -1],
        profile_id: [1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        outbox_retry: 3,
        dup_dropped: 0
      }
    }

    conn |> post("/v1/client/perf", body) |> response(204)
    ev = events()

    assert {:perf_counter, 3, %{name: "outbox_retry", platform: "ios"}} in ev

    buckets =
      for {:perf, n, %{name: "send_ack"} = md} <- ev, into: %{} do
        assert md.platform == "ios" and md.net == "wifi"
        {md.le, n}
      end

    assert buckets == %{
             "50" => 1,
             "100" => 1,
             "250" => 3,
             "500" => 3,
             "1000" => 3,
             "2500" => 3,
             "5000" => 3,
             "10000" => 3,
             "30000" => 3,
             "+Inf" => 4
           }

    names = ev |> Enum.map(fn {_, _, md} -> md.name end) |> Enum.uniq() |> Enum.sort()
    assert names == ["outbox_retry", "send_ack"]

    # no id-like label ever
    for {_, _, md} <- ev, do: assert(Map.keys(md) -- [:name, :platform, :net, :le] == [])
  end

  test "malformed envelope is 422; old builds are dropped quietly", %{conn: conn} do
    conn |> post("/v1/client/perf", %{platform: "tv", metrics: %{}}) |> response(422)

    Thirstr.Flags.set("min_build", true, %{"ios" => 200})
    on_exit(fn -> Thirstr.Flags.set("min_build", false, %{}) end)

    build_conn()
    |> post("/v1/client/perf", %{platform: "ios", build: 150, metrics: %{outbox_retry: 1}})
    |> response(204)

    assert events() == []
  end

  test "API answers carry server-timing", %{conn: conn} do
    conn = post(conn, "/v1/client/sessions", %{platform: "ios"})
    assert [t] = get_resp_header(conn, "server-timing")
    assert t =~ ~r/^app;dur=\d+\.\d$/
  end
end
