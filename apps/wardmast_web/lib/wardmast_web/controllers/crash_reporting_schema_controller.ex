defmodule WardmastWeb.CrashReportingSchemaController do
  @moduledoc """
  Renders the published crash reporting schema (`docs/crash-reporting-schema.md`)
  at `/settings/crash-reporting/schema` so the opt-in screen can link to it
  even offline inside the desktop shell.
  """

  use WardmastWeb, :controller

  alias Wardmast.CrashReporting

  def show(conn, _params) do
    render(conn, :show,
      page_title: "Crash Reporting Schema (v#{CrashReporting.schema_version()})",
      version: CrashReporting.schema_version(),
      markdown: CrashReporting.schema_markdown(),
      example_json: Jason.encode!(CrashReporting.example_report(), pretty: true)
    )
  end
end
