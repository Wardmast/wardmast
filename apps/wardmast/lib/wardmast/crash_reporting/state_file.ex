defmodule Wardmast.CrashReporting.StateFile do
  @moduledoc """
  Shared on-disk crash reporting opt-in state (`<data_home>/crash-reporting.json`)
  and queued report file cleanup (`<data_home>/crash-reports/*.json`).

  The Rust desktop shell reads `<data_home>/crash-reporting.json` on startup
  and inside its panic hook without needing the Elixir server or SQLite running.
  """

  @doc "Write `enabled` and `install_id` atomically to `state_path` (mode 0600)."
  @spec write(String.t(), boolean(), String.t() | nil) :: :ok | {:error, term()}
  def write(state_path, enabled?, install_id)
      when is_binary(state_path) and is_boolean(enabled?) do
    dir = Path.dirname(state_path)
    File.mkdir_p!(dir)

    body =
      Jason.encode!(%{
        "enabled" => enabled?,
        "install_id" => install_id
      })

    tmp = "#{state_path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, body)
    _ = File.chmod(tmp, 0o600)
    File.rename!(tmp, state_path)
    :ok
  rescue
    e -> {:error, e}
  end

  @doc "Read `{enabled?, install_id}` from `state_path`, defaulting to `{false, nil}`."
  @spec read(String.t()) :: %{enabled?: boolean(), install_id: String.t() | nil}
  def read(state_path) when is_binary(state_path) do
    with {:ok, raw} <- File.read(state_path),
         {:ok, %{"enabled" => enabled} = map} when is_boolean(enabled) <- Jason.decode(raw) do
      install_id =
        case Map.get(map, "install_id") do
          id when is_binary(id) and id != "" -> id
          _ -> nil
        end

      %{enabled?: enabled, install_id: install_id}
    else
      _ -> %{enabled?: false, install_id: nil}
    end
  end

  @doc """
  Delete every unsent report file (`*.json`) under `reports_dir`, covering both
  queued Elixir server reports and pending Rust desktop-shell panic reports.
  """
  @spec delete_unsent_reports(String.t()) :: :ok
  def delete_unsent_reports(reports_dir) when is_binary(reports_dir) do
    case File.ls(reports_dir) do
      {:ok, entries} ->
        Enum.each(entries, fn entry ->
          if String.ends_with?(entry, ".json") do
            _ = File.rm(Path.join(reports_dir, entry))
          end
        end)

        :ok

      {:error, :enoent} ->
        :ok

      {:error, _} ->
        :ok
    end
  end
end
