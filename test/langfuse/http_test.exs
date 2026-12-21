defmodule Langfuse.HTTPTest do
  use ExUnit.Case, async: false

  import Mox

  setup :verify_on_exit!

  describe "auth_check/0 with mock" do
    test "mock returns true when configured to succeed" do
      expect(Langfuse.HTTPMock, :auth_check, fn ->
        true
      end)

      assert Langfuse.HTTPMock.auth_check() == true
    end

    test "mock returns false when configured to fail" do
      expect(Langfuse.HTTPMock, :auth_check, fn ->
        false
      end)

      assert Langfuse.HTTPMock.auth_check() == false
    end
  end

  describe "with bypass" do
    setup do
      bypass = Bypass.open()

      original_enabled = Application.get_env(:langfuse, :enabled)
      Application.put_env(:langfuse, :enabled, true)
      original_host = Application.get_env(:langfuse, :host)
      original_public_key = Application.get_env(:langfuse, :public_key)
      original_secret_key = Application.get_env(:langfuse, :secret_key)
      original_max_retries = Application.get_env(:langfuse, :max_retries)

      Application.put_env(:langfuse, :host, "http://localhost:#{bypass.port}/")
      Application.put_env(:langfuse, :public_key, "pk-test")
      Application.put_env(:langfuse, :secret_key, "sk-test")
      Application.put_env(:langfuse, :max_retries, 0)

      Langfuse.Config.reload()

      on_exit(fn ->
        Application.put_env(:langfuse, :enabled, original_enabled)

        if original_host do
          Application.put_env(:langfuse, :host, original_host)
        else
          Application.delete_env(:langfuse, :host)
        end

        if original_public_key do
          Application.put_env(:langfuse, :public_key, original_public_key)
        else
          Application.delete_env(:langfuse, :public_key)
        end

        if original_secret_key do
          Application.put_env(:langfuse, :secret_key, original_secret_key)
        else
          Application.delete_env(:langfuse, :secret_key)
        end

        if original_max_retries do
          Application.put_env(:langfuse, :max_retries, original_max_retries)
        else
          Application.delete_env(:langfuse, :max_retries)
        end

        Langfuse.Config.reload()
      end)

      {:ok, bypass: bypass}
    end

    test "OTLP retries rate limits and unavailable responses, not 500 or 207", %{bypass: bypass} do
      Application.put_env(:langfuse, :max_retries, 1)
      Langfuse.Config.reload()
      events = [%{type: "otlp", body: %{}}]

      for status <- [408, 429, 502, 503, 504] do
        attempts = :atomics.new(1, [])

        Bypass.expect(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
          if :atomics.add_get(attempts, 1, 1) == 1 do
            conn
            |> Plug.Conn.put_resp_header("retry-after", "0")
            |> Plug.Conn.resp(status, "retry")
          else
            Plug.Conn.resp(conn, 200, "{}")
          end
        end)

        ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = Langfuse.HTTP.ingest(events) end)
        assert :atomics.get(attempts, 1) == 2
      end

      for status <- [500, 207] do
        Bypass.expect_once(
          bypass,
          "POST",
          "/api/public/otel/v1/traces",
          &Plug.Conn.resp(&1, status, "{}")
        )

        assert {:error, %{status: ^status}} = Langfuse.HTTP.ingest(events)
      end

      Bypass.expect_once(bypass, "POST", "/api/public/scores", &Plug.Conn.resp(&1, 207, "{}"))

      assert {:error, {:rejected_scores, _}} =
               Langfuse.HTTP.ingest([%{type: "score-create", body: %{}}])
    end

    test "mutations are not replayed on transient responses", %{bypass: bypass} do
      Application.put_env(:langfuse, :max_retries, 1)
      Langfuse.Config.reload()

      for method <- [:post, :patch, :delete] do
        Bypass.expect_once(bypass, String.upcase(to_string(method)), "/mutation", fn conn ->
          Plug.Conn.resp(conn, 503, "unavailable")
        end)

        assert {:error, %{status: 503}} = Langfuse.HTTP.request(method, "/mutation", %{})
      end
    end

    test "auth_check/0 returns true on successful project lookup", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/projects", fn conn ->
        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      assert Langfuse.HTTP.auth_check() == true
    end

    test "auth_check/0 returns false on failed project lookup", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/projects", fn conn ->
        Plug.Conn.resp(conn, 401, Jason.encode!(%{error: "unauthorized"}))
      end)

      assert Langfuse.HTTP.auth_check() == false
    end

    test "auth_check/0 returns false on connection error", %{bypass: bypass} do
      Bypass.down(bypass)
      assert Langfuse.HTTP.auth_check() == false
    end

    test "exports OTLP spans and scores separately with v4 credentials", %{bypass: bypass} do
      Application.put_env(:langfuse, :project_id, "project")
      Langfuse.Config.reload()

      on_exit(fn ->
        Application.delete_env(:langfuse, :project_id)
        Langfuse.Config.reload()
      end)

      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        assert Plug.Conn.get_req_header(conn, "x-langfuse-ingestion-version") == ["4"]
        assert Plug.Conn.get_req_header(conn, "langfuse-project-id") == ["project"]
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-test"]
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert [
                 %{
                   "scopeSpans" => [
                     %{
                       "scope" => %{"name" => "langfuse-sdk-elixir"},
                       "spans" => [%{"name" => "test"}]
                     }
                   ]
                 }
               ] =
                 Jason.decode!(body)["resourceSpans"]

        Plug.Conn.resp(conn, 200, "{}")
      end)

      Bypass.expect_once(bypass, "POST", "/api/public/scores", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert [%{"value" => "good", "dataType" => "CATEGORICAL"}] = Jason.decode!(body)
        Plug.Conn.resp(conn, 202, Jason.encode!(%{message: "Accepted"}))
      end)

      assert {:ok, _} =
               Langfuse.HTTP.ingest([
                 %{type: "otlp", body: %{name: "test"}},
                 %{type: "score-create", body: %{value: "good", dataType: "CATEGORICAL"}}
               ])
    end

    test "rejects list acknowledgments for score batches", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/scores", &Plug.Conn.resp(&1, 200, "[]"))

      assert {:error, {:unexpected_response, []}} =
               Langfuse.HTTP.ingest([%{type: "score-create", body: %{}}])
    end

    test "accepts Langfuse v4 job acknowledgments without exposing their data", %{bypass: bypass} do
      job = %{id: "1", name: "otel-ingestion-job", data: %{sensitive: true}, opts: %{}}

      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(job))
      end)

      assert {:ok, %{}} == Langfuse.HTTP.ingest([%{type: "otlp", body: %{}}])
    end

    test "malformed OTLP acknowledgments fail without raising", %{bypass: bypass} do
      for body <- ["oops", "[]", Jason.encode!(%{partialSuccess: %{rejectedSpans: "2x"}})] do
        Bypass.expect_once(
          bypass,
          "POST",
          "/api/public/otel/v1/traces",
          &Plug.Conn.resp(&1, 200, body)
        )

        assert {:error, {:unexpected_response, _}} =
                 Langfuse.HTTP.ingest([%{type: "otlp", body: %{}}])
      end
    end

    test "OTLP warning-only responses succeed without exposing the server message", %{
      bypass: bypass
    } do
      for fields <- [%{}, %{rejectedSpans: nil}, %{rejectedSpans: "0"}, %{rejectedSpans: 0}] do
        body =
          Jason.encode!(%{partialSuccess: Map.put(fields, :errorMessage, "sensitive warning")})

        Bypass.expect_once(
          bypass,
          "POST",
          "/api/public/otel/v1/traces",
          &Plug.Conn.resp(&1, 200, body)
        )

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:ok, _} = Langfuse.HTTP.ingest([%{type: "otlp", body: %{}}])
          end)

        assert log =~ "OTLP warning"
        refute log =~ "sensitive warning"
      end
    end

    test "OTLP rejections include their diagnostic message", %{bypass: bypass} do
      body = Jason.encode!(%{partialSuccess: %{rejectedSpans: "2", errorMessage: "bad span"}})

      Bypass.expect_once(
        bypass,
        "POST",
        "/api/public/otel/v1/traces",
        &Plug.Conn.resp(&1, 200, body)
      )

      assert {:error, {:rejected_spans, 2, "bad span"}} =
               Langfuse.HTTP.ingest([%{type: "otlp", body: %{}}])
    end

    test "bad event types never enter OTLP", %{bypass: _} do
      assert {:error, :invalid_event} = Langfuse.HTTP.ingest([%{type: "unknown", body: %{}}])
    end

    test "mixed failures retain both causes and scores are chunked", %{bypass: bypass} do
      parent = self()

      Bypass.expect_once(
        bypass,
        "POST",
        "/api/public/otel/v1/traces",
        &Plug.Conn.resp(&1, 400, "bad")
      )

      Bypass.expect(bypass, "POST", "/api/public/scores", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        size = length(Jason.decode!(body))
        send(parent, {:size, size})

        if size == 1,
          do: Plug.Conn.resp(conn, 202, ~s({"message":"Accepted"})),
          else: Plug.Conn.resp(conn, 207, "{}")
      end)

      scores = List.duplicate(%{type: "score-create", body: %{}}, 101)

      assert {:error, {:ingestion_errors, [%{status: 400}, {:rejected_scores, _}]}} =
               Langfuse.HTTP.ingest([%{type: "otlp", body: %{}} | scores])

      assert_received {:size, 100}
      assert_received {:size, 1}
    end

    test "flush reports OTLP partial rejection", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{partialSuccess: %{rejectedSpans: "1"}}))
      end)

      Langfuse.Ingestion.enqueue(%{type: "otlp", body: %{name: "test"}})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:rejected_spans, 1}} = Langfuse.Ingestion.flush()
      end)
    end

    test "a failed score batch does not replay accepted spans", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        Plug.Conn.resp(conn, 200, "{}")
      end)

      Bypass.expect_once(bypass, "POST", "/api/public/scores", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert [%{"value" => "good", "metadata" => %{"password" => "[MASKED]"}}] =
                 Jason.decode!(body)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(207, Jason.encode!(%{rejected: 1, errors: [%{index: 0}]}))
      end)

      previous = Application.get_env(:langfuse, :masking, [])
      Application.put_env(:langfuse, :masking, enabled: true)
      on_exit(fn -> Application.put_env(:langfuse, :masking, previous) end)
      trace = Langfuse.trace(name: "batch")
      Langfuse.event(trace, name: "sent")

      Langfuse.score(trace,
        name: "rating",
        string_value: "good",
        metadata: %{password: "sensitive"}
      )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:rejected_scores, _}} = Langfuse.flush()
        assert :ok = Langfuse.flush()
      end)
    end

    test "ingest/1 handles server error", %{bypass: bypass} do
      Bypass.stub(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        Plug.Conn.resp(conn, 500, Jason.encode!(%{error: "internal error"}))
      end)

      assert {:error, %{status: 500}} =
               Langfuse.HTTP.ingest([%{type: "otlp", body: %{name: "test"}}])
    end

    test "get_prompt/2 fetches prompt by name", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/test-prompt", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            name: "test-prompt",
            type: "text",
            prompt: "Hello {{name}}",
            version: 1,
            labels: ["production"],
            config: %{}
          })
        )
      end)

      assert {:ok, prompt} = Langfuse.HTTP.get_prompt("test-prompt")
      assert prompt["name"] == "test-prompt"
      assert prompt["prompt"] == "Hello {{name}}"
    end

    test "get_prompt/2 with version option", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/test-prompt", fn conn ->
        assert conn.query_string =~ "version=3"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{name: "test-prompt", version: 3, prompt: "v3 content"})
        )
      end)

      assert {:ok, prompt} = Langfuse.HTTP.get_prompt("test-prompt", version: 3)
      assert prompt["version"] == 3
    end

    test "get_prompt/2 with label option", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/test-prompt", fn conn ->
        assert conn.query_string =~ "label=staging"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{name: "test-prompt", labels: ["staging"], prompt: "staging content"})
        )
      end)

      assert {:ok, prompt} = Langfuse.HTTP.get_prompt("test-prompt", label: "staging")
      assert "staging" in prompt["labels"]
    end

    test "get_prompt/2 with resolve option", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/test-prompt", fn conn ->
        assert conn.query_string =~ "resolve=false"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{name: "test-prompt", version: 1, prompt: "raw {{dep}}"})
        )
      end)

      assert {:ok, prompt} = Langfuse.HTTP.get_prompt("test-prompt", resolve: false)
      assert prompt["prompt"] == "raw {{dep}}"
    end

    test "get_prompt/2 handles not found", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/nonexistent", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(404, Jason.encode!(%{error: "Prompt not found"}))
      end)

      assert {:error, %{status: 404}} = Langfuse.HTTP.get_prompt("nonexistent")
    end

    test "get/2 makes GET request with params", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/traces", fn conn ->
        assert conn.query_string =~ "limit=10"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: []}))
      end)

      assert {:ok, _} = Langfuse.HTTP.get("/api/public/traces", limit: 10)
    end

    test "post/2 makes POST request with body", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/test", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["foo"] == "bar"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{success: true}))
      end)

      assert {:ok, %{"success" => true}} = Langfuse.HTTP.post("/api/public/test", %{foo: "bar"})
    end

    test "requests include basic auth header", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/projects", fn conn ->
        auth_header = Plug.Conn.get_req_header(conn, "authorization")
        assert [auth] = auth_header
        assert String.starts_with?(auth, "Basic ")

        decoded = auth |> String.replace("Basic ", "") |> Base.decode64!()
        assert decoded == "pk-test:sk-test"

        Plug.Conn.resp(conn, 200, Jason.encode!(%{status: "ok"}))
      end)

      Langfuse.HTTP.auth_check()
    end
  end

  describe "not configured" do
    setup do
      original_public_key = Application.get_env(:langfuse, :public_key)
      original_secret_key = Application.get_env(:langfuse, :secret_key)

      Application.delete_env(:langfuse, :public_key)
      Application.delete_env(:langfuse, :secret_key)

      Langfuse.Config.reload()

      on_exit(fn ->
        if original_public_key do
          Application.put_env(:langfuse, :public_key, original_public_key)
        end

        if original_secret_key do
          Application.put_env(:langfuse, :secret_key, original_secret_key)
        end

        Langfuse.Config.reload()
      end)

      :ok
    end

    test "get/2 returns error when not configured" do
      assert {:error, :not_configured} = Langfuse.HTTP.get("/api/public/health")
    end

    test "post/2 returns error when not configured" do
      assert {:error, :not_configured} = Langfuse.HTTP.post("/api/public/test", %{})
    end
  end

  describe "ssl_options/1" do
    test "returns empty list when cacertfile is nil" do
      assert Langfuse.HTTP.ssl_options(%{cacertfile: "  "}) == []
      config = %Langfuse.Config{cacertfile: nil}
      assert Langfuse.HTTP.ssl_options(config) == []
    end

    test "returns connect_options when cacertfile is set" do
      config = %Langfuse.Config{cacertfile: "/path/to/ca.pem"}

      assert Langfuse.HTTP.ssl_options(config) == [
               connect_options: [transport_opts: [cacertfile: "/path/to/ca.pem"]]
             ]
    end
  end
end
