defmodule Wardmast.Test.NotifyApp do
  @moduledoc "A plug that answers 200 and tells `opts[:pid]` it did (readiness-probe tests)."
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    send(Keyword.fetch!(opts, :pid), :answered)
    Plug.Conn.send_resp(conn, 200, "ok")
  end
end
