defmodule WardmastWeb.SessionReadiness do
  @moduledoc """
  The first-run readiness checklist (bd-c18nyt): `Wardmast.Sessions.Readiness`
  rendered as a pass/warn/fail list with the fix under each item that is not a
  pass, and — below it — why a provider is missing from the launch form.

  Shared by `/sessions` (`WardmastWeb.SessionIndexLive`) and the session dock's
  roster (`WardmastWeb.SessionDockLive`) so the two say the same thing. Element
  ids derive from the `id` attr: `<id>` (`data-ready`), `<id>-item-<item>`
  (`data-status`), `<id>-fix-<item>`, `<id>-hidden` / `<id>-hidden-<provider>`
  and `<id>-recheck`.
  """
  use Phoenix.Component

  import WardmastWeb.CoreComponents.Core, only: [icon: 1]

  attr :id, :string, required: true
  attr :report, :map, required: true, doc: "a `Wardmast.Sessions.Readiness.report/1` result"
  attr :compact, :boolean, default: false, doc: "tighter type and padding, for the dock"

  @doc "The checklist. The caller decides whether to show it (see `show?/1`)."
  def panel(assigns) do
    ~H"""
    <section
      id={@id}
      data-ready={to_string(@report.ready?)}
      class={[
        "rounded-[var(--radius-field)] border border-solid border-[var(--border-default)]",
        "bg-[var(--surface-card)] text-left",
        if(@compact, do: "m-2 px-2.5 py-2 text-[12px]", else: "px-4 py-3 text-[13px]")
      ]}
    >
      <div class="flex items-center justify-between gap-3">
        <h3 class="font-medium text-[var(--text-primary)]">
          {if @report.ready?, do: "Ready to launch", else: "Not ready to launch yet"}
        </h3>
        <button
          type="button"
          id={"#{@id}-recheck"}
          phx-click="recheck_readiness"
          class={[
            "shrink-0 px-2 h-[24px] rounded-[var(--radius-field)] cursor-pointer",
            "border border-solid border-[var(--border-default)] bg-[var(--surface-chrome)]",
            "text-[11px] text-[var(--text-secondary)] hover:text-[var(--text-primary)] transition-colors"
          ]}
        >
          Re-check
        </button>
      </div>

      <ul class="mt-2 flex flex-col gap-1.5">
        <li
          :for={item <- @report.items}
          id={"#{@id}-item-#{item.id}"}
          data-status={item.status}
          class="flex items-start gap-2"
        >
          <.icon
            name={status_icon(item.status)}
            size={14}
            color={status_color(item.status)}
            class="mt-0.5 shrink-0"
          />
          <div class="min-w-0">
            <p class="text-[var(--text-primary)]">
              {item.label}
              <span class="sr-only">: {status_word(item.status)}</span>
            </p>
            <p class="text-[var(--text-secondary)] break-words">{item.detail}</p>
            <p
              :if={item.fix}
              id={"#{@id}-fix-#{item.id}"}
              class="mt-0.5 text-[var(--text-label)] break-words"
            >
              Fix: {item.fix}
            </p>
          </div>
        </li>
      </ul>

      <div :if={@report.hidden_providers != []} id={"#{@id}-hidden"} class="mt-3">
        <p class="text-[var(--text-secondary)]">
          Left out of the launch form:
        </p>
        <ul class="mt-1 flex flex-col gap-1">
          <li
            :for={hidden <- @report.hidden_providers}
            id={"#{@id}-hidden-#{hidden.provider}"}
            class="text-[var(--text-label)] break-words"
          >
            <span class="text-[var(--arb-attention)]">{hidden.reason}.</span>
            {hidden.fix}
          </li>
        </ul>
      </div>
    </section>
    """
  end

  @doc """
  Whether to show the panel above a non-empty list: only for something that
  blocks a launch. An empty list always shows it (the caller's call).
  """
  @spec blocked?(map() | nil) :: boolean()
  def blocked?(%{ready?: ready?}), do: not ready?
  def blocked?(_), do: false

  defp status_icon(:pass), do: "hero-check-circle"
  defp status_icon(:warn), do: "hero-exclamation-triangle"
  defp status_icon(:fail), do: "hero-x-circle"

  defp status_color(:pass), do: "var(--arb-live)"
  defp status_color(:warn), do: "var(--arb-attention)"
  defp status_color(:fail), do: "var(--arb-fail)"

  defp status_word(:pass), do: "pass"
  defp status_word(:warn), do: "warning"
  defp status_word(:fail), do: "fail"
end
