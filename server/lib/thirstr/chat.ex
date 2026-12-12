defmodule Thirstr.Chat do
  @moduledoc """
  MLS Delivery Service (F-07, RFC 9420 §16) and E2EE media blobs (F-08).

  The server routes opaque ciphertext between (profile, device) pairs. It never sees plaintext
  (AC-07.1): groups, membership changes and message contents are MLS handshake/application
  messages built on the device. Server-side rules are the ones that need no content:
  blocks, verification for first contact (R-07.2), rate limits, retention (R-07.12).
  """
  import Ecto.Query
  alias Thirstr.{Delivery, Notify, Repo, Social, Storage}
  alias Thirstr.Accounts.Account

  @max_ct 256 * 1024
  @kp_cap 200
  @retention_d 30
  @new_contact_per_h 30
  @kinds ~w(welcome commit app)
  # EN-24 PQ-01: accepted MLS ciphersuites. 1 = MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519,
  # 0xF00D = MLS_256_XWING_AES256GCM_SHA512_Ed25519 (built 2026-12-06, no longer created),
  # 0xF017 = MLS_256_XWING_AES256GCM_SHA256_MLDSA65 (full PQ, D-28 Q1). Private-use code points (ts-mls 2.x).
  @classic 1
  @xwing_ed 0xF00D
  @pq 0xF017
  @suites [@classic, @xwing_ed, @pq]
  # Full-PQ key packages carry an ML-DSA-65 key and two signatures: ~11 KB.
  @kp_max 16 * 1024

  # ------------------------------------------------------------------ key packages

  @doc """
  Device uploads key packages for one of its profiles (R-07 edge case: top-up each launch).
  Each package's ciphersuite is read from its wire header (PQ-01); unknown suites are refused.
  `last_resort` is one package or a list (one per suite); it replaces the last resort of its suite.
  """
  def upload_key_packages(%Account{} = a, device_id, %{"profile_id" => pid} = params) do
    packages = List.wrap(params["key_packages"])

    with {:ok, _} <- own_profile(a, pid),
         {:ok, kps} <- decode_all(packages),
         {:ok, lrs} <- decode_lr(params["last_resort"]),
         {:ok, kps} <- with_suites(kps, :key_packages),
         {:ok, lrs} <- with_suites(lrs, :last_resort),
         :ok <- cap_check(pid, device_id, length(kps)) do
      now = DateTime.utc_now()
      rows = Enum.map(kps, fn {bin, s} -> kp_row(pid, device_id, bin, s, false, now) end)
      Repo.insert_all("mls_key_packages", rows)

      for {lr, s} <- Enum.uniq_by(lrs, &elem(&1, 1)) do
        Repo.query!(
          "DELETE FROM mls_key_packages WHERE profile_id = $1 AND device_id = $2 AND last_resort AND cipher_suite = $3",
          [dump(pid), dump(device_id), s]
        )

        Repo.insert_all("mls_key_packages", [kp_row(pid, device_id, lr, s, true, now)])
      end

      {:ok, key_package_counts(a, device_id)}
    end
  end

  def upload_key_packages(_, _, _),
    do: {:error, {:validation, %{profile_id: ["can't be blank"]}}}

  defp kp_row(pid, device_id, bin, suite, last_resort, now),
    do: %{
      profile_id: dump(pid),
      device_id: dump(device_id),
      key_package: bin,
      cipher_suite: suite,
      last_resort: last_resort,
      created_at: now
    }

  @doc """
  Ciphersuite of an MLSMessage-wrapped key package (RFC 9420 §6, §10): version 1, wireformat 5
  (mls_key_package), KeyPackage version 1, then the suite. Anything else → :error.
  """
  def kp_suite(<<1::16, 5::16, 1::16, suite::16, _::binary>>) when suite in @suites,
    do: {:ok, suite}

  def kp_suite(_), do: :error

  defp with_suites(bins, field) do
    Enum.reduce_while(bins, {:ok, []}, fn b, {:ok, acc} ->
      case kp_suite(b) do
        {:ok, s} -> {:cont, {:ok, acc ++ [{b, s}]}}
        :error -> {:halt, {:error, {:validation, %{field => ["unsupported ciphersuite"]}}}}
      end
    end)
  end

  defp cap_check(pid, device_id, n) do
    %{rows: [[c]]} =
      Repo.query!(
        "SELECT count(*) FROM mls_key_packages WHERE profile_id = $1 AND device_id = $2 AND NOT last_resort",
        [dump(pid), dump(device_id)]
      )

    if c + n <= @kp_cap,
      do: :ok,
      else: {:error, {:validation, %{key_packages: ["max #{@kp_cap} per device"]}}}
  end

  @doc """
  Unused key packages per own profile on this device. `count`/`last_resort` are the classical
  suite (what older apps read), `pq` the X-Wing + Ed25519 suite (2026-12-06 build), `suites` every
  accepted suite by id (PQ-01; a suite listed here may be uploaded).
  """
  def key_package_counts(%Account{} = a, device_id) do
    rows =
      Repo.query!(
        """
        SELECT p.id::text, k.cipher_suite,
          count(k.id) FILTER (WHERE NOT k.last_resort), coalesce(bool_or(k.last_resort), false)
        FROM profiles p LEFT JOIN mls_key_packages k ON k.profile_id = p.id AND k.device_id = $2
        WHERE p.account_id = $1 GROUP BY p.id, k.cipher_suite
        """,
        [dump(a.id), dump(device_id)]
      ).rows

    empty = %{count: 0, last_resort: false}
    base = Map.new(@suites, &{Integer.to_string(&1), empty})

    rows
    |> Enum.group_by(&hd/1)
    |> Map.new(fn {pid, rs} ->
      suites =
        Enum.reduce(rs, base, fn
          [_, nil, _, _], acc -> acc
          [_, s, c, lr], acc -> Map.put(acc, Integer.to_string(s), %{count: c, last_resort: lr})
        end)

      c = suites[Integer.to_string(@classic)]

      {pid,
       %{
         count: c.count,
         last_resort: c.last_resort,
         pq: suites[Integer.to_string(@xwing_ed)],
         suites: suites
       }}
    end)
  end

  @doc """
  Claims one key package per device of `to_profile` so `from_profile` can add it to a group.
  Single-use packages are deleted; the last-resort one is reused (RFC 9420 §16.8).

  PQ-01 `suites` (preference order, default [1] = what older apps can read): the first suite every
  device of the profile has a package for is claimed for all of them, so one profile never mixes
  suites. If none covers every device, the last listed suite is claimed from the devices that have
  it, unless `strict` (then :unavailable, nothing claimed): used by chat upgrades.
  """
  def claim_key_packages(%Account{} = a, from_pid, to_pid, context \\ nil, opts \\ []) do
    with {:ok, _} <- own_profile(a, from_pid),
         {:ok, t} <- Social.target(a, to_pid),
         :ok <- probe_fence(a, to_pid),
         :ok <-
           if(from_pid == to_pid or Thirstr.Groups.together?(context, from_pid, to_pid),
             do: :ok,
             else: first_contact_ok(a, from_pid, to_pid)
           ) do
      have =
        Repo.query!(
          "SELECT device_id, array_agg(DISTINCT cipher_suite) FROM mls_key_packages WHERE profile_id = $1 GROUP BY device_id",
          [dump(t.id)]
        ).rows

      suites = Keyword.get(opts, :suites, [@classic])

      every =
        Enum.find(suites, fn s -> have != [] and Enum.all?(have, fn [_, ss] -> s in ss end) end)

      {suite, devices} =
        cond do
          every -> {every, Enum.map(have, &hd/1)}
          Keyword.get(opts, :strict, false) -> {nil, []}
          true -> {List.last(suites), for([d, ss] <- have, List.last(suites) in ss, do: d)}
        end

      kps =
        Enum.flat_map(devices, fn d ->
          case claim_one(t.id, d, suite) do
            nil -> []
            kp -> [kp]
          end
        end)

      if kps == [],
        do: {:error, {:unavailable, "This profile can't receive messages yet"}},
        else: {:ok, kps}
    end
  end

  defp claim_one(pid, device, suite) do
    Repo.transaction(fn ->
      case Repo.query!(
             """
             SELECT id, key_package, last_resort FROM mls_key_packages
             WHERE profile_id = $1 AND device_id = $2 AND cipher_suite = $3
             ORDER BY last_resort, id LIMIT 1 FOR UPDATE SKIP LOCKED
             """,
             [dump(pid), device, suite]
           ).rows do
        [[id, kp, lr]] ->
          unless lr, do: Repo.query!("DELETE FROM mls_key_packages WHERE id = $1", [id])

          %{
            id: id,
            device_id: Ecto.UUID.cast!(device),
            key_package: Base.encode64(kp),
            suite: suite
          }

        [] ->
          nil
      end
    end)
    |> elem(1)
  end

  # R-07.2: starting a chat needs a verified sender, unless the other side wrote first.
  defp first_contact_ok(%Account{} = a, from_pid, to_pid) do
    cond do
      replied_to?(from_pid, to_pid) -> :ok
      Account.verified?(a) -> far_contact_ok(a, from_pid, to_pid)
      true -> {:error, {:not_verified, "Verify to send the first message"}}
    end
  end

  # F-20 R-20.18 (#188): at most 20 new chats a day with people far away (> 2 r5 rings, ~20 km).
  @far_contacts_per_day 20
  defp far_contact_ok(a, from_pid, to_pid) do
    new? =
      Repo.query!(
        """
        SELECT 1 FROM contacts WHERE (profile_a = $1 AND profile_b = $2) OR (profile_a = $2 AND profile_b = $1)
        """,
        [dump(from_pid), dump(to_pid)]
      ).num_rows == 0

    far? =
      new? and
        Repo.query!(
          """
          SELECT 1 FROM location_cells x, location_cells y
          WHERE x.profile_id = $1 AND y.profile_id = $2
            AND NOT (y.cell_r5 IN (SELECT h3_grid_disk(x.cell_r5::h3index, 2)::bigint))
          """,
          [dump(from_pid), dump(to_pid)]
        ).num_rows > 0

    if far? do
      case Thirstr.Social.limit(a, "fc_far", @far_contacts_per_day, 86_400) do
        {:ok, _} ->
          :ok

        {:error, {:rate_limited, retry}} ->
          {:error, {:rate_limited, retry}}
      end
    else
      :ok
    end
  end

  @doc "Has `other` ever sent to `me`? (inbound contact)"
  def replied_to?(me, other) do
    Repo.query!(
      """
      SELECT 1 FROM contacts WHERE
        (profile_a = $1 AND profile_b = $2 AND b_sent > 0) OR
        (profile_a = $2 AND profile_b = $1 AND a_sent > 0)
      """,
      [dump(me), dump(other)]
    ).num_rows > 0
  end

  # ------------------------------------------------------------------ messages

  @doc """
  POST /mls/messages. `envelopes` = [{to_profile_id, to_device_id, kind, key_package_id?,
  ciphertext}]. Blocked or gone recipients are dropped without saying why (F-07 edge case).

  All-or-nothing (R-07.22): every envelope is stored in one transaction, events go out after
  commit. `client_id` makes it idempotent (R-07.18): a repeat from the same device returns the
  first result and stores / pushes nothing.
  """
  def send(%Account{} = a, device_id, params) do
    from = params["from_profile_id"]
    envs = List.wrap(params["envelopes"])

    with {:ok, _} <- own_profile(a, from),
         {:ok, cid} <- client_id(params["client_id"]),
         {:ok, group} <- decode_b64(params["group_id"], 64, :group_id),
         {:ok, envs} <- validate_envelopes(envs),
         {:ok, blobs} <- blob_ids(params["blobs"]) do
      Repo.transaction(fn ->
        case claim_client_id(device_id, cid) do
          {:repeat, res} ->
            {Map.put(res, :repeat, true), []}

          :new ->
            {res, events} = store_all(a, device_id, from, group, envs, params, cid)
            grant_blobs(a, blobs, events)
            {res, events}
        end
      end)
      |> case do
        {:ok, {res, events}} ->
          announce(events)
          link_fanout(a, params["lh"], events)
          Delivery.send_result(send_result(res, events))
          {:ok, Map.delete(res, :repeat)}

        {:error, reason} = e ->
          Delivery.send_result(
            if(match?({:rate_limited, _}, reason), do: "limited", else: "rejected")
          )

          e
      end
    end
  end

  # EN-23 OB-1: repeat = same client_id answered from the first result (duplicate caught).
  defp send_result(%{repeat: true}, _), do: "repeat"
  defp send_result(_, [_ | _]), do: "stored"
  defp send_result(%{delivered: [_ | _]}, []), do: "stored"
  defp send_result(_, []), do: "dropped"

  # I-01 R-I01.23: `lh` is an 8-byte HMAC of a shared link under a key only the sender's phone
  # has, so the server can count "same link to many people from this sender" without learning
  # the link or comparing senders. Counted in Valkey for 24 h, never stored or logged.
  @link_fanout 15
  defp link_fanout(%Account{} = a, lh, events) when is_binary(lh) and byte_size(lh) == 16 do
    if Regex.match?(~r/^[0-9a-f]{16}$/, lh) do
      for _ <- events |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
        case Thirstr.Valkey.hit("lh:#{a.id}:#{lh}", 1_000_000, 86_400) do
          {:ok, @link_fanout} -> Thirstr.Signals.record(a, :link_fanout)
          _ -> :ok
        end
      end
    end

    :ok
  end

  defp link_fanout(_, _, _), do: :ok

  @env_fields [:group_id, :kind, :key_package_id, :ciphertext, :created_at]
  # SR-13 (#153): envelopes up to this size (per device and send) ride the socket.
  @socket_max 48_000

  @doc "Topic of one device's socket (SR-13): envelopes for that device only."
  def device_topic(device_id), do: "device:" <> device_id

  # After commit. Accounts: "message.new" (push wake + clients that pull). Devices with a live
  # socket that asked for envelopes (UserChannel `env`) get them directly, or "message.pull"
  # when they are too big; such sockets ignore the account-wide "message.new".
  defp announce(events) do
    events
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.each(&Notify.event(&1, "message.new", %{}))

    for {_acc, stored} <- events, {device, rows} <- Enum.group_by(stored, & &1.to_device_id) do
      topic = device_topic(Ecto.UUID.cast!(device))
      env? = Enum.reduce(rows, 0, &(byte_size(&1.ciphertext) + &2)) <= @socket_max

      msg =
        if env?,
          do: {:event, "message.env", %{messages: Enum.map(rows, &wire/1)}},
          else: {:event, "message.pull", %{}}

      Phoenix.PubSub.broadcast(Thirstr.PubSub, topic, msg)

      path = if env? and Enum.any?(rows, & &1.live), do: "socket", else: "pull_hint"

      rows
      |> Enum.frequencies_by(&if(&1.kind == "app", do: "app", else: "handshake"))
      |> Enum.each(fn {kind, n} -> Delivery.envelopes(kind, path, n) end)
    end

    :ok
  end

  defp wire(r) do
    %{
      id: r.id,
      to_profile_id: Ecto.UUID.cast!(r.to_profile_id),
      from_profile_id: Ecto.UUID.cast!(r.from_profile_id),
      group_id: Base.encode64(r.group_id),
      kind: r.kind,
      key_package_id: r.key_package_id,
      ciphertext: Base.encode64(r.ciphertext),
      at: Thirstr.Explore.utc_any(r.created_at)
    }
  end

  defp store_all(a, device_id, from, group, envs, params, cid) do
    case Social.limit(a, "msg", 600, 3600) do
      {:ok, _} -> store_ok(a, device_id, from, group, envs, params, cid)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp store_ok(a, device_id, from, group, envs, params, cid) do
    now = DateTime.utc_now()

    {delivered, undelivered, events} =
      envs
      |> Enum.group_by(& &1.to_profile_id)
      |> Enum.reduce({[], [], []}, fn {to, list}, {ok, ko, ev} ->
        case deliver(a, device_id, from, to, group, list, now, params) do
          {:ok, nil} -> {[to | ok], ko, ev}
          {:ok, {acc, stored}} -> {[to | ok], ko, [{acc, stored} | ev]}
          :dropped -> {ok, [to | ko], ev}
          {:error, _} = e -> Repo.rollback(elem(e, 1))
        end
      end)

    res = %{delivered: delivered, undelivered: undelivered}
    save_client_id(device_id, cid, res)
    {res, events}
  end

  defp client_id(nil), do: {:ok, nil}

  defp client_id(s) when is_binary(s) and byte_size(s) in 8..64 do
    if s =~ ~r/\A[0-9A-Za-z_-]+\z/,
      do: {:ok, s},
      else: {:error, {:validation, %{client_id: ["invalid"]}}}
  end

  defp client_id(_), do: {:error, {:validation, %{client_id: ["invalid"]}}}

  # Concurrent repeats block on the PK until the first commits, then see its result.
  defp claim_client_id(_device, nil), do: :new

  defp claim_client_id(device_id, cid) do
    case Repo.query!(
           """
           INSERT INTO mls_send_keys (device_id, client_id, created_at) VALUES ($1, $2, now())
           ON CONFLICT DO NOTHING RETURNING 1
           """,
           [dump(device_id), cid]
         ).num_rows do
      1 ->
        :new

      0 ->
        %{rows: [[res]]} =
          Repo.query!(
            "SELECT result FROM mls_send_keys WHERE device_id = $1 AND client_id = $2",
            [dump(device_id), cid]
          )

        {:repeat, res || %{delivered: [], undelivered: []}}
    end
  end

  defp save_client_id(_device, nil, _res), do: :ok

  defp save_client_id(device_id, cid, res) do
    Repo.query!(
      "UPDATE mls_send_keys SET result = $3 WHERE device_id = $1 AND client_id = $2",
      [dump(device_id), cid, res]
    )
  end

  # AC-15.1 shadow quarantine: the sender sees a normal 200, nothing is stored or delivered.
  defp deliver(%Account{status: "quarantined"}, _d, _f, _t, _g, _e, _n, _p), do: {:ok, nil}

  # EN-23 OB-2: a probe account's envelopes only go to the other probe account.
  defp deliver(%Account{probe: true} = a, device_id, from, to, group, envs, now, params) do
    if Thirstr.Probe.probe_profile?(to),
      do: deliver_ok(a, device_id, from, to, group, envs, now, params),
      else: :dropped
  end

  defp deliver(a, device_id, from, to, group, envs, now, params),
    do: deliver_ok(a, device_id, from, to, group, envs, now, params)

  defp deliver_ok(a, _device_id, from, to, group, envs, now, params) do
    case Social.target(a, to) do
      {:ok, t} ->
        # Party / activity / club chats (F-10, F-11): members may write to each other freely.
        # Own other devices (R-01.6 device link) count as a group: no first-contact rules.
        group? = from == to or Thirstr.Groups.together?(params["context"], from, to)
        app? = not group? and Enum.any?(envs, &(&1.kind == "app"))

        with :ok <- if(app?, do: new_contact_check(a, from, to), else: :ok),
             :ok <- devices_belong(envs, t.account_id) do
          rows =
            Enum.map(envs, fn e ->
              %{
                to_profile_id: dump(to),
                to_device_id: dump(e.to_device_id),
                from_profile_id: dump(from),
                group_id: group,
                kind: e.kind,
                key_package_id: e.key_package_id,
                ciphertext: e.ciphertext,
                created_at: now,
                # EN-23 OB-1: recipient online when stored (live envelope socket)
                live: Delivery.live?(e.to_device_id)
              }
            end)

          {_, stored} =
            Repo.insert_all("mls_messages", rows,
              returning:
                [:id, :to_device_id, :to_profile_id, :from_profile_id, :live] ++ @env_fields
            )

          if app?, do: count_contact(from, to, now)
          store_franking(params["franking_tag"], from, to, now)
          {:ok, {t.account_id, stored}}
        end

      _ ->
        :dropped
    end
  end

  # EN-23 OB-2: probe accounts only reach each other (no key packages either way).
  defp probe_fence(a, to_pid) do
    if Thirstr.Probe.probe?(a) == Thirstr.Probe.probe_profile?(to_pid),
      do: :ok,
      else: {:error, {:unavailable, "This profile can't receive messages yet"}}
  end

  # R-07.2 + api.md rate limit: new contacts 30/h, unverified 0 (unless replying).
  defp new_contact_check(a, from, to) do
    cond do
      replied_to?(from, to) or sent_before?(from, to) -> :ok
      not Account.verified?(a) -> {:error, {:not_verified, "Verify to send the first message"}}
      true -> with {:ok, _} <- Social.limit(a, "newc", @new_contact_per_h, 3600), do: :ok
    end
  end

  defp sent_before?(from, to) do
    Repo.query!(
      """
      SELECT 1 FROM contacts WHERE
        (profile_a = $1 AND profile_b = $2 AND a_sent > 0) OR
        (profile_a = $2 AND profile_b = $1 AND b_sent > 0)
      """,
      [dump(from), dump(to)]
    ).num_rows > 0
  end

  defp devices_belong(envs, account_id) do
    ids = envs |> Enum.map(&dump(&1.to_device_id)) |> Enum.uniq()

    %{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM devices WHERE id = ANY($1) AND account_id = $2",
        [ids, dump(account_id)]
      )

    if n == length(ids),
      do: :ok,
      else: {:error, {:validation, %{to_device_id: ["unknown device"]}}}
  end

  # Contact pair is stored ordered (profile_a < profile_b); the increments are bound params.
  defp count_contact(from, to, now) do
    {a, b, da, db} = if from < to, do: {from, to, 1, 0}, else: {to, from, 0, 1}

    Repo.query!(
      """
      INSERT INTO contacts (profile_a, profile_b, a_sent, b_sent, created_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $5)
      ON CONFLICT (profile_a, profile_b) DO UPDATE
        SET a_sent = contacts.a_sent + $3, b_sent = contacts.b_sent + $4, updated_at = $5
      """,
      [dump(a), dump(b), da, db, now]
    )
  end

  defp store_franking(nil, _, _, _), do: :ok

  defp store_franking(tag, from, to, now) do
    case decode_b64(tag, 64, :franking_tag) do
      {:ok, t} ->
        Repo.query!(
          "INSERT INTO franking_tags (tag, from_profile_id, to_profile_id, created_at) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING",
          [t, dump(from), dump(to), now]
        )

      _ ->
        :ok
    end
  end

  defp validate_envelopes([]), do: {:error, {:validation, %{envelopes: ["can't be empty"]}}}

  defp validate_envelopes(envs) when length(envs) <= 200 do
    Enum.reduce_while(envs, {:ok, []}, fn e, {:ok, acc} ->
      with %{} <- e,
           {:ok, _} <- Ecto.UUID.cast(e["to_profile_id"]),
           {:ok, _} <- Ecto.UUID.cast(e["to_device_id"]),
           true <- e["kind"] in @kinds,
           {:ok, ct} <- decode_b64(e["ciphertext"], @max_ct, :ciphertext) do
        {:cont,
         {:ok,
          [
            %{
              to_profile_id: e["to_profile_id"],
              to_device_id: e["to_device_id"],
              kind: e["kind"],
              key_package_id: if(is_integer(e["key_package_id"]), do: e["key_package_id"]),
              ciphertext: ct
            }
            | acc
          ]}}
      else
        {:error, _} = err -> {:halt, err}
        _ -> {:halt, {:error, {:validation, %{envelopes: ["invalid envelope"]}}}}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp validate_envelopes(_), do: {:error, {:validation, %{envelopes: ["max 200"]}}}

  @doc "R-07.22: app messages swept unread for this device since the last pull (reported once)."
  def take_expired(device_id) do
    Repo.query!(
      """
      DELETE FROM mls_expired WHERE to_device_id = $1
      RETURNING group_id, count
      """,
      [dump(device_id)]
    ).rows
    |> Enum.group_by(fn [g, _] -> g end, fn [_, n] -> n end)
    |> Enum.map(fn {g, ns} -> %{group_id: Base.encode64(g), count: Enum.sum(ns)} end)
  end

  @doc "Pending ciphertext for this device (fallback pull; realtime only says 'something new')."
  def pull(%Account{} = a, device_id, after_id) do
    Repo.query!(
      """
      SELECT m.id, m.to_profile_id::text, m.from_profile_id::text, m.group_id, m.kind,
             m.key_package_id, m.ciphertext, m.created_at
      FROM mls_messages m JOIN profiles p ON p.id = m.to_profile_id
      WHERE m.to_device_id = $1 AND p.account_id = $2 AND m.id > $3
      ORDER BY m.id LIMIT 200
      """,
      [dump(device_id), dump(a.id), after_id || 0]
    ).rows
    |> Enum.map(fn [id, to, from, g, kind, kp, ct, at] ->
      %{
        id: id,
        to_profile_id: to,
        from_profile_id: from,
        group_id: Base.encode64(g),
        kind: kind,
        key_package_id: kp,
        ciphertext: Base.encode64(ct),
        at: Thirstr.Explore.utc_any(at)
      }
    end)
  end

  @doc """
  Device acknowledges processed messages; the server deletes them (R-07.12). `path` = how the
  ack came (`"socket"` or `"rest"`), for EN-23 OB-1 delivery metrics.
  """
  def ack(a, device_id, ids, path \\ "rest")

  def ack(%Account{}, device_id, ids, path) when is_list(ids) do
    ids = Enum.filter(ids, &is_integer/1)

    {n, rows} =
      from(m in "mls_messages",
        where: m.id in ^ids and m.to_device_id == type(^device_id, :binary_id),
        select: {m.created_at, m.live}
      )
      |> Repo.delete_all()

    record_latency(Enum.map(rows, &elem(&1, 0)))
    observe_delivery(rows, path)
    if n > 0, do: count_skipped(device_id, Enum.min(ids))
    {:ok, n}
  end

  def ack(_, _, _, _), do: {:error, {:validation, %{ids: ["must be a list"]}}}

  defp observe_delivery(rows, path) do
    now = DateTime.utc_now()

    for {at, live} <- rows,
        do:
          Delivery.delivered(
            path,
            live,
            DateTime.diff(now, Thirstr.Explore.utc_any(at), :millisecond)
          )

    :ok
  end

  # EN-23 OB-1: the device acked later messages but older ones (> 5 min) are still waiting.
  defp count_skipped(device_id, min_id) do
    %{rows: [[n]]} =
      Repo.query!(
        """
        SELECT count(*) FROM mls_messages
        WHERE to_device_id = $1 AND id < $2 AND created_at < now() - interval '5 minutes'
        """,
        [dump(device_id), min_id]
      )

    Delivery.skipped(n)
  end

  # R-07.24: aggregate insert → ack histogram per day. Upper bounds in ms; last = slower.
  @buckets [250, 500, 1000, 5000, 60_000, 3_600_000]
  def latency_buckets, do: @buckets

  defp record_latency([]), do: :ok

  defp record_latency(ats) do
    now = DateTime.utc_now()

    ats
    |> Enum.map(fn at ->
      bucket(DateTime.diff(now, Thirstr.Explore.utc_any(at), :millisecond))
    end)
    |> Enum.frequencies()
    |> Enum.each(fn {b, n} ->
      Repo.query!(
        """
        INSERT INTO chat_delivery_stats (day, bucket, n) VALUES (current_date, $1, $2)
        ON CONFLICT (day, bucket) DO UPDATE SET n = chat_delivery_stats.n + $2
        """,
        [b, n]
      )
    end)
  end

  defp bucket(ms), do: Enum.find(@buckets, 0, &(ms <= &1))

  @doc "Admin: histogram rows for the last `days` days → [{day, bucket, n}] (bucket 0 = slower)."
  def delivery_stats(days \\ 14) do
    Repo.query!(
      "SELECT day, bucket, n FROM chat_delivery_stats WHERE day > current_date - $1::int ORDER BY day DESC, bucket",
      [days]
    ).rows
  end

  # ------------------------------------------------------------------ media blobs (F-08)

  @max_blob 210 * 1024 * 1024

  @once_max 3 * 1024 * 1024
  @once_ttl 86_400
  @once_refetch_s 600
  # #271: signed GET for scoped chat/album blobs (a leaked URL stops working soon).
  @scoped_get_s 900

  @doc """
  Upload slot for an encrypted blob (R-08.2). Chat media expiry ≤ 30 d; album items kept.
  `once: true` = video check clip (R-18.12): ≤ 3 MB, 24 h, bound to its first fetcher.
  """
  def create_blob(%Account{} = a, %{"once" => true} = params) do
    size = params["size"]

    with true <-
           (is_integer(size) and size > 0 and size <= @once_max) ||
             {:error, {:validation, %{size: ["1 B – 3 MB"]}}},
         {:ok, _} <- Social.limit(a, "blob_once", 20, 86_400) do
      insert_blob(a, size, @once_ttl, true)
    end
  end

  def create_blob(%Account{} = a, params) do
    size = params["size"]

    # Chat media ≤ 30 d (R-08.10); private-album items live until the owner deletes them (R-08.4).
    max_ttl = if params["album"] == true, do: 10 * 365 * 86_400, else: @retention_d * 86_400
    ttl = min(params["ttl_s"] || max_ttl, max_ttl)

    with true <-
           (is_integer(size) and size > 0 and size <= @max_blob) ||
             {:error, {:validation, %{size: ["1 B – 210 MB"]}}},
         true <- (is_integer(ttl) and ttl > 0) || {:error, {:validation, %{ttl_s: ["invalid"]}}},
         {:ok, _} <- Social.limit(a, "blob", 300, 3600) do
      insert_blob(a, size, ttl, false, params["scoped"] == true)
    end
  end

  defp insert_blob(a, size, ttl, once, scoped \\ false) do
    id = Ecto.UUID.generate()
    key = "blob/#{id}"
    now = DateTime.utc_now()

    Repo.insert_all("media_blobs", [
      %{
        id: dump(id),
        account_id: dump(a.id),
        storage_key: key,
        size: size,
        once: once,
        scoped: scoped,
        expires_at: DateTime.add(now, ttl, :second),
        created_at: now
      }
    ])

    {:ok, put_url} = Storage.presigned_put(key, "application/octet-stream")
    {:ok, %{blob_id: id, put_url: put_url}}
  end

  @doc """
  Signed GET for a blob. Ids are random and only travel inside E2EE messages.
  Once blobs (R-18.12): the first caller claims it; only that account may fetch again,
  within #{@once_refetch_s} s (network retry). Signed URL lives 2 min.
  """
  def blob_url(%Account{} = a, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         %{rows: [[key, once, scoped, allowed]]} <-
           Repo.query!(
             """
             SELECT b.storage_key, b.once, b.scoped,
                    b.account_id = $2 OR EXISTS (
                      SELECT 1 FROM media_blob_grants g WHERE g.blob_id = b.id AND g.account_id = $2)
             FROM media_blobs b WHERE b.id = $1 AND b.expires_at > now()
             """,
             [dump(id), dump(a.id)]
           ) do
      cond do
        once -> claim_once(a, id)
        # #271: scoped blobs only for the uploader and the accounts it was sent to; short URL.
        scoped and allowed -> {:ok, %{url: Storage.presigned_get(key, @scoped_get_s)}}
        scoped -> {:error, :not_found}
        # Blobs from app builds before #271 (no recipients declared): old behaviour until they expire.
        true -> {:ok, %{url: Storage.presigned_get(key)}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @max_grant_blobs 200

  # #271: the recipients of a delivered message may fetch the blobs it carries. Only blobs the
  # sender's account uploaded can be granted; unknown or foreign ids are ignored.
  defp grant_blobs(_a, [], _events), do: :ok

  defp grant_blobs(a, blobs, events) do
    accounts = events |> Enum.map(fn {acc, _} -> dump(acc) end) |> Enum.uniq()

    if accounts != [] do
      Repo.query!(
        """
        INSERT INTO media_blob_grants (blob_id, account_id, created_at)
        SELECT b.id, x.acc, now()
        FROM media_blobs b CROSS JOIN unnest($2::uuid[]) AS x(acc)
        WHERE b.id = ANY($1) AND b.account_id = $3 AND x.acc <> $3
        ON CONFLICT DO NOTHING
        """,
        [blobs, accounts, dump(a.id)]
      )
    end

    :ok
  end

  defp blob_ids(list) when is_list(list) do
    ids =
      for s <- Enum.take(list, @max_grant_blobs),
          is_binary(s),
          {:ok, u} <- [Ecto.UUID.cast(s)],
          do: dump(u)

    {:ok, Enum.uniq(ids)}
  end

  defp blob_ids(nil), do: {:ok, []}
  defp blob_ids(_), do: {:error, {:validation, %{blobs: ["must be a list"]}}}

  defp claim_once(a, id) do
    case Repo.query!(
           """
           UPDATE media_blobs SET fetched_by = $2, fetched_at = coalesce(fetched_at, now())
           WHERE id = $1 AND once AND expires_at > now()
             AND (fetched_by IS NULL
                  OR (fetched_by = $2 AND fetched_at > now() - make_interval(secs => $3)))
           RETURNING storage_key
           """,
           [dump(id), dump(a.id), @once_refetch_s]
         ) do
      %{rows: [[key]]} -> {:ok, %{url: Storage.presigned_get(key, 120)}}
      _ -> {:error, :not_found}
    end
  end

  @doc "Sender deletes a blob early (view-once after all acks, unsend); a once blob also by its fetcher."
  def delete_blob(%Account{} = a, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         %{rows: [[key]]} <-
           Repo.query!(
             """
             DELETE FROM media_blobs
             WHERE id = $1 AND (account_id = $2 OR (once AND fetched_by = $2))
             RETURNING storage_key
             """,
             [dump(id), dump(a.id)]
           ) do
      Storage.delete_many([key])
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Retention sweep (R-07.12, R-08.10)."
  def sweep do
    # EN-23 OB-1: envelopes deleted unread = lost, counted per kind.
    Repo.query!(
      """
      WITH gone AS (
        DELETE FROM mls_messages WHERE created_at < now() - make_interval(days => $1)
        RETURNING to_device_id, group_id, kind
      ), ins AS (
        INSERT INTO mls_expired (to_device_id, group_id, count, created_at)
        SELECT to_device_id, group_id, count(*), now() FROM gone WHERE kind = 'app'
        GROUP BY to_device_id, group_id
      )
      SELECT CASE WHEN kind = 'app' THEN 'app' ELSE 'handshake' END, count(*) FROM gone GROUP BY 1
      """,
      [@retention_d]
    ).rows
    |> Enum.each(fn [kind, n] -> Delivery.expired(kind, n) end)

    Repo.query!("DELETE FROM mls_send_keys WHERE created_at < now() - interval '7 days'")
    Repo.query!("DELETE FROM mls_expired WHERE created_at < now() - interval '90 days'")

    Repo.query!("DELETE FROM franking_tags WHERE created_at < now() - interval '90 days'")

    keys =
      Repo.query!(
        """
        DELETE FROM media_blobs
        WHERE expires_at < now()
           OR (once AND fetched_at < now() - make_interval(secs => $1))
        RETURNING storage_key
        """,
        [@once_refetch_s]
      ).rows
      |> List.flatten()

    Storage.delete_many(keys)
    :ok
  end

  # ------------------------------------------------------------------ helpers

  def own_profile(%Account{} = a, pid) do
    with {:ok, _} <- Ecto.UUID.cast(pid || ""),
         %{rows: [[id]]} <-
           Repo.query!("SELECT id::text FROM profiles WHERE id = $1 AND account_id = $2", [
             dump(pid),
             dump(a.id)
           ]) do
      {:ok, id}
    else
      _ -> {:error, :not_found}
    end
  end

  defp decode_all(list) when length(list) <= 100 do
    Enum.reduce_while(list, {:ok, []}, fn b, {:ok, acc} ->
      case decode_b64(b, @kp_max, :key_packages) do
        {:ok, bin} -> {:cont, {:ok, [bin | acc]}}
        e -> {:halt, e}
      end
    end)
  end

  defp decode_all(_), do: {:error, {:validation, %{key_packages: ["max 100 per upload"]}}}

  defp decode_lr(nil), do: {:ok, []}
  defp decode_lr(b) when is_binary(b), do: decode_lr([b])

  defp decode_lr(list) when is_list(list) and length(list) <= 2 do
    Enum.reduce_while(list, {:ok, []}, fn b, {:ok, acc} ->
      case decode_b64(b, @kp_max, :last_resort) do
        {:ok, bin} -> {:cont, {:ok, acc ++ [bin]}}
        e -> {:halt, e}
      end
    end)
  end

  defp decode_lr(_), do: {:error, {:validation, %{last_resort: ["invalid"]}}}

  defp decode_b64(s, max, field) when is_binary(s) do
    case Base.decode64(s) do
      {:ok, bin} when byte_size(bin) > 0 and byte_size(bin) <= max -> {:ok, bin}
      _ -> {:error, {:validation, %{field => ["invalid"]}}}
    end
  end

  defp decode_b64(_, _, field), do: {:error, {:validation, %{field => ["required"]}}}

  defp dump(uuid), do: Ecto.UUID.dump!(uuid)
end
