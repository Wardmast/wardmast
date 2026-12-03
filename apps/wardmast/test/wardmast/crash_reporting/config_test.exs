defmodule Wardmast.CrashReporting.ConfigTest do
  use ExUnit.Case, async: true

  alias Wardmast.CrashReporting.Config

  defp configured?(endpoint) do
    Config.configured?(Config.get(endpoint: endpoint, api_key: "fe-test-key"))
  end

  test "https endpoints are accepted" do
    assert configured?("https://appsignal-endpoint.net/errors")
    assert configured?("https://collector.example.org/errors")
  end

  test "plain http is accepted only for loopback hosts" do
    assert configured?("http://127.0.0.1:4000/errors")
    assert configured?("http://localhost:4000/errors")
    assert configured?("http://[::1]:4000/errors")
    assert configured?("http://127.5.4.3/errors")

    refute configured?("http://appsignal-endpoint.net/errors")
    refute configured?("http://collector.example.org/errors")
    refute configured?("http://10.0.0.5/errors")
    refute configured?("http://127.0.0.1.evil.example/errors")
    refute configured?("http://localhost.evil.example/errors")
  end

  test "non-http schemes and missing hosts are rejected" do
    refute configured?("ftp://appsignal-endpoint.net/errors")
    refute configured?("file:///etc/passwd")
    refute configured?("https:///errors")
  end

  test "a missing api key is never configured" do
    refute Config.configured?(
             Config.get(endpoint: "https://appsignal-endpoint.net/errors", api_key: " ")
           )
  end
end
