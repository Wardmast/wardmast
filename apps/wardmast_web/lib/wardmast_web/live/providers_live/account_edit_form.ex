defmodule WardmastWeb.ProvidersLive.AccountEditForm do
  @moduledoc """
  The per-account Edit form on `/providers` (bd-8vkqd3): `label`, `plan`,
  `enabled`, the concurrency cap and every settable `quota_config` key.

  The fields and their validation come from the account field registry,
  `Wardmast.Accounts.Fields` (bd-1kr3qf), the same one `PATCH /api/accounts/:ref`
  and `arb account set` use. `parse/1` validates the whole submission before
  anything is written, so a bad threshold can never leave the label saved and
  the policy not; `save/2` then hands the lot to `Accounts.edit_account/2`,
  which writes it as one update — the form re-implements none of the
  validation and cannot half-apply an edit.

  A blank policy field clears its key (the account then falls back to the
  built-in default); it is never written as an empty string.

  The form carries no credential material: it is built from the account row
  alone, never from `ProviderCredential`. Credentials stay on the rotate /
  login flows.
  """
  use Phoenix.Component

  alias Wardmast.Accounts
  alias Wardmast.Accounts.{Endpoint, Fields, ProviderAccount}
  alias Wardmast.Quota.Gate
  alias Wardmast.Tasks.Workspace
  alias WardmastWeb.CoreComponents.Core
  alias WardmastWeb.CoreComponents.Forms

  @quota_keys Fields.quota_keys()
  @endpoint_keys ~w(endpoint_kind endpoint_base_url endpoint_region endpoint_project_id endpoint_model_map endpoint_credential_ref endpoint_credential_env_var)

  @field_names %{
    "max_concurrent" => "concurrency cap",
    "label" => "label",
    "plan" => "plan",
    "enabled" => "status",
    "endpoint_kind" => "endpoint kind",
    "endpoint_base_url" => "endpoint base URL",
    "endpoint_region" => "endpoint region",
    "endpoint_project_id" => "endpoint project ID",
    "endpoint_model_map" => "endpoint model map",
    "endpoint_credential_ref" => "endpoint credential ref",
    "endpoint_credential_env_var" => "endpoint credential env var"
  }

  @endpoint_kind_options [
    {"Default (anthropic_api)", "anthropic_api"},
    {"Custom base URL (ANTHROPIC_BASE_URL)", "custom_base_url"},
    {"AWS Bedrock (CLAUDE_CODE_USE_BEDROCK)", "bedrock"},
    {"Google Vertex AI (CLAUDE_CODE_USE_VERTEX)", "vertex"}
  ]

  @doc "The form params an account opens with."
  @spec params(ProviderAccount.t()) :: map()
  def params(%ProviderAccount{} = account) do
    quota = account.quota_config || %{}

    base =
      %{
        "label" => account.label || "",
        "plan" => account.plan || "",
        "enabled" => to_string(account.enabled),
        "max_concurrent" =>
          if(account.max_concurrent, do: to_string(account.max_concurrent), else: "")
      }
      |> Map.merge(Map.new(@quota_keys, &{&1, display(Map.get(quota, &1))}))

    if account.provider == :claude,
      do: Map.merge(base, endpoint_params(account.endpoint_config || %{})),
      else: base
  end

  defp endpoint_params(ep) do
    %{
      "endpoint_kind" => Map.get(ep, "kind") || "anthropic_api",
      "endpoint_base_url" => Map.get(ep, "base_url") || "",
      "endpoint_region" => Map.get(ep, "region") || "",
      "endpoint_project_id" => Map.get(ep, "project_id") || "",
      "endpoint_model_map" => display(Map.get(ep, "model_map")),
      "endpoint_credential_ref" => Map.get(ep, "credential_ref") || "",
      "endpoint_credential_env_var" => Map.get(ep, "credential_env_var") || ""
    }
  end

  defp display(nil), do: ""

  # `5h=18000, 7d=604800`: the table as the operator types it back.
  defp display(%{} = windows) do
    windows
    |> Enum.sort()
    |> Enum.map_join(", ", fn {label, seconds} -> "#{label}=#{seconds}" end)
  end

  defp display(value), do: to_string(value)

  @doc """
  Validate a submission. `{:ok, edit}` is ready for `save/2`; `{:error,
  errors}` is a map of field name => message, each message naming its field.
  """
  @spec parse(map()) :: {:ok, map()} | {:error, %{optional(String.t()) => String.t()}}
  def parse(params) do
    attrs = Map.take(params, ["label", "plan", "enabled"])
    quota = Map.new(@quota_keys, &{&1, blank_to_nil(Map.get(params, &1))})

    {quota, window_errors} = parse_windows(quota)
    {endpoint, endpoint_errors} = parse_endpoint(params)

    errors =
      window_errors
      |> Map.merge(endpoint_errors)
      |> check_attrs(attrs)
      |> check_cap(Map.get(params, "max_concurrent"))
      |> check_quota(quota)

    case errors do
      errors when map_size(errors) == 0 ->
        {:ok,
         %{
           attrs: attrs,
           max_concurrent: elem(cap(params["max_concurrent"]), 1),
           quota: quota,
           endpoint: endpoint
         }}

      errors ->
        {:error, errors}
    end
  end

  defp parse_endpoint(params) do
    if Enum.any?(@endpoint_keys, &Map.has_key?(params, &1)) do
      {model_map, map_errors} =
        parse_key_val_pairs(
          blank_to_nil(params["endpoint_model_map"]),
          "endpoint_model_map",
          "Model overrides are alias=model_id pairs, e.g. sonnet=us-gov.anthropic.claude-sonnet-4-6-v1:0."
        )

      patch = %{
        "kind" => blank_to_nil(params["endpoint_kind"]) || "anthropic_api",
        "base_url" => blank_to_nil(params["endpoint_base_url"]),
        "region" => blank_to_nil(params["endpoint_region"]),
        "project_id" => blank_to_nil(params["endpoint_project_id"]),
        "model_map" => model_map,
        "credential_ref" => blank_to_nil(params["endpoint_credential_ref"]),
        "credential_env_var" => blank_to_nil(params["endpoint_credential_env_var"])
      }

      if map_size(map_errors) > 0 do
        {patch, map_errors}
      else
        non_nil = Map.reject(patch, fn {_k, v} -> is_nil(v) end)

        case Endpoint.validate_config(non_nil, :set) do
          {:ok, _} ->
            {patch, %{}}

          {:error, {:invalid_endpoint_config, msg}} ->
            {patch, %{endpoint_error_field(msg) => msg}}
        end
      end
    else
      {nil, %{}}
    end
  end

  defp endpoint_error_field(msg) do
    cond do
      String.contains?(msg, "base_url") -> "endpoint_base_url"
      String.contains?(msg, "region") -> "endpoint_region"
      String.contains?(msg, "project_id") -> "endpoint_project_id"
      String.contains?(msg, "credential_ref") -> "endpoint_credential_ref"
      String.contains?(msg, "credential_env_var") -> "endpoint_credential_env_var"
      String.contains?(msg, "model_map") -> "endpoint_model_map"
      true -> "endpoint_kind"
    end
  end

  defp parse_key_val_pairs(nil, _field, _msg), do: {nil, %{}}

  defp parse_key_val_pairs(text, field, err_msg) do
    pairs = text |> String.split([",", "\n"], trim: true) |> Enum.map(&String.trim/1)

    parsed =
      Enum.map(pairs, fn pair ->
        case String.split(pair, "=", parts: 2) do
          [k, v] -> {String.trim(k), String.trim(v)}
          _ -> :error
        end
      end)

    if :error in parsed do
      {nil, %{field => err_msg}}
    else
      {Map.new(parsed), %{}}
    end
  end

  # `window_seconds` is typed as `label=seconds` pairs; turn the text into the
  # table `Fields` validates, or name the field when a pair does not parse.
  defp parse_windows(%{"window_seconds" => nil} = quota), do: {quota, %{}}

  defp parse_windows(%{"window_seconds" => text} = quota) do
    pairs = text |> String.split([",", "\n"], trim: true) |> Enum.map(&String.trim/1)

    parsed =
      Enum.map(pairs, fn pair ->
        case String.split(pair, "=", parts: 2) do
          [label, seconds] -> {String.trim(label), String.trim(seconds)}
          _ -> :error
        end
      end)

    if :error in parsed do
      {Map.put(quota, "window_seconds", nil),
       %{"window_seconds" => "Window lengths are label=seconds pairs, e.g. 5h=18000, 7d=604800."}}
    else
      {Map.put(quota, "window_seconds", Map.new(parsed)), %{}}
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp check_attrs(errors, attrs) do
    case Accounts.validate_account_attrs(attrs) do
      {:ok, _changes} -> errors
      {:error, {:invalid_account, message}} -> Map.put(errors, "enabled", message)
    end
  end

  defp check_cap(errors, raw) do
    case cap(raw) do
      {:ok, _cap} ->
        errors

      :error ->
        Map.put(
          errors,
          "max_concurrent",
          "The concurrency cap must be a whole number, 0 or more."
        )
    end
  end

  defp cap(raw) do
    case Fields.cast(%{"max_concurrent" => raw}, :update) do
      {:ok, %{max_concurrent: cap}} -> {:ok, cap}
      {:error, _} -> :error
    end
  end

  # One validation pass per field so each error lands on its own input. The
  # message is `Gate`'s own, which already names the key and the valid range.
  defp check_quota(errors, quota) do
    Enum.reduce(quota, errors, fn
      {_key, nil}, acc ->
        acc

      {key, value}, acc ->
        case Fields.validate_quota_config(%{key => value}) do
          {:ok, _} -> acc
          {:error, {:invalid_quota_config, message}} -> Map.put(acc, key, message)
        end
    end)
  end

  @doc """
  Write a parsed edit. Returns `{:ok, account}` or `{:error, message}`.
  """
  @spec save(String.t(), map()) :: {:ok, ProviderAccount.t()} | {:error, String.t()}
  def save(account_id, %{attrs: attrs, max_concurrent: cap, quota: quota} = parsed) do
    edit =
      attrs
      |> Map.put("max_concurrent", cap)
      |> Map.put("quota_config", quota)
      |> then(fn map ->
        if parsed[:endpoint], do: Map.put(map, "endpoint_config", parsed[:endpoint]), else: map
      end)

    case Accounts.edit_account(account_id, edit) do
      {:ok, account} -> {:ok, account}
      {:error, error} -> {:error, describe(error)}
    end
  end

  defp describe({:invalid_account, message}), do: message
  defp describe({:invalid_quota_config, message}), do: message
  defp describe({:invalid_endpoint_config, message}), do: message
  defp describe(:not_found), do: "This account no longer exists. Reload the page."

  defp describe(%Ash.Error.Invalid{errors: errors}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  defp describe(error) when is_exception(error), do: Exception.message(error)
  defp describe(other), do: "Could not save: #{inspect(other)}"

  @doc "The fields an error map names, in form order, for the summary line."
  @spec error_fields(map()) :: [String.t()]
  def error_fields(errors) do
    order = ~w(label plan enabled max_concurrent) ++ @quota_keys ++ @endpoint_keys
    Enum.filter(order, &Map.has_key?(errors, &1))
  end

  @doc """
  The effective ceiling per attached workspace that sets its own quota
  policy: the gate's `min(account, workspace)`, with the binding side named.
  Computed from the *saved* account.
  """
  @spec effective(ProviderAccount.t(), [map()]) :: [map()]
  def effective(account, links) do
    for link <- links, quota = link[:workspace_quota], quota != %{} do
      policy = {account, %Workspace{config: %{"quota" => quota}}}

      %{
        workspace_id: link.workspace_id,
        workspace_name: link.workspace_name,
        short: effective_threshold(policy, :throttle_threshold),
        long: effective_threshold(policy, :weekly_threshold),
        exempt: exempt(policy, quota)
      }
    end
  end

  defp effective_threshold(policy, key) do
    %{
      value: policy |> Gate.effective_threshold(key) |> Float.round(2),
      side: Gate.binding_side(policy, key)
    }
  end

  defp exempt(policy, %{"pace_exempt_priority" => _}), do: Gate.pace_exempt_priority(policy)
  defp exempt(_policy, _quota), do: :unset

  defp side_text(:account), do: "account"
  defp side_text(:workspace), do: "workspace"
  defp side_text(:default), do: "built-in default"

  defp exempt_text(:unset), do: nil
  defp exempt_text(nil), do: "pace exemption off"
  defp exempt_text(0), do: "pace exemption: P0 only"
  defp exempt_text(n), do: "pace exemption: P0 to P#{n}"

  @mode_options [
    {"Default (flat)", ""},
    {"Flat — a fixed ceiling", "flat"},
    {"Paced — tracks the window", "paced"}
  ]
  @curve_options [
    {"Default (plateau)", ""},
    {"Plateau — max(floor, elapsed)", "plateau"},
    {"Ramp — floor to 100% at the reset", "ramp"}
  ]
  @burn_mode_options [
    {"Default (shadow)", ""},
    {"Shadow — measure and report only", "shadow"},
    {"Enforce — hold dispatch at the cap", "enforce"}
  ]
  @policy_options [
    {"Default (ignore)", ""},
    {"Ignore — a weekly warning does not hold", "ignore"},
    {"Hold — a weekly warning holds dispatch", "hold"}
  ]
  @spend_window_options [
    {"Default (week)", ""},
    {"Day — from 00:00 UTC", "day"},
    {"Week — from Monday 00:00 UTC", "week"},
    {"Month — from the 1st, 00:00 UTC", "month"}
  ]
  @spend_mode_options [
    {"Default (flat)", ""},
    {"Flat — the whole cap, any time", "flat"},
    {"Paced — cap × elapsed fraction", "paced"}
  ]
  @spend_metered_options [
    {"Default (metered with an API key)", ""},
    {"Metered — costs are real spend", "true"},
    {"Not metered — costs are notional", "false"}
  ]
  @status_options [{"Enabled", "true"}, {"Parked — kept, but never routed to", "false"}]
  @priority_options [
    {"Off — nothing is exempt", ""},
    {"P0 only", "0"},
    {"P0 to P1", "1"},
    {"P0 to P2", "2"},
    {"P0 to P3", "3"},
    {"P0 to P4", "4"}
  ]

  attr :row, :map, required: true, doc: "the `Overview` row of the account being edited"
  attr :form, :any, required: true
  attr :errors, :map, default: %{}
  attr :save_error, :string, default: nil

  def edit_form(assigns) do
    assigns =
      assigns
      |> assign(:account, assigns.row.account)
      |> assign(:effective, effective(assigns.row.account, assigns.row.workspaces))
      |> assign(:fields, error_fields(assigns.errors))

    ~H"""
    <.form
      for={@form}
      id={"edit-form-#{@account.id}"}
      phx-submit="save_edit"
      class="px-[18px] py-4 border-b border-[var(--border-default)] bg-[var(--arb-panel-alt)] flex flex-col gap-4"
    >
      <input type="hidden" name="account_id" value={@account.id} />

      <fieldset class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3">
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Account
        </legend>
        <.field
          form={@form}
          id={@account.id}
          key="label"
          label="Label"
          errors={@errors}
          placeholder="Work Max plan"
        />
        <.field
          form={@form}
          id={@account.id}
          key="plan"
          label="Plan"
          errors={@errors}
          placeholder="max_20x"
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="enabled"
          label="Status"
          options={status_options()}
          errors={@errors}
        />
        <.field
          form={@form}
          id={@account.id}
          key="max_concurrent"
          label="Concurrency cap"
          hint="blank = no cap"
          type="number"
          min="0"
          errors={@errors}
          placeholder="no cap"
        />
      </fieldset>

      <fieldset class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3">
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Quota ceilings
        </legend>
        <p
          id={"edit-form-#{@account.id}-floor-help"}
          class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]"
        >
          These values are a floor. Each attached workspace can only tighten them: the gate uses the lower of the account's and the workspace's value, so a workspace never loosens what is set here. Leave a field blank to unset it and use the built-in default.
        </p>
        <.select_field
          form={@form}
          id={@account.id}
          key="threshold_mode"
          label="Threshold mode"
          hint="threshold_mode"
          options={mode_options()}
          errors={@errors}
        />
        <.field
          form={@form}
          id={@account.id}
          key="throttle_threshold"
          label="5-hour ceiling"
          hint="throttle_threshold"
          errors={@errors}
          placeholder="0.90"
          inputmode="decimal"
        />
        <.field
          form={@form}
          id={@account.id}
          key="weekly_threshold"
          label="7-day ceiling"
          hint="weekly_threshold"
          errors={@errors}
          placeholder="0.90"
          inputmode="decimal"
        />
        <.field
          form={@form}
          id={@account.id}
          key="paced_floor"
          label="5-hour paced floor"
          hint="paced_floor"
          errors={@errors}
          placeholder="0.35"
          inputmode="decimal"
        />
        <.field
          form={@form}
          id={@account.id}
          key="weekly_paced_floor"
          label="7-day paced floor"
          hint="weekly_paced_floor"
          errors={@errors}
          placeholder="0.20"
          inputmode="decimal"
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="pace_curve"
          label="Pace curve"
          hint="pace_curve"
          options={curve_options()}
          errors={@errors}
        />
        <p class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]">
          Ceilings are fractions above 0 and up to 1 (0.9 = 90% of the window). The 7-day ceiling applies in flat mode; the paced floors apply in paced mode, where the ceiling rises with the window's elapsed time. The pace curve picks how: plateau holds at the floor until elapsed time overtakes it; ramp climbs in a straight line from the floor to 100% at the reset.
        </p>
        <p
          :for={e <- @effective}
          id={"edit-form-#{@account.id}-effective-#{e.workspace_id}"}
          class="m-0 sm:col-span-2 lg:col-span-4 text-[12px] text-[var(--arb-text-body)] font-[family-name:var(--font-mono)]"
        >
          With {e.workspace_name}: 5-hour {e.short.value} ({side_text(e.short.side)}) · 7-day {e.long.value} ({side_text(
            e.long.side
          )}){if text = exempt_text(e.exempt), do: " · " <> text}
          <span class="text-[var(--arb-text-muted)]">
            — saved values; the lower of the two applies
          </span>
        </p>
      </fieldset>

      <fieldset class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3">
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Daily burn governor
        </legend>
        <.field
          form={@form}
          id={@account.id}
          key="daily_burn_cap"
          label="24-hour burn cap"
          hint="daily_burn_cap"
          errors={@errors}
          placeholder="off"
          inputmode="decimal"
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="daily_burn_cap_mode"
          label="Cap mode"
          hint="daily_burn_cap_mode"
          options={burn_mode_options()}
          errors={@errors}
        />
        <p class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]">
          Optional brake on bursts: the most of the 7-day window (a fraction above 0 and up to 1) that may be used in any rolling 24 hours. Blank is off. In shadow mode it only measures and reports what it would have held; enforce holds dispatch at the cap and shrinks the seat budget to fit it. Exempt priorities are never held. A workspace can only tighten it.
        </p>
      </fieldset>

      <fieldset class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3">
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Provider windows
        </legend>
        <.select_field
          form={@form}
          id={@account.id}
          key="weekly_warning_policy"
          label="Weekly warning"
          hint="weekly_warning_policy"
          options={policy_options()}
          errors={@errors}
        />
        <.field
          form={@form}
          id={@account.id}
          key="window_seconds"
          label="Window lengths"
          hint="window_seconds"
          errors={@errors}
          placeholder="5h=18000, 7d=604800"
        />
        <p class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]">
          "Hold" stops new dispatches while the provider shows a weekly warning; the default ignores it. Window lengths override how long a quota window is (label=seconds, comma-separated) for plans the built-in table does not know; blank uses the built-in lengths.
        </p>
      </fieldset>

      <fieldset class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3">
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Pace exemption
        </legend>
        <p class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]">
          Lets urgent tickets run past the paced line, up to the caps below (never past the flat ceiling). Off until you pick a priority. A workspace can narrow this, never grant it.
        </p>
        <.select_field
          form={@form}
          id={@account.id}
          key="pace_exempt_priority"
          label="Exempt priorities"
          hint="pace_exempt_priority"
          options={priority_options()}
          errors={@errors}
        />
        <.field
          form={@form}
          id={@account.id}
          key="pace_exempt_threshold"
          label="5-hour exempt cap"
          hint="pace_exempt_threshold"
          errors={@errors}
          placeholder="flat ceiling"
          inputmode="decimal"
        />
        <.field
          form={@form}
          id={@account.id}
          key="weekly_pace_exempt_threshold"
          label="7-day exempt cap"
          hint="weekly_pace_exempt_threshold"
          errors={@errors}
          placeholder="flat ceiling"
          inputmode="decimal"
        />
      </fieldset>

      <fieldset
        id={"edit-form-#{@account.id}-spend-cap"}
        class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3"
      >
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Dollar spend cap
        </legend>
        <p class="m-0 sm:col-span-2 lg:col-span-4 max-w-3xl text-[12px] text-[var(--arb-text-muted)]">
          Holds new dispatches once metered spend in the window reaches the cap. Tickets already started finish. Only real metered spend counts: subscription and free-tier costs are notional and never count. Windows are fixed UTC: day from 00:00, week from Monday 00:00, month from the 1st. Blank cap = no cap.
        </p>
        <.field
          form={@form}
          id={@account.id}
          key="spend_cap"
          label="Cap (USD)"
          hint="spend_cap"
          errors={@errors}
          placeholder="20"
          inputmode="decimal"
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="spend_window"
          label="Window"
          hint="spend_window"
          options={spend_window_options()}
          errors={@errors}
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="spend_mode"
          label="Mode"
          hint="spend_mode"
          options={spend_mode_options()}
          errors={@errors}
        />
        <.select_field
          form={@form}
          id={@account.id}
          key="spend_metered"
          label="Metered"
          hint="spend_metered"
          options={spend_metered_options()}
          errors={@errors}
        />
      </fieldset>

      <fieldset
        :if={@account.provider == :claude}
        class="m-0 p-0 border-0 grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 items-end gap-3"
      >
        <legend class="mb-2 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Model endpoint
        </legend>
        <.select_field
          form={@form}
          id={@account.id}
          key="endpoint_kind"
          label="Endpoint kind"
          hint="kind"
          options={endpoint_kind_options()}
          errors={@errors}
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_base_url"
          label="Base URL"
          hint="custom / gateway"
          errors={@errors}
          placeholder="https://gw.corp.internal"
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_region"
          label="Region"
          hint="bedrock / vertex"
          errors={@errors}
          placeholder="us-gov-west-1"
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_project_id"
          label="Project ID"
          hint="vertex"
          errors={@errors}
          placeholder="gcp-project-id"
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_credential_ref"
          label="Credential pointer"
          hint="env: / secret: / aws-sm: / file:"
          errors={@errors}
          placeholder="env:ANTHROPIC_API_KEY"
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_credential_env_var"
          label="Credential env var"
          hint="optional override"
          errors={@errors}
          placeholder="AWS_BEARER_TOKEN_BEDROCK"
        />
        <.field
          form={@form}
          id={@account.id}
          key="endpoint_model_map"
          label="Model map"
          hint="alias=model_id pairs"
          errors={@errors}
          placeholder="sonnet=anthropic.claude-sonnet-4-6"
        />
      </fieldset>

      <p
        :if={@account.provider == :grok}
        id={"edit-form-#{@account.id}-grok-note"}
        class="m-0 max-w-3xl text-[12px] text-[var(--arb-text-muted)]"
      >
        Whether Grok receives any work is set per workspace, with "Route D1 tickets to Grok" in its Providers settings. Nothing here changes that.
      </p>

      <p
        :if={@fields != [] or @save_error}
        id={"edit-form-#{@account.id}-error"}
        role="alert"
        class="m-0 text-[12px] text-[var(--arb-fail-text)]"
      >
        <%= if @fields != [] do %>
          Nothing was saved. Fix {Enum.map_join(@fields, ", ", &field_name/1)} and save again.
        <% else %>
          {@save_error}
        <% end %>
      </p>

      <div class="flex gap-2">
        <Core.button id={"edit-form-#{@account.id}-save"} type="submit" variant="primary" size="sm">
          Save changes
        </Core.button>
        <Core.button
          id={"edit-form-#{@account.id}-cancel"}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="cancel_edit"
        >
          Cancel
        </Core.button>
      </div>
    </.form>
    """
  end

  defp field_name(key), do: Map.get(@field_names, key, key)
  defp status_options, do: @status_options
  defp mode_options, do: @mode_options
  defp curve_options, do: @curve_options
  defp burn_mode_options, do: @burn_mode_options
  defp policy_options, do: @policy_options
  defp priority_options, do: @priority_options
  defp spend_window_options, do: @spend_window_options
  defp spend_mode_options, do: @spend_mode_options
  defp spend_metered_options, do: @spend_metered_options
  defp endpoint_kind_options, do: @endpoint_kind_options

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :errors, :map, default: %{}
  attr :rest, :global, include: ~w(type min placeholder inputmode)

  defp field(assigns) do
    ~H"""
    <Forms.input
      id={"edit-#{@id}-#{@key}"}
      name={"edit[#{@key}]"}
      value={@form.params[@key]}
      label={@label}
      hint={@hint}
      error={@errors[@key]}
      aria-invalid={if @errors[@key], do: "true"}
      {@rest}
    />
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :options, :list, required: true
  attr :errors, :map, default: %{}

  defp select_field(assigns) do
    ~H"""
    <Forms.select
      id={"edit-#{@id}-#{@key}"}
      name={"edit[#{@key}]"}
      value={@form.params[@key]}
      label={if @hint, do: "#{@label} — #{@hint}", else: @label}
      options={@options}
      error={@errors[@key]}
    />
    """
  end
end
