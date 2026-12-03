defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Keys do
  @moduledoc """
  The Ed25519 public keys the in-app updater trusts, pinned at build time.

  The list is read from `priv/update_public_keys.txt` when this module compiles,
  so it is part of the `ward` escript and nothing at run time (environment,
  feed, release asset) can add a key: a feed that is compromised or replaced by
  configuration still cannot get an update accepted without a signature from one
  of these.

  Line format: `<key-id> <base64 raw 32-byte public key>`; blank lines and `#`
  comments are ignored. Rotation is adding the new line next to the old one,
  shipping a release, then signing with the new key (docs/self-update.md).
  """

  @keys_file Path.expand("../../../../../priv/update_public_keys.txt", __DIR__)
  @external_resource @keys_file

  @pinned (case File.read(@keys_file) do
             {:ok, body} ->
               body
               |> String.split("\n")
               |> Enum.map(&String.trim/1)
               |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
               |> Enum.flat_map(fn line ->
                 case String.split(line, ~r/\s+/, parts: 2) do
                   [id, b64] ->
                     case Base.decode64(String.trim(b64)) do
                       {:ok, key} when byte_size(key) == 32 -> [{id, key}]
                       _ -> raise "#{@keys_file}: key #{id} is not a base64 32-byte Ed25519 key"
                     end

                   _ ->
                     raise "#{@keys_file}: malformed line #{inspect(line)}"
                 end
               end)

             {:error, _} ->
               []
           end)

  @doc """
  `[{key_id, raw_public_key}]` this build trusts. `Process.put(:arb_update_keys, list)`
  replaces it, for tests only (the process dictionary of the running escript is
  not reachable from outside).
  """
  @spec pinned() :: [{String.t(), binary()}]
  def pinned do
    case Process.get(:arb_update_keys) do
      list when is_list(list) -> list
      _ -> @pinned
    end
  end

  @doc "The pinned key with this id, or `:error`."
  @spec fetch(String.t()) :: {:ok, binary()} | :error
  def fetch(key_id) do
    case List.keyfind(pinned(), key_id, 0) do
      {_, key} -> {:ok, key}
      nil -> :error
    end
  end
end
