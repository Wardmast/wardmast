defmodule WardmastWeb.NodeCredentialController do
  @moduledoc """
  A remote run's credential carry-back (SI9, `docs/design/remote-workers.md` §21.3.3),
  behind `WardmastWeb.Plugs.NodeAuth`:

    * `PUT /nodes/runs/:run/credentials/codex` — the bytes of the run's live Codex
      `auth.json` after the CLI rotated it on the node, as `application/octet-stream`
      (the raw bytes: a JSON body would be parsed on the way in, not carried) with a
      `Content-Length` of at most 64 KiB (`Wardmast.Nodes.CredentialSync.max_bytes/0`).

  **Authorized by the run's credential grant**, not by its checkout context
  (`Wardmast.Nodes.Session.credential_grant/3`): the run must be one **this node's
  session** granted, and the grant outlives the run's stream by 30 minutes so a last
  rotation lands after an exit, a cancel, the owner's death or a quiesce, and after a
  primary restart. The request names a run, never a path: where the bytes go (the
  operator's login, the run's mirror) is the grant's. Anything else is a `404`.

  The body is staged and handed to the unchanged `AuthSync.sync/2`
  (`Wardmast.Nodes.CredentialSync.accept/3`), whose verdict is the answer: `200`
  `{"result": "adopted" | "unchanged" | "superseded"}`, `422` for bytes that are not a
  login (`"invalid"`). Each is recorded on the node (`credential_synced`), never with the
  login. The node keeps retrying only what it was not answered for (a `503`, no answer).
  """

  use WardmastWeb, :controller

  alias Wardmast.Actor
  alias Wardmast.Nodes
  alias Wardmast.Nodes.{CredentialSync, Registry, Session}

  require Logger

  @run_re ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
  @media_type "application/octet-stream"

  def codex(conn, %{"run" => run}) do
    case grant(conn, run, "codex") do
      {:ok, grant} -> checked(conn, grant)
      :error -> error(conn, 404, "Not found")
    end
  end

  defp checked(conn, grant) do
    cap = CredentialSync.max_bytes()

    cond do
      not octet_stream?(conn) ->
        error(conn, 415, "Send the login's bytes as #{@media_type}")

      true ->
        case declared_length(conn) do
          :missing -> error(conn, 411, "Content-Length is required")
          length when length > cap -> too_large(conn, cap)
          _length -> read_and_carry(conn, grant, cap)
        end
    end
  end

  # The cap holds however much the request declared.
  defp read_and_carry(conn, grant, cap) do
    case Plug.Conn.read_body(conn, length: cap, read_length: cap, read_timeout: 15_000) do
      {:ok, body, conn} -> carry(conn, grant, body)
      {:more, _partial, conn} -> too_large(conn, cap)
      {:error, reason} -> error(conn, 400, "Upload failed: #{inspect(reason)}")
    end
  end

  defp carry(conn, grant, body) do
    node = conn.assigns.current_node

    case CredentialSync.accept(grant, body) do
      {:ok, result} ->
        record(node, grant, result)
        answer(conn, result)

      {:error, :too_large} ->
        too_large(conn, CredentialSync.max_bytes())

      {:error, reason} ->
        Logger.warning(
          "node #{node.name}: run #{grant.run}'s #{grant.provider} login was not staged: " <>
            inspect(reason)
        )

        error(conn, 503, "The login could not be staged; send it again")
    end
  end

  defp answer(conn, :invalid) do
    conn
    |> put_status(422)
    |> json(%{error: %{message: "This is not a usable login", result: "invalid"}})
  end

  defp answer(conn, result), do: json(conn, %{result: Atom.to_string(result)})

  defp record(node, grant, result) do
    Logger.info(
      "node #{node.name}: carried back run #{grant.run}'s #{grant.provider} login: #{result}"
    )

    Nodes.record(:credential_synced, node.id, Actor.label(Actor.node(node.name)), %{
      "run" => grant.run,
      "provider" => grant.provider,
      "result" => Atom.to_string(result)
    })
  end

  defp grant(conn, run, provider) do
    node = conn.assigns[:current_node]

    with true <- is_binary(run) and Regex.match?(@run_re, run),
         true <- not is_nil(node),
         pid when is_pid(pid) <- Registry.lookup(node.id),
         {:ok, grant} <- Session.credential_grant(pid, run, provider) do
      {:ok, grant}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp octet_stream?(conn) do
    case get_req_header(conn, "content-type") do
      [value | _] ->
        value |> String.split(";") |> hd() |> String.trim() |> String.downcase() == @media_type

      [] ->
        false
    end
  end

  defp declared_length(conn) do
    with [value | _] <- get_req_header(conn, "content-length"),
         {length, ""} when length >= 0 <- Integer.parse(value) do
      length
    else
      _ -> :missing
    end
  end

  defp too_large(conn, cap), do: error(conn, 413, "The login exceeds the #{cap} byte cap")

  defp error(conn, status, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{message: message}})
  end
end
