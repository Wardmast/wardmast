defmodule Wardmast.CrashReporting.Sanitizer do
  @moduledoc """
  Allowlist-only sanitization and fail-closed redaction for Elixir crash reports.

  A message is sent only for exception types whose text is a fixed template of
  identifiers (see `extract_raw_message/1`); every other type sends the error
  name and frames but no message. As a second layer, any allowlisted message
  goes through `Wardmast.Redaction` (both known secrets and
  credential shape patterns) plus path, context, and structural checks. If a
  message cannot be proven safe, it is **dropped** rather than sent. Stack
  frames collapse argument lists to integer arity and strip user/worktree/repo
  filesystem prefixes.
  """

  alias Wardmast.Config.Paths
  alias Wardmast.Redaction

  @max_message_bytes 160
  @max_frames 50

  # Additional credential shapes beyond Wardmast.Redaction.redact_patterns/1.
  @extra_secret_patterns [
    ~r/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/,
    ~r/(?:api[_-]?key|token|secret|password|passwd)=[^\s&"']+/i,
    ~r/Authorization:\s*(?:Bearer|Token|Basic)\s+\S+/i,
    ~r/[A-Za-z0-9+_-]+:\/\/[^:\s\/@]+:[^@\s\/]+@[^\s]+/
  ]

  # Terms whose presence makes a message unsafe to transmit (paths, structs,
  # URLs, repo references, ticket IDs, prompt/transcript indicators).
  @unsafe_patterns [
    # Filesystem paths (home dirs, Windows user dirs, system dirs, relative ~/ or multi-segment)
    ~r/(?:^|[\s"'(:=])(?:\/(?:Users|home|root|var|tmp|opt|etc|private|mnt|srv)\/|~\/|[A-Za-z]:\\)/i,
    ~r/(?:^|[\s"'(:=])\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+/,
    ~r/(?:^|[\s"'(:=])[A-Za-z0-9._-]+\\[A-Za-z0-9._-]+/,
    # URLs and git remotes
    ~r/(?:https?|postgres(?:ql)?|sqlite|mysql|redis|ssh|git):\/\//i,
    ~r/\bgit@[A-Za-z0-9._-]+:/,
    # Inspected Elixir/Erlang terms (structs, maps, PIDs, refs, binaries)
    ~r/%\{|%[A-Z][A-Za-z0-9_.]*\{|#PID<|#Reference<|#Port<|#Function<|<<|=>|\{:/,
    # owner/repo references (excluding "[REDACTED]" which has no slash)
    ~r/\b[A-Za-z0-9._-]{2,}\/[A-Za-z0-9._-]{2,}\b/,
    # Ticket identifiers (bd-xxxx or PROJ-123)
    ~r/\bbd-[a-z0-9]{4,}\b/i,
    ~r/\b[A-Z]{2,10}-\d+\b/,
    # Prompt / transcript / ticket / env / secret indicators
    ~r/\b(?:prompt|transcript|ticket|USER_REQUEST|SYSTEM_MESSAGE|stderr|stdout|passwd|password|secret|api_key|token)\s*[:=]/i,
    # Quoted arbitrary strings (>= 16 chars inside quotes) or backticks
    ~r/"[^"]{16,}"|'[^']{16,}'|`/,
    # Long unbroken opaque tokens (>= 24 chars of token characters)
    ~r/(?<!\[)[A-Za-z0-9+\/=_-]{24,}(?!\])/
  ]

  @doc """
  Build the allowlisted error map (`name`, `backtrace`, and optional `message`).
  """
  @spec sanitize_error(term(), list(), keyword()) :: map()
  def sanitize_error(reason, stacktrace, opts \\ []) do
    name = extract_error_name(reason, collect_sensitive_strings(opts))
    backtrace = sanitize_stacktrace(stacktrace, opts)

    base = %{"name" => name, "backtrace" => backtrace}

    case extract_raw_message(reason) do
      nil ->
        base

      raw_msg ->
        case sanitize_message(raw_msg, opts) do
          {:ok, safe_msg} -> Map.put(base, "message", safe_msg)
          :drop -> base
        end
    end
  end

  @doc """
  Redact and verify an error message. Returns `{:ok, safe_message}` only when
  the redacted string passes every safety check; otherwise returns `:drop`.
  """
  @spec sanitize_message(term(), keyword()) :: {:ok, String.t()} | :drop
  def sanitize_message(msg, opts \\ [])

  def sanitize_message(msg, opts) when is_binary(msg) do
    secrets = collect_secrets(opts)
    sensitive = collect_sensitive_strings(opts)

    if contains_any?(msg, sensitive) do
      :drop
    else
      redacted =
        msg
        |> Redaction.redact(secrets)
        |> Redaction.redact_patterns()
        |> redact_extra_patterns()

      if safe_message?(redacted, secrets, sensitive) do
        {:ok, redacted}
      else
        :drop
      end
    end
  end

  def sanitize_message(_, _opts), do: :drop

  @doc """
  Format stacktrace frames with integer arity and stripped relative paths.
  Argument lists are never inspected.
  """
  @spec sanitize_stacktrace(term(), keyword()) :: [String.t()]
  def sanitize_stacktrace(stacktrace, opts \\ [])

  def sanitize_stacktrace(stacktrace, opts) when is_list(stacktrace) do
    sensitive = collect_sensitive_strings(opts)

    stacktrace
    |> Enum.take(@max_frames)
    |> Enum.flat_map(fn entry ->
      case format_frame(entry, sensitive) do
        nil -> []
        frame -> [frame]
      end
    end)
  end

  def sanitize_stacktrace(_, _opts), do: []

  @doc """
  Strip user home, worktree, and repo prefixes from a source file path.
  Keeps only a known relative prefix (`apps/...`, `lib/...`, `deps/...`,
  `src/...`, `test/...`) or the basename.
  """
  @spec sanitize_frame_path(String.t(), [String.t()]) :: String.t() | nil
  def sanitize_frame_path(path, sensitive \\ [])

  def sanitize_frame_path(path, sensitive) when is_binary(path) do
    normalized = String.replace(path, "\\", "/")

    # Greedy `.*/` cuts at the LAST known prefix, so a parent folder named
    # `lib` or `src` never leaves its own parents in the frame. An umbrella
    # `apps/<app>/lib/` prefix wins over a bare `lib/` inside it.
    rel =
      [
        ~r{^(?:.*/)?(apps/[^/]+/lib/.+)$},
        ~r{^(?:.*/)?(lib/.+|deps/[^/]+/.+|src/.+|test/.+)$}
      ]
      |> Enum.find_value(fn re ->
        case Regex.run(re, normalized) do
          [_, suffix] -> suffix
          _ -> nil
        end
      end) || Path.basename(normalized)

    if rel == "" or rel == "." or rel == ".." or contains_any?(rel, sensitive) or
         String.contains?(rel, ["~", "/Users/", "/home/"]) do
      nil
    else
      rel
    end
  end

  def sanitize_frame_path(_, _), do: nil

  # ---- Error extraction ----------------------------------------------------

  defp extract_error_name(%mod{}, sens), do: safe_module_name(mod, sens)
  defp extract_error_name({:EXIT, reason}, sens), do: "exit:" <> safe_atom_or_kind(reason, sens)

  defp extract_error_name({reason, _stack}, sens) when is_atom(reason),
    do: "exit:" <> safe_identifier(reason, sens)

  defp extract_error_name(atom, sens) when is_atom(atom),
    do: "exit:" <> safe_identifier(atom, sens)

  defp extract_error_name(_, _), do: "ErlangError"

  defp safe_atom_or_kind(%mod{}, sens), do: safe_module_name(mod, sens)
  defp safe_atom_or_kind(atom, sens) when is_atom(atom), do: safe_identifier(atom, sens)
  defp safe_atom_or_kind({atom, _}, sens) when is_atom(atom), do: safe_identifier(atom, sens)
  defp safe_atom_or_kind(_, _), do: "error"

  # A runtime-built atom can carry arbitrary text: only plain identifiers
  # (without sensitive strings) are sent; anything else becomes a generic name.
  defp safe_identifier(atom, sens) do
    str = Atom.to_string(atom)

    if Regex.match?(~r/\A[a-z_][a-zA-Z0-9_]{0,63}[?!]?\z/, str) and not contains_any?(str, sens),
      do: str,
      else: "error"
  end

  defp safe_module_name(mod, sens) do
    str = inspect(mod)

    if Regex.match?(~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/, str) and
         byte_size(str) <= 128 and not contains_any?(str, sens),
       do: str,
       else: "Exception"
  end

  # Message allowlist: only exception types whose text is a fixed template built
  # from identifiers (module/function/arity/atom key). Exception.message/1 is
  # never called, because it interpolates inspected raw terms or free text.
  defp extract_raw_message(%MatchError{}), do: "no match of right hand side value"
  defp extract_raw_message(%CaseClauseError{}), do: "no case clause matching"
  defp extract_raw_message(%CondClauseError{}), do: "no cond clause evaluated to a truthy value"
  defp extract_raw_message(%WithClauseError{}), do: "no with clause matching"

  defp extract_raw_message(%FunctionClauseError{module: mod, function: fun, arity: arity}) do
    "no function clause matching in #{inspect(mod)}.#{fun}/#{arity}"
  end

  defp extract_raw_message(%KeyError{key: key}) when is_atom(key) and not is_nil(key) do
    # Only plain identifier atoms; a runtime-built atom can carry arbitrary text.
    if Regex.match?(~r/\A[a-z_][a-zA-Z0-9_]{0,63}[?!]?\z/, Atom.to_string(key)),
      do: "key #{inspect(key)} not found",
      else: "key not found"
  end

  defp extract_raw_message(%KeyError{}), do: "key not found"
  defp extract_raw_message(%BadMapError{}), do: "expected a map"
  defp extract_raw_message(%BadBooleanError{}), do: "expected a boolean"
  defp extract_raw_message(%BadFunctionError{}), do: "expected a function"
  defp extract_raw_message(%BadArityError{}), do: "bad arity"

  defp extract_raw_message(%UndefinedFunctionError{module: mod, function: fun, arity: arity}) do
    "function #{inspect(mod)}.#{fun}/#{arity} is undefined or private"
  end

  # Allowlist: every other exception type (RuntimeError, ArgumentError, custom
  # exceptions, ...) carries free text that can quote ticket or prompt text, so
  # no message is sent for it. The error name and frames are still sent.
  defp extract_raw_message(_), do: nil

  # ---- Stack frame formatting ---------------------------------------------

  defp format_frame({mod, fun, arity_or_args, location}, sensitive)
       when is_atom(mod) and is_atom(fun) do
    arity =
      cond do
        is_integer(arity_or_args) and arity_or_args >= 0 -> arity_or_args
        is_list(arity_or_args) -> length(arity_or_args)
        true -> 0
      end

    mod_str = format_module(mod)
    fun_str = Atom.to_string(fun)

    if safe_identifier?(mod_str) and safe_identifier?(fun_str) do
      loc_str = format_location(location, sensitive)

      if loc_str,
        do: "#{mod_str}.#{fun_str}/#{arity} (#{loc_str})",
        else: "#{mod_str}.#{fun_str}/#{arity}"
    end
  end

  defp format_frame({fun, arity_or_args, location}, sensitive) when is_function(fun) do
    info = Function.info(fun)
    mod = info[:module]
    name = info[:name]

    if is_atom(mod) and is_atom(name) do
      format_frame({mod, name, arity_or_args, location}, sensitive)
    end
  end

  defp format_frame(_, _), do: nil

  defp format_module(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> rest -> rest
      erlang_mod -> ":" <> erlang_mod
    end
  end

  defp format_location(location, sensitive) when is_list(location) do
    file = Keyword.get(location, :file)
    line = Keyword.get(location, :line)

    safe_file =
      case file do
        f when is_list(f) -> f |> List.to_string() |> sanitize_frame_path(sensitive)
        f when is_binary(f) -> sanitize_frame_path(f, sensitive)
        _ -> nil
      end

    cond do
      is_binary(safe_file) and is_integer(line) and line > 0 -> "#{safe_file}:#{line}"
      is_binary(safe_file) -> safe_file
      true -> nil
    end
  end

  defp format_location(_, _), do: nil

  defp safe_identifier?(str) when is_binary(str) do
    byte_size(str) > 0 and byte_size(str) <= 120 and not String.contains?(str, ["\n", "\r", "/"])
  end

  # ---- Safety checks -------------------------------------------------------

  defp redact_extra_patterns(text) do
    Enum.reduce(@extra_secret_patterns, text, fn pattern, acc ->
      Regex.replace(pattern, acc, Redaction.placeholder())
    end)
  end

  defp safe_message?(msg, secrets, sensitive) do
    trimmed = String.trim(msg)
    non_redacted = msg |> String.replace(Redaction.placeholder(), "") |> String.trim()

    String.valid?(msg) and
      trimmed != "" and
      non_redacted != "" and
      byte_size(msg) <= @max_message_bytes and
      not String.match?(msg, ~r/[\x00-\x1f\x7f]/) and
      not contains_any?(msg, secrets) and
      not contains_any?(msg, sensitive) and
      not Enum.any?(@unsafe_patterns, &Regex.match?(&1, msg))
  end

  defp contains_any?(text, needles) do
    Enum.any?(needles, fn needle ->
      is_binary(needle) and byte_size(needle) >= 3 and String.contains?(text, needle)
    end)
  end

  defp collect_secrets(opts) do
    env_secrets =
      for {k, v} <- System.get_env(),
          k =~ ~r/(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|AUTH|COOKIE|DSN|DATABASE_URL)/i,
          is_binary(v) and v != "",
          do: v

    cfg_key =
      case Application.get_env(:wardmast, :crash_reporting, []) |> Keyword.get(:api_key) do
        k when is_binary(k) and k != "" -> [k]
        _ -> []
      end

    explicit = Keyword.get(opts, :secrets, [])
    (explicit ++ env_secrets ++ cfg_key) |> Enum.uniq()
  end

  defp collect_sensitive_strings(opts) do
    explicit = Keyword.get(opts, :sensitive_strings, [])

    env_paths =
      [
        System.get_env("HOME"),
        System.get_env("USER"),
        System.get_env("USERNAME"),
        System.get_env("LOGNAME"),
        safe_path(&Wardmast.Env.data_home/0),
        safe_path(&Paths.worktree_root/0),
        safe_path(&Paths.sessions_root/0),
        safe_path(&Paths.legacy_sessions_root/0),
        safe_path(&Paths.output_log_root/0),
        safe_path(&Paths.explicit_primary_checkout/0),
        hostname()
      ]

    (explicit ++ env_paths ++ workspace_sensitive_strings())
    |> Enum.filter(&(is_binary(&1) and byte_size(String.trim(&1)) >= 3))
    |> Enum.uniq()
  end

  defp safe_path(fun) do
    fun.()
  rescue
    _ -> nil
  end

  defp hostname do
    {:ok, charlist} = :inet.gethostname()
    host = List.to_string(charlist)
    if host in ["localhost", "127.0.0.1"], do: nil, else: host
  end

  defp workspace_sensitive_strings do
    case :ets.whereis(:wardmast_crash_reporting_context) do
      :undefined ->
        []

      tid ->
        case :ets.lookup(tid, :sensitive_strings) do
          [{:sensitive_strings, list}] when is_list(list) -> list
          _ -> []
        end
    end
  end
end
