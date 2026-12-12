defmodule ThirstrWeb.ChatTest do
  use ThirstrWeb.ConnCase, async: false
  use Oban.Testing, repo: Thirstr.Repo
  import Phoenix.ChannelTest, except: [connect: 2, push: 3]
  require Phoenix.ChannelTest

  # B2: F-07 MLS delivery service, F-08 blobs, F-16 push.
  setup %{conn: conn} do
    alice = onboarded(conn)
    bob = onboarded(conn, basics: [display_name: "Bob"])
    {:ok, alice: Map.put(alice, :dev, device_of(alice)), bob: Map.put(bob, :dev, device_of(bob))}
  end

  defp device_of(%{pid: pid}) do
    %{rows: [[d]]} =
      Thirstr.Repo.query!(
        "SELECT d.id::text FROM devices d JOIN profiles p ON p.account_id = d.account_id WHERE p.id = $1 LIMIT 1",
        [Ecto.UUID.dump!(pid)]
      )

    d
  end

  defp b64(s), do: Base.encode64(s)

  # MLSMessage(KeyPackage) header: version 1, wireformat 5, KeyPackage version 1, ciphersuite.
  defp kp(body, suite \\ 1), do: <<1::16, 5::16, 1::16, suite::16>> <> body

  defp body(b64),
    do: b64 |> Base.decode64!() |> binary_part(8, byte_size(Base.decode64!(b64)) - 8)

  defp upload(u, n, lr \\ "LR", suite \\ 1) do
    u.c
    |> recycle_authed()
    |> post("/v1/mls/keypackages", %{
      profile_id: u.pid,
      key_packages: Enum.map(1..n, &b64(kp("kp-#{u.pid}-#{&1}-#{suite}", suite))),
      last_resort: lr && b64(kp(lr <> u.pid, suite))
    })
  end

  defp claim(from, to, extra \\ %{}),
    do:
      from.c
      |> recycle_authed()
      |> post(
        "/v1/mls/keypackages/claim",
        Map.merge(%{from_profile_id: from.pid, to_profile_id: to.pid}, extra)
      )

  defp send_msg(from, to, kind \\ "app", ct \\ "ciphertext") do
    from.c
    |> recycle_authed()
    |> post("/v1/mls/messages", %{
      from_profile_id: from.pid,
      group_id: b64("group-1"),
      franking_tag: b64(:crypto.strong_rand_bytes(32)),
      envelopes: [
        %{to_profile_id: to.pid, to_device_id: to.dev, kind: kind, ciphertext: b64(ct)}
      ]
    })
  end

  defp pull(u), do: u.c |> recycle_authed() |> get("/v1/mls/messages") |> json_response(200)

  test "key packages: single-use consumed, last resort reused", %{alice: a, bob: b} do
    assert %{"counts" => counts} = upload(b, 1) |> json_response(200)

    assert %{
             "count" => 1,
             "last_resort" => true,
             "pq" => %{"count" => 0, "last_resort" => false},
             "suites" => %{
               "1" => %{"count" => 1, "last_resort" => true},
               "61453" => %{"count" => 0, "last_resort" => false},
               "61463" => %{"count" => 0, "last_resort" => false}
             }
           } = counts[b.pid]

    # the client builds its MLS identity {profile, device} from this device_id
    assert %{"counts" => %{}, "device_id" => dev} =
             b.c |> recycle_authed() |> get("/v1/mls/keypackages") |> json_response(200)

    assert dev == b.dev

    [k1] = claim(a, b) |> json_response(200) |> Map.fetch!("key_packages")
    assert body(k1["key_package"]) == "kp-#{b.pid}-1-1"
    assert k1["device_id"] == b.dev

    [k2] = claim(a, b) |> json_response(200) |> Map.fetch!("key_packages")
    assert body(k2["key_package"]) == "LR" <> b.pid
    [k3] = claim(a, b) |> json_response(200) |> Map.fetch!("key_packages")
    assert k3["key_package"] == k2["key_package"]
  end

  test "no key packages → unavailable", %{alice: a, bob: b} do
    assert claim(a, b) |> json_response(409)
  end

  @tag ac: "AC-PQ.1"
  test "PQ-01: suite read from the package, best common suite claimed, unknown refused",
       %{alice: a, bob: b} do
    # unknown suite / not a key package / over 16 KB → refused
    for bad <- [kp("x", 0xF011), "not-mls", kp(String.duplicate("k", 16 * 1024), 0xF017)] do
      assert b.c
             |> recycle_authed()
             |> post("/v1/mls/keypackages", %{profile_id: b.pid, key_packages: [b64(bad)]})
             |> json_response(422)
    end

    upload(b, 2, "LR", 1)
    upload(b, 1, "LRX", 0xF00D)
    # full-PQ packages are ~11 KB
    big = String.duplicate("q", 11_000)
    assert %{"counts" => counts} = upload(b, 1, "LRQ" <> big, 0xF017) |> json_response(200)
    assert counts[b.pid]["count"] == 2
    assert counts[b.pid]["pq"] == %{"count" => 1, "last_resort" => true}
    assert counts[b.pid]["suites"]["61463"] == %{"count" => 1, "last_resort" => true}

    [k] = claim(a, b, %{suites: [0xF017, 1]}) |> json_response(200) |> Map.fetch!("key_packages")
    assert k["suite"] == 0xF017 and body(k["key_package"]) == "kp-#{b.pid}-1-#{0xF017}"
    [k] = claim(a, b, %{suites: [0xF017]}) |> json_response(200) |> Map.fetch!("key_packages")
    assert k["suite"] == 0xF017 and body(k["key_package"]) == "LRQ" <> big <> b.pid

    # older apps (no suites) only ever get classical
    [k] = claim(a, b) |> json_response(200) |> Map.fetch!("key_packages")
    assert k["suite"] == 1

    [k] = claim(a, b, %{suites: [0xF00D, 1]}) |> json_response(200) |> Map.fetch!("key_packages")
    assert k["suite"] == 0xF00D and body(k["key_package"]) == "kp-#{b.pid}-1-#{0xF00D}"
    # single-use PQ gone → last-resort PQ reused, never the other suite
    [k] = claim(a, b, %{suites: [0xF00D]}) |> json_response(200) |> Map.fetch!("key_packages")
    assert k["suite"] == 0xF00D and body(k["key_package"]) == "LRX" <> b.pid

    assert claim(a, b, %{suites: "x"}) |> json_response(422)
  end

  test "PQ-01: one device without PQ → classical for all; strict → nothing claimed",
       %{alice: a, bob: b} do
    upload(b, 1, "LR", 1)
    upload(b, 1, "LRQ", 0xF00D)
    # bob's second device runs an older app: classical packages only
    Thirstr.Repo.query!(
      """
      WITH d AS (
        INSERT INTO devices (id, account_id, platform, inserted_at, updated_at)
        SELECT gen_random_uuid(), account_id, 'ios', now(), now() FROM profiles WHERE id = $1
        RETURNING id)
      INSERT INTO mls_key_packages (profile_id, device_id, key_package, cipher_suite, last_resort, created_at)
      SELECT $1, d.id, $2, 1, true, now() FROM d
      """,
      [Ecto.UUID.dump!(b.pid), kp("old-device")]
    )

    ks = claim(a, b, %{suites: [0xF00D, 1]}) |> json_response(200) |> Map.fetch!("key_packages")
    assert length(ks) == 2 and Enum.all?(ks, &(&1["suite"] == 1))
    assert claim(a, b, %{suites: [0xF00D], strict: true}) |> json_response(409)

    assert %{"counts" => %{} = c} =
             b.c |> recycle_authed() |> get("/v1/mls/keypackages") |> json_response(200)

    assert c[b.pid]["pq"]["count"] == 1
  end

  @tag ac: "AC-07.1"
  test "send → pull → ack; server stores only ciphertext and deletes on ack", %{alice: a, bob: b} do
    assert %{"delivered" => [pid]} = send_msg(a, b) |> json_response(200)
    assert pid == b.pid
    [m] = pull(b)["messages"]
    assert Base.decode64!(m["ciphertext"]) == "ciphertext"
    assert m["from_profile_id"] == a.pid
    assert pull(a)["messages"] == []

    b.c
    |> recycle_authed()
    |> post("/v1/mls/messages/ack", %{ids: [m["id"]]})
    |> json_response(200)

    assert pull(b)["messages"] == []
  end

  @tag ac: "R-07.2"
  test "unverified can't start a chat but can reply", %{conn: conn, alice: a} do
    u = onboarded(conn, verified: false, basics: [display_name: "New"])
    u = Map.put(u, :dev, device_of(u))
    upload(u, 1)
    upload(a, 1)

    assert claim(u, a) |> json_response(403)
    assert send_msg(u, a) |> json_response(403)

    assert send_msg(a, u) |> json_response(200)
    assert claim(u, a) |> json_response(200)
    assert %{"delivered" => [_]} = send_msg(u, a) |> json_response(200)
  end

  test "blocked recipient: dropped without saying why", %{alice: a, bob: b} do
    b.c |> recycle_authed() |> post("/v1/profiles/#{a.pid}/block") |> response(204)
    assert %{"delivered" => [], "undelivered" => [_]} = send_msg(a, b) |> json_response(200)
    assert pull(b)["messages"] == []
    assert claim(a, b) |> json_response(404)
  end

  test "envelope device must belong to the recipient", %{alice: a, bob: b} do
    res =
      a.c
      |> recycle_authed()
      |> post("/v1/mls/messages", %{
        from_profile_id: a.pid,
        group_id: b64("g"),
        envelopes: [
          %{to_profile_id: b.pid, to_device_id: a.dev, kind: "app", ciphertext: b64("x")}
        ]
      })

    assert json_response(res, 422)
  end

  test "media blob: upload slot + signed GET, owner can delete", %{alice: a, bob: b} do
    %{"blob_id" => id, "put_url" => put} =
      a.c |> recycle_authed() |> post("/v1/media/upload", %{size: 1000}) |> json_response(201)

    assert put =~ "blob/"
    assert %{"url" => _} = b.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(200)
    assert b.c |> recycle_authed() |> delete("/v1/media/#{id}") |> json_response(404)
    assert a.c |> recycle_authed() |> delete("/v1/media/#{id}") |> response(204)
    assert b.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(404)
  end

  @tag ac: "AC-08.9"
  test "#271 scoped blob: only uploader and accounts it was sent to; legacy unscoped unchanged",
       %{alice: a, bob: b, conn: conn} do
    carol = onboarded(conn, basics: [display_name: "Carol"])
    get_blob = fn u, id -> u.c |> recycle_authed() |> get("/v1/media/#{id}") end

    %{"blob_id" => id} =
      a.c
      |> recycle_authed()
      |> post("/v1/media/upload", %{size: 1000, scoped: true})
      |> json_response(201)

    # Before any message carries it: only the uploader.
    assert %{"url" => url} = get_blob.(a, id) |> json_response(200)
    assert url =~ "blob/"
    assert get_blob.(b, id) |> json_response(404)

    # Carol tries to grant Alice's blob to herself through her own message: ignored.
    send_raw(carol, %{
      from_profile_id: carol.pid,
      group_id: b64("g-c"),
      envelopes: [env(a, "x")],
      blobs: [id]
    })

    assert get_blob.(carol, id) |> json_response(404)

    # Alice sends it to Bob: Bob may fetch it, Carol still may not.
    assert send_raw(a, %{
             from_profile_id: a.pid,
             group_id: b64("g-ab"),
             envelopes: [env(b, "media")],
             blobs: [id, Ecto.UUID.generate(), "not-a-uuid"]
           })
           |> json_response(200)

    assert %{"url" => _} = get_blob.(b, id) |> json_response(200)
    assert get_blob.(carol, id) |> json_response(404)

    assert send_raw(a, %{
             from_profile_id: a.pid,
             group_id: b64("g"),
             envelopes: [env(b, "y")],
             blobs: "x"
           })
           |> json_response(422)

    # Deleting the blob removes the grants with it.
    assert a.c |> recycle_authed() |> delete("/v1/media/#{id}") |> response(204)
    assert get_blob.(b, id) |> json_response(404)

    %{rows: [[0]]} = Thirstr.Repo.query!("SELECT count(*)::int FROM media_blob_grants")

    # Blobs from app builds before #271 keep the old behaviour.
    %{"blob_id" => old} =
      a.c |> recycle_authed() |> post("/v1/media/upload", %{size: 1000}) |> json_response(201)

    assert %{"url" => _} = get_blob.(carol, old) |> json_response(200)
  end

  @tag ac: "AC-18.4"
  test "once blob (video check): bound to first fetcher, fetcher can delete, swept", %{
    alice: a,
    bob: b,
    conn: conn
  } do
    assert a.c
           |> recycle_authed()
           |> post("/v1/media/upload", %{size: 4_000_000, once: true})
           |> json_response(422)

    %{"blob_id" => id} =
      a.c
      |> recycle_authed()
      |> post("/v1/media/upload", %{size: 1_500_000, once: true})
      |> json_response(201)

    assert %{"url" => _} = b.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(200)
    # retry by the same account is fine; anyone else gets 404
    assert %{"url" => _} = b.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(200)
    carol = onboarded(conn, basics: [display_name: "Carol"])
    assert carol.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(404)
    assert carol.c |> recycle_authed() |> delete("/v1/media/#{id}") |> json_response(404)
    assert b.c |> recycle_authed() |> delete("/v1/media/#{id}") |> response(204)
    assert b.c |> recycle_authed() |> get("/v1/media/#{id}") |> json_response(404)

    # refetch window: 10 min after first fetch the blob is gone for everyone
    %{"blob_id" => id2} =
      a.c
      |> recycle_authed()
      |> post("/v1/media/upload", %{size: 1000, once: true})
      |> json_response(201)

    assert %{"url" => _} =
             b.c |> recycle_authed() |> get("/v1/media/#{id2}") |> json_response(200)

    Thirstr.Repo.query!(
      "UPDATE media_blobs SET fetched_at = now() - interval '11 minutes' WHERE id = $1",
      [Ecto.UUID.dump!(id2)]
    )

    assert b.c |> recycle_authed() |> get("/v1/media/#{id2}") |> json_response(404)
    Thirstr.Chat.sweep()

    assert %{rows: []} =
             Thirstr.Repo.query!("SELECT 1 FROM media_blobs WHERE id = $1", [Ecto.UUID.dump!(id2)])
  end

  @tag ac: "AC-16.1"
  test "push: token registered, payload is content-free, wake job enqueued", %{alice: a, bob: b} do
    b.c
    |> recycle_authed()
    |> put("/v1/me/push", %{token: String.duplicate("ab", 32), platform: "ios"})
    |> response(204)

    Thirstr.Valkey.command!(["DEL", "pushq:" <> account_of(b.pid).id])
    send_msg(a, b) |> json_response(200)
    assert_enqueued(worker: Thirstr.Jobs.PushWake, args: %{event: "message.new"})

    p = Thirstr.Push.payload(false)
    assert Map.keys(p) |> Enum.sort() == ["aps", "t"]
    refute Jason.encode!(p) =~ "Bob"
    assert Thirstr.Push.payload(true)["aps"]["alert"]["title"] == "Reminder"
  end

  test "socket: typing relayed, message.new pushed", %{alice: a, bob: b} do
    {:ok, b_access} = access_of(b)
    {:ok, socket} = Phoenix.ChannelTest.connect(ThirstrWeb.UserSocket, %{"token" => b_access})
    {:ok, _, _} = subscribe_and_join(socket, ThirstrWeb.UserChannel, "user:me")

    send_msg(a, b) |> json_response(200)
    assert_push "message.new", %{}

    {:ok, a_access} = access_of(a)
    {:ok, s2} = Phoenix.ChannelTest.connect(ThirstrWeb.UserSocket, %{"token" => a_access})
    {:ok, _, ach} = subscribe_and_join(s2, ThirstrWeb.UserChannel, "user:me")

    Phoenix.ChannelTest.push(ach, "typing", %{
      "from_profile_id" => a.pid,
      "to_profile_id" => b.pid
    })

    assert_push "typing", %{from_profile_id: _}
  end

  test "socket env (SR-13): envelope pushed to the device, acked over the channel", %{
    alice: a,
    bob: b
  } do
    {:ok, b_access} = access_of(b)
    {:ok, socket} = Phoenix.ChannelTest.connect(ThirstrWeb.UserSocket, %{"token" => b_access})
    {:ok, _, ch} = subscribe_and_join(socket, ThirstrWeb.UserChannel, "user:me", %{"env" => true})

    send_msg(a, b, "app", "hello-ct") |> json_response(200)
    assert_push "message.env", %{messages: [m]}
    refute_push "message.new", _
    assert m.ciphertext == b64("hello-ct") and m.from_profile_id == a.pid and is_integer(m.id)
    # same shape as REST pull
    assert [pulled] = pull(b)["messages"]
    assert pulled["id"] == m.id and pulled["group_id"] == m.group_id and pulled["kind"] == m.kind

    ref = Phoenix.ChannelTest.push(ch, "ack", %{"ids" => [m.id]})
    assert_reply ref, :ok, %{acked: 1}
    assert pull(b)["messages"] == []

    # too big for the socket → content-free "message.pull"
    send_msg(a, b, "app", String.duplicate("x", 50_000)) |> json_response(200)
    assert_push "message.pull", %{}

    # another account can't ack my messages
    [big] = pull(b)["messages"]
    {:ok, a_access} = access_of(a)
    {:ok, s2} = Phoenix.ChannelTest.connect(ThirstrWeb.UserSocket, %{"token" => a_access})
    {:ok, _, ach} = subscribe_and_join(s2, ThirstrWeb.UserChannel, "user:me", %{"env" => true})
    ref = Phoenix.ChannelTest.push(ach, "ack", %{"ids" => [big["id"]]})
    assert_reply ref, :ok, %{acked: 0}
  end

  defp send_raw(from, body), do: from.c |> recycle_authed() |> post("/v1/mls/messages", body)

  defp env(to, ct),
    do: %{to_profile_id: to.pid, to_device_id: to.dev, kind: "app", ciphertext: b64(ct)}

  @tag ac: "AC-07.6"
  test "client_id: a repeated send stores and pushes nothing, returns the first result",
       %{alice: a, bob: b} do
    body = %{
      client_id: "abcdef0123456789abcdef01",
      from_profile_id: a.pid,
      group_id: b64("g"),
      envelopes: [env(b, "once")]
    }

    first = send_raw(a, body) |> json_response(200)
    assert first["delivered"] == [b.pid]
    assert send_raw(a, body) |> json_response(200) == first
    assert [%{"ciphertext" => ct}] = pull(b)["messages"]
    assert Base.decode64!(ct) == "once"

    assert send_raw(a, %{body | client_id: "x"}) |> json_response(422)
  end

  @tag ac: "R-07.22"
  test "send is all-or-nothing: one bad recipient stores nothing", %{alice: a, bob: b, conn: conn} do
    u = onboarded(conn, basics: [display_name: "Cleo"])
    u = Map.put(u, :dev, device_of(u))

    res =
      send_raw(a, %{
        client_id: "atomic0000000001",
        from_profile_id: a.pid,
        group_id: b64("g"),
        context: nil,
        envelopes: [env(b, "ok"), %{env(u, "bad") | to_device_id: b.dev}]
      })

    assert json_response(res, 422)
    assert pull(b)["messages"] == []

    # The failed client_id is not burned: a corrected retry goes through.
    assert %{"delivered" => [_, _]} =
             send_raw(a, %{
               client_id: "atomic0000000001",
               from_profile_id: a.pid,
               group_id: b64("g"),
               envelopes: [env(b, "ok"), env(u, "ok")]
             })
             |> json_response(200)
  end

  @tag ac: "R-07.22"
  test "sweep reports swept-unread counts once; ack records latency", %{alice: a, bob: b} do
    send_msg(a, b)
    send_msg(a, b)
    [m | _] = pull(b)["messages"]

    b.c
    |> recycle_authed()
    |> post("/v1/mls/messages/ack", %{ids: [m["id"]]})
    |> json_response(200)

    assert [[_, _, 1]] = Thirstr.Chat.delivery_stats()

    Thirstr.Repo.query!("UPDATE mls_messages SET created_at = now() - interval '31 days'")
    Thirstr.Chat.sweep()
    assert %{"messages" => [], "expired" => [%{"count" => 1, "group_id" => g}]} = pull(b)
    assert g == b64("group-1")
    assert pull(b)["expired"] == []
  end

  # EN-23 OB-1 (#343): content-free delivery metrics.
  def forward(event, m, meta, pid), do: send(pid, {:tm, event, m, meta})

  defp capture(events) do
    id = "en23-#{System.unique_integer()}"
    :telemetry.attach_many(id, events, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  @tag ac: "EN-23 OB-1"
  test "delivery metrics: online flag, socket ack time, repeat, skipped, lost, stuck",
       %{alice: a, bob: b} do
    capture([
      [:thirstr, :chat, :send],
      [:thirstr, :chat, :delivery],
      [:thirstr, :chat, :envelope],
      [:thirstr, :chat, :skipped],
      [:thirstr, :chat, :expired],
      [:thirstr, :chat],
      [:thirstr, :socket, :join]
    ])

    # offline recipient: stored with live = false
    send_msg(a, b) |> json_response(200)
    assert_receive {:tm, [:thirstr, :chat, :send], _, %{result: "stored"}}
    assert_receive {:tm, [:thirstr, :chat, :envelope], %{count: 1}, %{path: "pull_hint"}}
    assert [[false]] = Thirstr.Repo.query!("SELECT live FROM mls_messages").rows

    # online recipient
    {:ok, b_access} = access_of(b)
    {:ok, socket} = Phoenix.ChannelTest.connect(ThirstrWeb.UserSocket, %{"token" => b_access})
    {:ok, _, ch} = subscribe_and_join(socket, ThirstrWeb.UserChannel, "user:me", %{"env" => true})
    assert_receive {:tm, [:thirstr, :socket, :join], _, %{env: true}}
    assert Thirstr.Delivery.live?(b.dev)

    send_msg(a, b, "app", "live") |> json_response(200)
    assert_push "message.env", %{messages: [m]}
    assert_receive {:tm, [:thirstr, :chat, :envelope], _, %{kind: "app", path: "socket"}}

    # stuck: the old offline message is now waiting for a connected phone
    Thirstr.Repo.query!(
      "UPDATE mls_messages SET created_at = now() - interval '10 minutes' WHERE id <> $1",
      [m.id]
    )

    Thirstr.Delivery.measure()
    assert_receive {:tm, [:thirstr, :chat], %{stuck_online: 1}, _}

    # acking the newer one leaves an older one behind → skipped
    ref = Phoenix.ChannelTest.push(ch, "ack", %{"ids" => [m.id]})
    assert_reply ref, :ok, %{acked: 1}

    assert_receive {:tm, [:thirstr, :chat, :delivery], %{duration_ms: ms},
                    %{path: "socket", recipient: "online"}}

    assert ms >= 0
    assert_receive {:tm, [:thirstr, :chat, :skipped], %{count: 1}, _}

    # duplicate caught
    body = %{
      client_id: "dup00000000000001",
      from_profile_id: a.pid,
      group_id: b64("g"),
      envelopes: [env(b, "d")]
    }

    send_raw(a, body) |> json_response(200)
    assert_receive {:tm, [:thirstr, :chat, :send], _, %{result: "stored"}}

    assert send_raw(a, body) |> json_response(200) == %{
             "delivered" => [b.pid],
             "undelivered" => []
           }

    assert_receive {:tm, [:thirstr, :chat, :send], _, %{result: "repeat"}}

    # lost: swept unread
    Thirstr.Repo.query!("UPDATE mls_messages SET created_at = now() - interval '31 days'")
    Thirstr.Chat.sweep()
    assert_receive {:tm, [:thirstr, :chat, :expired], %{count: 2}, %{kind: "app"}}
  end

  @tag ac: "EN-23 OB-1"
  test "push wake: provider-accepted push then a pull records the wake time", %{bob: b} do
    capture([[:thirstr, :push, :wake], [:thirstr, :push, :wake_result]])

    Thirstr.Repo.query!("UPDATE devices SET push_platform = 'ios' WHERE id = $1", [
      Ecto.UUID.dump!(b.dev)
    ])

    Thirstr.Delivery.push_sent(b.dev, "ios")
    pull(b)
    assert_receive {:tm, [:thirstr, :push, :wake], %{duration_ms: _}, %{platform: "ios"}}
    assert_receive {:tm, [:thirstr, :push, :wake_result], _, %{result: "woke"}}
    # nothing pending → no second event
    pull(b)
    refute_receive {:tm, [:thirstr, :push, :wake_result], _, _}
  end

  defp access_of(u) do
    [auth] = Plug.Conn.get_req_header(u.c, "authorization")
    {:ok, String.replace_prefix(auth, "Bearer ", "")}
  end
end
