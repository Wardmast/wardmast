defmodule Wardmast.Sessions.NamingLegacyTest do
  use ExUnit.Case, async: true

  alias Wardmast.Sessions.Naming

  @id "0197abcd-0000-7000-8000-000000000001"

  test "new sessions get the wardmast-session- unit prefix" do
    assert Naming.unit_prefix() == "wardmast-session-"
    assert Naming.unit_arg(@id) == "wardmast-session-" <> @id
    assert Naming.scope_unit(@id) == "wardmast-session-" <> @id <> ".scope"
  end

  test "the legacy arb-session- prefix is still recognised" do
    assert Naming.legacy_unit_prefixes() == ["arb-session-"]
    assert "wardmast-session-*" in Naming.unit_globs()
    assert "arb-session-*" in Naming.unit_globs()
    assert Naming.session_id_from_unit("arb-session-#{@id}.scope") == @id
    assert Naming.session_id_from_unit("wardmast-session-#{@id}.scope") == @id
    assert Naming.session_id_from_unit("other-#{@id}.scope") == nil
  end

  test "session_unit?/1 matches a cgroup segment under either prefix" do
    assert Naming.session_unit?("arb-session-x.scope")
    assert Naming.session_unit?("wardmast-session-x.scope")
    refute Naming.session_unit?("app-foo.scope")
  end
end
