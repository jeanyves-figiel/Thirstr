defmodule ThirstrWeb.Plugs.ServerTiming do
  @moduledoc """
  EN-23 OB-3 (#343): `server-timing: app;dur=<ms>` on API answers, so the app can split its
  request time into server time and network time. Time only, nothing else.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(%{path_info: ["v1" | _]} = conn, _opts) do
    t0 = System.monotonic_time()

    register_before_send(conn, fn conn ->
      us = System.convert_time_unit(System.monotonic_time() - t0, :native, :microsecond)

      put_resp_header(
        conn,
        "server-timing",
        "app;dur=" <> :erlang.float_to_binary(us / 1000, decimals: 1)
      )
    end)
  end

  def call(conn, _opts), do: conn
end
