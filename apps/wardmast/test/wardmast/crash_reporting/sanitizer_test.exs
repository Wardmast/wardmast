defmodule Wardmast.CrashReporting.SanitizerTest do
  use ExUnit.Case, async: true

  alias Wardmast.CrashReporting.Payload
  alias Wardmast.CrashReporting.Sanitizer
  alias Wardmast.CrashReporting.Schema

  defmodule FreeTextError do
    defexception [:message]
  end

  @repo_root Path.expand("../../../../..", __DIR__)
  @schema_doc Path.join(@repo_root, "docs/crash-reporting-schema.md")

  describe "published schema conformance" do
    test "docs/crash-reporting-schema.md parses cleanly with version 1" do
      doc = File.read!(@schema_doc)

      assert [_, json_str] =
               Regex.run(
                 ~r/<!-- schema:v1:begin -->\s*```json\s*(.*?)\s*```\s*<!-- schema:v1:end -->/s,
                 doc
               )

      spec = Jason.decode!(json_str)

      assert spec["version"] == "1"
      assert Schema.version() == "1"
      assert Schema.spec() == spec
    end

    test "Payload.build/2 and Payload.example/1 match the published schema fields" do
      spec = Schema.spec()
      top_allowed = MapSet.new(spec["top_level"]["required"] ++ spec["top_level"]["optional"])
      err_allowed = MapSet.new(spec["error"]["required"] ++ spec["error"]["optional"])
      tag_allowed = MapSet.new(spec["tags"]["required"] ++ spec["tags"]["optional"])

      example = Payload.example(install_id: "00000000-0000-4000-8000-000000000001")

      assert MapSet.new(Map.keys(example)) == MapSet.new(spec["top_level"]["required"])
      assert MapSet.subset?(MapSet.new(Map.keys(example)), top_allowed)

      err_keys = MapSet.new(Map.keys(example["error"]))
      assert MapSet.subset?(MapSet.new(spec["error"]["required"]), err_keys)
      assert MapSet.subset?(err_keys, err_allowed)

      tag_keys = MapSet.new(Map.keys(example["tags"]))
      assert tag_keys == MapSet.new(spec["tags"]["required"])
      assert MapSet.subset?(tag_keys, tag_allowed)
      assert Enum.all?(example["tags"], fn {k, v} -> is_binary(k) and is_binary(v) end)

      assert :ok = Schema.validate_payload(example)
    end
  end

  describe "sanitize_stacktrace/2" do
    test "strips args down to integer arity and removes user home and repo paths" do
      stacktrace = [
        {Wardmast.Worker, :run,
         [
           "ghp_1234567890abcdefghijklmnopqrstuvwxyz",
           "/home/alice/dev/secret-repo/worktree-1",
           %{prompt: "You are an autonomous agent", ticket: "Fix billing bug"}
         ],
         [file: ~c"/home/alice/dev/secret-repo/apps/wardmast/lib/wardmast/worker.ex", line: 42]},
        {MyMod, :helper, 2, [file: ~c"/Users/bob/Projects/private-corp/custom_mod.ex", line: 99]},
        {:gen_server, :loop, 7, [file: ~c"gen_server.erl", line: 1000]}
      ]

      frames = Sanitizer.sanitize_stacktrace(stacktrace)

      assert frames == [
               "Wardmast.Worker.run/3 (apps/wardmast/lib/wardmast/worker.ex:42)",
               "MyMod.helper/2 (custom_mod.ex:99)",
               ":gen_server.loop/7 (gen_server.erl:1000)"
             ]

      joined = Enum.join(frames, "\n")
      refute joined =~ "ghp_"
      refute joined =~ "/home/alice"
      refute joined =~ "/Users/bob"
      refute joined =~ "secret-repo"
      refute joined =~ "private-corp"
      refute joined =~ "autonomous agent"
      refute joined =~ "Fix billing bug"
    end
  end

  describe "sanitize_message/2 and redaction" do
    test "redacts known tokens via Wardmast.Redaction and keeps short safe message" do
      msg = "upstream auth failed: ghp_1234567890abcdefghijklmnopqrstuvwxyz"
      assert {:ok, redacted} = Sanitizer.sanitize_message(msg)
      assert redacted == "upstream auth failed: [REDACTED]"
      refute redacted =~ "ghp_"
    end

    test "redacts explicit secret values" do
      msg = "request failed for my-super-secret-token-value"

      assert {:ok, redacted} =
               Sanitizer.sanitize_message(msg, secrets: ["my-super-secret-token-value"])

      assert redacted == "request failed for [REDACTED]"
      refute redacted =~ "my-super-secret-token-value"
    end

    test "drops messages carrying home paths, repo names, ticket text, prompts, or inspected terms" do
      unsafe_messages = [
        "failed in /home/alice/dev/secret-repo/file.ex",
        "failed in /Users/bob/Documents/secret-project",
        "repo acme/private-repo failed checkout",
        "ticket bd-9a8b7c failed: Steal the database password",
        "prompt: You are an autonomous worker working on task...",
        "line 1\nline 2 with transcript",
        ~s(no match of right hand side value: %{secret: "sk-ant-1234567890abcdefghij", prompt: "hello"}),
        "processing known-secret-repo failed",
        "token=custom_unmatched_secret_value_123456",
        "opaque blob xK9mP2vQ8wZ4nL7jR3tY6bC1fH5sD0aE99"
      ]

      for msg <- unsafe_messages do
        assert Sanitizer.sanitize_message(msg, sensitive_strings: ["known-secret-repo"]) == :drop,
               "expected message to be dropped as unsafe: #{inspect(msg)}"
      end
    end

    test "MatchError and KeyError never emit inspected term payloads" do
      err = %MatchError{
        term: %{token: "sk-ant-abcdefghijklmnopqrstuvwxyz", prompt: "secret prompt"}
      }

      sanitized = Sanitizer.sanitize_error(err, [])
      assert sanitized["name"] == "MatchError"
      assert sanitized["message"] in [nil, "no match of right hand side value"]
      refute Jason.encode!(sanitized) =~ "sk-ant-"
      refute Jason.encode!(sanitized) =~ "secret prompt"
    end

    test "plain-English free text in RuntimeError/ArgumentError/custom exceptions is never sent" do
      free_text = "cannot dispatch Fix payroll for Acme Corp"

      for exc <- [
            %RuntimeError{message: free_text},
            %ArgumentError{message: free_text},
            %Wardmast.CrashReporting.SanitizerTest.FreeTextError{message: free_text}
          ] do
        sanitized = Sanitizer.sanitize_error(exc, [])
        refute Map.has_key?(sanitized, "message")
        refute Jason.encode!(sanitized) =~ "payroll"
        refute Jason.encode!(sanitized) =~ "Acme"

        payload = Payload.build(%{reason: exc, stacktrace: []}, install_id: "x")
        refute Jason.encode!(payload) =~ "payroll"
        refute Jason.encode!(payload) =~ "Acme"
      end
    end

    test "fixed-template exception types still carry their identifier-only message" do
      assert %{"message" => "key :worker_id not found"} =
               Sanitizer.sanitize_error(%KeyError{key: :worker_id, term: %{a: "secret"}}, [])

      assert %{"message" => "no function clause matching in Foo.bar/2"} =
               Sanitizer.sanitize_error(
                 %FunctionClauseError{module: Foo, function: :bar, arity: 2},
                 []
               )
    end

    test "redaction still runs as a second layer on allowlisted templates" do
      sanitized =
        Sanitizer.sanitize_error(%KeyError{key: :worker_id}, [], sensitive_strings: ["worker_id"])

      refute Map.has_key?(sanitized, "message")
    end

    test "crashes carrying token, home path, repo name, ticket text and prompt leak none into Payload" do
      token = "sk-ant-api03-1234567890abcdefghijklmnopqrstuvwxyz"
      home_path = "/home/ryan/dev/secret-customer-repo"
      repo_name = "acme/secret-customer-repo"
      ticket_text = "Fix payroll export for VIP customer"
      prompt = "You are an autonomous agent. Read /home/ryan/dev/secret-customer-repo"

      exception = %RuntimeError{
        message:
          "Crash in #{repo_name} at #{home_path}: token=#{token} ticket=#{ticket_text} prompt=#{prompt}"
      }

      stacktrace = [
        {Wardmast.Worker, :execute, [token, home_path, repo_name, ticket_text, prompt],
         [
           file: ~c"/home/ryan/dev/secret-customer-repo/apps/wardmast/lib/wardmast/worker.ex",
           line: 123
         ]}
      ]

      payload =
        Payload.build(
          %{reason: exception, stacktrace: stacktrace},
          install_id: "11111111-2222-4333-8444-555555555555",
          sensitive_strings: [repo_name, ticket_text, prompt],
          secrets: [token]
        )

      encoded = Jason.encode!(payload)
      refute encoded =~ token
      refute encoded =~ "/home/ryan"
      refute encoded =~ "secret-customer-repo"
      refute encoded =~ ticket_text
      refute encoded =~ prompt
      refute Map.has_key?(payload["error"], "message")
      assert payload["error"]["name"] == "RuntimeError"

      assert payload["error"]["backtrace"] == [
               "Wardmast.Worker.execute/5 (apps/wardmast/lib/wardmast/worker.ex:123)"
             ]

      assert :ok = Schema.validate_payload(payload)
    end
  end

  describe "exit-reason names and frame paths" do
    test "non-identifier or sensitive exit atoms are sent as a generic name" do
      weird = String.to_atom("has spaces /home/alice secret")
      assert Sanitizer.sanitize_error(weird, [])["name"] == "exit:error"
      assert Sanitizer.sanitize_error({:EXIT, weird}, [])["name"] == "exit:error"
      assert Sanitizer.sanitize_error({weird, []}, [])["name"] == "exit:error"

      assert Sanitizer.sanitize_error(:shutdown, [])["name"] == "exit:shutdown"

      assert Sanitizer.sanitize_error(:acme_corp_exit, [], sensitive_strings: ["acme_corp"])[
               "name"
             ] == "exit:error"
    end

    test "frame paths are cut at the last known source prefix" do
      assert Sanitizer.sanitize_frame_path("/home/a/lib/secret-repo/lib/foo/bar.ex") ==
               "lib/foo/bar.ex"

      assert Sanitizer.sanitize_frame_path("/home/a/src/secret-repo/apps/w/lib/x.ex") ==
               "apps/w/lib/x.ex"

      assert Sanitizer.sanitize_frame_path("/home/a/src/secret-repo/deps/jason/lib/j.ex") ==
               "lib/j.ex"
    end
  end
end
