defmodule Wardmast.Fips.ReqPlugin do
  @moduledoc """
  Req plugin that restricts outbound HTTPS TLS parameters to FIPS-approved
  versions, cipher suites, curves, and signature algorithms when FIPS mode is
  active.

  Registered globally via `Req.default_options/1` in `Wardmast.Application.start/2`
  so every `Req` request across the server and node agent honors FIPS TLS
  without per-call-site changes. Plain `http://` requests and `Req.Test`
  stubbed requests are left untouched.
  """

  alias Wardmast.Fips

  @doc "Attaches the `:fips_tls` request step to `req`."
  @spec attach(Req.Request.t()) :: Req.Request.t()
  def attach(%Req.Request{} = req) do
    Req.Request.append_request_steps(req, fips_tls: &enforce_tls/1)
  end

  @doc false
  @spec enforce_tls(Req.Request.t()) :: Req.Request.t()
  def enforce_tls(%Req.Request{url: %URI{scheme: "https"}, options: opts, private: priv} = req) do
    fips? =
      case Map.fetch(priv, :fips_enabled_override) do
        {:ok, v} -> v
        :error -> Fips.enabled?()
      end

    if opts[:plug] == nil and fips? do
      connect_opts = Map.get(opts, :connect_options, [])
      transport_opts = Keyword.get(connect_opts, :transport_opts, [])
      merged_transport = Fips.merge_tls_client_options(transport_opts)
      merged_connect = Keyword.put(connect_opts, :transport_opts, merged_transport)
      Req.Request.put_option(req, :connect_options, merged_connect)
    else
      req
    end
  end

  def enforce_tls(req), do: req
end
