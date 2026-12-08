defmodule Wardmast.Worker.PermissionsBlock do
  @moduledoc """
  The PERMISSIONS block of a worker's prompt (G14, bd-ld8qde;
  `docs/design/guardrail-profiles.md` §5.2, §5.6): what the ticket's declared
  permissions were projected into (and which declared permissions are actually
  live in this container/run), what was withheld and why, and what to do about
  a `403` or a missing credential.

  Rendered for any **guarded** spawn (`Wardmast.Guardrails.Projection`'s
  `guarded?`), and also when an unguarded spawn's ticket declares permissions
  (or has a `research_read` grant decision), so the worker knows up front which
  declared permissions are live vs inert. An unguarded spawn with no declared
  permissions gets exactly the prompt it always did (`""`). Never carries a
  secret value or the name of a secret.
  """

  alias Wardmast.Guardrails.Config
  alias Wardmast.Guardrails.Permissions, as: Vocabulary
  alias Wardmast.Guardrails.Projection

  @spec render(Projection.t() | nil, keyword()) :: String.t()
  def render(projection, opts \\ [])

  def render(%Projection{guarded?: true} = p, opts) do
    research = Keyword.get(opts, :research_grant)
    remote? = Keyword.get(opts, :remote_node?, false)
    present_env = Keyword.get(opts, :present_env)

    {granted, claims, research_withheld} = merge_research(p.granted, p.claims, research)
    withheld = p.withheld ++ research_withheld
    declared = Keyword.get(opts, :declared, [])

    """

    PERMISSIONS — what is live in this run. Everything not listed here is
    withheld: it is absent from your environment, your mounts and your network,
    not merely forbidden.
    #{declared_line(declared)}#{granted(p, granted, claims, research, remote?, present_env)}#{withheld(withheld)}
    A `403` from the egress proxy, a missing environment variable or a missing
    key means "not granted". Do not try to work around it: no other credential,
    no other host, no tunnel, no copy of a secret from another place. To ask for
    it, call the MCP tool `permission_request` with the `permission` you need
    (`network:<host>[:<port>]`, `tracker_write`, `secrets:<name>`, `prod_read`
    or `prod_ssh`) and a `reason`. It answers "recorded, not granted": the
    request goes to whoever may grant it, your access does not change, and
    asking is not a violation. Then carry on with what you can. If the task
    cannot be done without it, stop and mark the affected acceptance criteria as
    unmet in your completion notes, saying which permission was missing. You
    cannot grant permissions to yourself.
    """
  end

  def render(projection, opts) when is_nil(projection) or projection.guarded? == false do
    declared = Keyword.get(opts, :declared, [])
    research = Keyword.get(opts, :research_grant)

    if declared == [] and not research_active?(research) do
      ""
    else
      render_unguarded(declared, research, opts)
    end
  end

  defp research_active?(%{granted?: true}), do: true
  defp research_active?(%{withheld: w}) when is_binary(w) and w != "", do: true
  defp research_active?(_), do: false

  defp render_unguarded(declared, research, opts) do
    pending = MapSet.new(Keyword.get(opts, :pending, []))
    remote? = Keyword.get(opts, :remote_node?, false)
    block = Keyword.get(opts, :block) || Config.block(Keyword.get(opts, :workspace))

    {live, not_live} = classify_unguarded(declared, pending, research, block)

    live_line =
      if live == [],
        do: "\nLive in this run: none.\n",
        else: "\nLive in this run: #{Enum.join(live, ", ")}\n"

    research_note =
      if "research_read" in live,
        do: research_live_line(remote?) <> "\n",
        else: ""

    """

    PERMISSIONS — which declared permissions are live in this run. Everything not
    listed as live is absent from your environment, your mounts and your network.

    Declared on the ticket: #{if declared == [], do: "none", else: Enum.join(declared, ", ")}#{live_line}#{research_note}#{withheld_unguarded(not_live)}
    If a required permission is not live, do not try to work around it. If the
    task cannot be done without it, stop and mark the affected acceptance criteria
    as unmet in your completion notes, saying which permission was missing. You
    cannot grant permissions to yourself.
    """
  end

  defp classify_unguarded(declared, pending, research, block) do
    {live, not_live} =
      Enum.reduce(declared, {[], []}, fn perm, {live, not_live} ->
        case Vocabulary.parse(perm) do
          {:ok, %{kind: :research_read}} ->
            classify_research(perm, pending, research, block, live, not_live)

          {:ok, %{kind: :network, canonical: c}} ->
            if MapSet.member?(pending, c) or MapSet.member?(pending, perm),
              do: {live, not_live ++ [%{permission: c, reason: "pending: awaiting grant"}]},
              else: {live ++ [Vocabulary.required_form(c)], not_live}

          {:ok, %{kind: kind}} when kind in [:phi_data, :blast] ->
            {live, not_live}

          {:ok, %{canonical: c}} ->
            reason = unguarded_reason(perm, c, pending, block)
            {live, not_live ++ [%{permission: c, reason: reason}]}

          _ ->
            {live, not_live}
        end
      end)

    {Enum.uniq(live) |> Enum.sort(), not_live}
  end

  defp classify_research(perm, pending, research, block, live, not_live) do
    cond do
      research && research.granted? ->
        {live ++ ["research_read"], not_live}

      research && is_binary(research.withheld) ->
        {live, not_live ++ [%{permission: "research_read", reason: research.withheld}]}

      MapSet.member?(pending, perm) ->
        {live, not_live ++ [%{permission: "research_read", reason: "pending: awaiting grant"}]}

      Vocabulary.unbound(["research_read"], block) != [] ->
        {live,
         not_live ++
           [
             %{
               permission: "research_read",
               reason: "no binding for research_read in this workspace"
             }
           ]}

      true ->
        {live,
         not_live ++
           [
             %{
               permission: "research_read",
               reason: "research_read grant was not active for this spawn"
             }
           ]}
    end
  end

  defp unguarded_reason(perm, canonical, pending, block) do
    cond do
      MapSet.member?(pending, canonical) or MapSet.member?(pending, perm) ->
        "pending: awaiting grant"

      Vocabulary.unbound([canonical], block) != [] ->
        Vocabulary.unbound_phrase([Vocabulary.required_form(canonical)])

      true ->
        "guardrails are off (no guardrail subject rules configured), so permission bindings are not projected"
    end
  end

  defp merge_research(granted, claims, %{granted?: true, claims: r_claims}) do
    {Enum.uniq(granted ++ ["research_read"]) |> Enum.sort(), Enum.uniq(claims ++ r_claims), []}
  end

  defp merge_research(granted, claims, %{withheld: reason})
       when is_binary(reason) and reason != "" do
    {granted, claims, [%{permission: "research_read", reason: reason}]}
  end

  defp merge_research(granted, claims, _), do: {granted, claims, []}

  defp declared_line([]), do: ""
  defp declared_line(declared), do: "\nDeclared on the ticket: #{Enum.join(declared, ", ")}"

  defp granted(
         %Projection{role: :reviewer},
         _granted,
         _claims,
         _research,
         _remote?,
         _present_env
       ),
       do: "\nYou are a reviewer: reviewers hold no action permissions.\n"

  defp granted(%Projection{hosts: [], env: []}, [], [], _research, _remote?, _present_env),
    do: "\nGranted (live in this run): none.\n"

  defp granted(%Projection{} = p, granted, claims, research, remote?, present_env) do
    lines =
      [
        list("Granted (live in this run)", granted),
        env_lines(p.env, present_env),
        list("Hosts reachable through the egress proxy (host:port)", p.hosts),
        list(
          "Local ports forwarded to fixed services",
          Enum.map(p.tunnels, fn {local, _host, _port} -> "127.0.0.1:#{local}" end)
        ),
        ssh(p.ssh),
        list("MCP claims", claims),
        if(research && research.granted?, do: research_live_line(remote?), else: "")
      ]
      |> List.flatten()
      |> Enum.reject(&(&1 == ""))

    "\n" <> Enum.join(lines, "\n") <> "\n"
  end

  defp env_lines([], _present_env), do: []

  defp env_lines(env, nil) do
    [
      list(
        "Environment variables granted (set only if the workspace holds the secret)",
        Enum.map(env, &elem(&1, 0))
      )
    ]
  end

  defp env_lines(env, present_env) do
    names = Enum.map(env, &elem(&1, 0))
    present_set = MapSet.new(present_env)
    {live, missing} = Enum.split_with(names, &MapSet.member?(present_set, &1))

    [
      list("Environment variables live in container", live),
      list("Environment variables missing from workspace secrets (not set)", missing)
    ]
  end

  defp research_live_line(true) do
    "Research access: research_read is live via the Wardmast API (ARB_TOKEN / MCP); " <>
      "no local transcript snapshot is mounted on a remote/cluster node."
  end

  defp research_live_line(false) do
    "Research access: research_read is live via the Wardmast API (ARB_TOKEN / MCP) and " <>
      "$ARBITER_TRANSCRIPTS_DIR when container-mounted."
  end

  defp withheld([]), do: ""

  defp withheld(withheld) do
    "\nDeclared on the ticket but withheld:\n" <>
      Enum.map_join(withheld, "\n", fn %{permission: perm, reason: reason} ->
        "  - #{perm}: #{reason}"
      end) <> "\n"
  end

  defp withheld_unguarded([]), do: ""

  defp withheld_unguarded(not_live) do
    "\nDeclared on the ticket but not live:\n" <>
      Enum.map_join(not_live, "\n", fn %{permission: perm, reason: reason} ->
        "  - #{perm}: #{reason}"
      end) <> "\n"
  end

  defp list(_label, []), do: ""
  defp list(label, items), do: "#{label}: #{Enum.join(items, ", ")}"

  defp ssh(nil), do: ""

  defp ssh(%{hosts: hosts}) do
    "SSH: an agent holding the one key you were granted is at $SSH_AUTH_SOCK; " <>
      "it reaches #{Enum.join(hosts, ", ")} only. You can use the key, not read it."
  end
end
