defmodule WardmastCli.FipsReqPlugin do
  @moduledoc """
  Req plugin for the `ward` / `arb` CLI escript that restricts outbound HTTPS
  TLS parameters to FIPS-approved versions, cipher suites, curves, and
  signature algorithms when FIPS mode is active.

  Registered globally via `Req.default_options/1` in `WardmastCli.Main.main/1`
  so outbound CLI HTTPS (`self-update`, `release deploy`, remote `WARDMAST_HOST`)
  honors FIPS TLS. Plain `http://` and `Req.Test` stubs are left untouched.

  **Caveat:** `Req.new/2` merges options with `Keyword.merge/2`, so any call
  site that passes its own `plugins:` option replaces the global `:plugins`
  list from `Req.default_options/1` and silently skips FIPS TLS unless it
  explicitly includes `WardmastCli.FipsReqPlugin`.
  """

  alias Wardmast.Fips

  @doc "Attaches the `:fips_tls` request step to `req`."
  @spec attach(Req.Request.t()) :: Req.Request.t()
  def attach(%Req.Request{} = req) do
    Req.Request.append_request_steps(req, fips_tls: &enforce_tls/1)
  end

  @doc false
  @spec enforce_tls(Req.Request.t()) :: Req.Request.t()
  def enforce_tls(%Req.Request{url: url, options: opts, private: priv} = req) do
    case Fips.req_fips_connect_options(url, opts, priv) do
      {:update, merged_connect} -> Req.Request.put_option(req, :connect_options, merged_connect)
      :unchanged -> req
    end
  end
end
