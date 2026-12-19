defmodule Archeto.Test.ContainerfileConfig do
  @moduledoc false
  # What a builder (podman/buildah, Docker) does to an image's *config* when it runs a
  # Containerfile on top of a base: the reference the pod-mode composer's config is
  # compared with (bd-iy285l), since a pod has no builder to ask.
  #
  # `apply/2` takes an image config (the OCI/Docker config JSON, decoded) and Containerfile
  # text, and applies the final stage's config-changing instructions to `config.config`:
  #
  #   * `ENV k=v ...` / `ENV k v` — `$VAR` and `${VAR}` expand against the env so far; a
  #     key that is already set is replaced where it is, a new one is appended;
  #   * `LABEL k=v ...` — keys and values may be double-quoted (JSON escapes);
  #   * `USER`, `WORKDIR`;
  #   * `ENTRYPOINT` / `CMD` — exec (JSON) or shell form; `ENTRYPOINT` resets an inherited
  #     `CMD`, as the builders do.
  #
  # Every other instruction (RUN, COPY, ADD, ARG, ...) leaves the config alone. Only the
  # text after the last `FROM` counts: earlier stages are build-time only.

  @doc "Apply `containerfile`'s final stage to `config` (a decoded image config)."
  @spec apply(map(), String.t()) :: map()
  def apply(config, containerfile) do
    containerfile
    |> final_stage()
    |> instructions()
    |> Enum.reduce(config, &instruction/2)
  end

  defp final_stage(text) do
    lines = logical_lines(text)

    case Enum.find_index(Enum.reverse(lines), &from?/1) do
      nil -> lines
      i -> Enum.drop(lines, length(lines) - i)
    end
  end

  defp from?(line), do: Regex.match?(~r/\AFROM\s/i, line)

  # Continuation lines joined, comments and blank lines dropped.
  defp logical_lines(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&String.match?(&1, ~r/\A\s*#/))
    |> Enum.reduce({[], nil}, fn line, {acc, pending} ->
      joined = if pending, do: pending <> " " <> String.trim(line), else: String.trim(line)

      if String.ends_with?(joined, "\\"),
        do: {acc, String.trim_trailing(joined, "\\") |> String.trim_trailing()},
        else: {[joined | acc], nil}
    end)
    |> then(fn {acc, pending} -> Enum.reverse(if pending, do: [pending | acc], else: acc) end)
    |> Enum.reject(&(&1 == ""))
  end

  defp instructions(lines) do
    for line <- lines, [_, op, rest] = Regex.run(~r/\A(\S+)\s*(.*)\z/s, line) do
      {String.upcase(op), rest}
    end
  end

  defp instruction({"ENV", rest}, config) do
    Enum.reduce(pairs(rest, :env), config, fn {k, v}, acc ->
      update(acc, "Env", [], fn env -> put_env(env, k, expand(v, env)) end)
    end)
  end

  defp instruction({"LABEL", rest}, config) do
    Enum.reduce(pairs(rest, :label), config, fn {k, v}, acc ->
      update(acc, "Labels", %{}, &Map.put(&1 || %{}, k, v))
    end)
  end

  defp instruction({"USER", rest}, config), do: put(config, "User", String.trim(rest))
  defp instruction({"WORKDIR", rest}, config), do: put(config, "WorkingDir", String.trim(rest))

  defp instruction({"ENTRYPOINT", rest}, config),
    do: config |> put("Entrypoint", command(rest)) |> put("Cmd", nil)

  defp instruction({"CMD", rest}, config), do: put(config, "Cmd", command(rest))
  defp instruction(_other, config), do: config

  defp command(rest) do
    case Jason.decode(String.trim(rest)) do
      {:ok, list} when is_list(list) -> list
      _ -> ["/bin/sh", "-c", String.trim(rest)]
    end
  end

  # `k=v k2="v 2"` (or `ENV k v`, the legacy one-pair form).
  defp pairs(rest, kind) do
    rest = String.trim(rest)

    if kind == :env and not String.contains?(hd(String.split(rest, " ", parts: 2)), "=") do
      [key, value] = String.split(rest, ~r/\s+/, parts: 2)
      [{key, value}]
    else
      ~r/((?:"(?:[^"\\]|\\.)*")|[^\s=]+)=((?:"(?:[^"\\]|\\.)*")|\S*)/
      |> Regex.scan(rest)
      |> Enum.map(fn [_, k, v] -> {unquote_value(k), unquote_value(v)} end)
    end
  end

  defp unquote_value(~s(") <> _ = quoted), do: Jason.decode!(quoted)
  defp unquote_value(value), do: value

  defp expand(value, env) do
    vars = Map.new(env, fn entry -> List.to_tuple(String.split(entry, "=", parts: 2)) end)
    Regex.replace(~r/\$\{(\w+)\}|\$(\w+)/, value, fn _, a, b -> Map.get(vars, a <> b, "") end)
  end

  defp put_env(env, key, value) do
    entry = key <> "=" <> value

    case Enum.find_index(env, &String.starts_with?(&1, key <> "=")) do
      nil -> env ++ [entry]
      i -> List.replace_at(env, i, entry)
    end
  end

  defp update(config, field, default, fun) do
    inner = Map.get(config, "config") || %{}
    Map.put(config, "config", Map.put(inner, field, fun.(Map.get(inner, field) || default)))
  end

  defp put(config, field, nil) do
    Map.update(config, "config", %{}, &Map.delete(&1 || %{}, field))
  end

  defp put(config, field, value) do
    Map.put(config, "config", Map.put(Map.get(config, "config") || %{}, field, value))
  end
end
