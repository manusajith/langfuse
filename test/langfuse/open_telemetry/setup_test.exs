defmodule Langfuse.OpenTelemetry.SetupTest do
  use ExUnit.Case, async: false

  @credentials [project_id: nil, public_key: "pk", secret_key: "sk"]
  alias Langfuse.OpenTelemetry.Setup

  setup do
    original_cacertfile = Application.get_env(:langfuse, :cacertfile)

    on_exit(fn ->
      if original_cacertfile do
        Application.put_env(:langfuse, :cacertfile, original_cacertfile)
      else
        Application.delete_env(:langfuse, :cacertfile)
      end
    end)

    :ok
  end

  test "legacy configure_exporter applies the same options before startup" do
    app = :opentelemetry_exporter
    expected = Setup.exporter_config(@credentials)
    original = Application.get_all_env(app)

    on_exit(fn ->
      for key <- Keyword.keys(expected) -- Keyword.keys(original),
          do: Application.delete_env(app, key)

      Application.put_all_env([{app, original}])
    end)

    for module <- [Setup, Langfuse.OpenTelemetry] do
      assert {{:configure_exporter, 1}, _} =
               List.keyfind(module.__info__(:deprecated), {:configure_exporter, 1}, 0)

      assert :ok = module.configure_exporter(@credentials)
    end

    for {key, value} <- expected, do: assert(Application.fetch_env!(app, key) == value)
  end

  describe "exporter_config/1" do
    test "returns OTLP configuration with defaults" do
      config = Setup.exporter_config(@credentials)

      assert config[:otlp_protocol] == :http_protobuf
      assert config[:otlp_endpoint] =~ "/api/public/otel"
      assert {"x-langfuse-ingestion-version", "4"} in config[:otlp_headers]
      {"Authorization", auth} = List.keyfind(config[:otlp_headers], "Authorization", 0)
      assert String.starts_with?(auth, "Basic ")
    end

    test "uses project credentials and a trace-specific endpoint" do
      config =
        Setup.exporter_config(host: "https://example.org/", project_id: "p", secret_key: "sk")

      assert {"Authorization", "Bearer sk"} in config[:otlp_headers]
      assert {"langfuse-project-id", "p"} in config[:otlp_headers]
      assert config[:otlp_traces_endpoint] == "https://example.org/api/public/otel/v1/traces"
    end

    test "uses basic auth for blank project ids and rejects incomplete credentials" do
      config = Setup.exporter_config(project_id: "  ", public_key: "pk", secret_key: "sk")
      assert {"Authorization", "Basic " <> Base.encode64("pk:sk")} in config[:otlp_headers]

      assert_raise ArgumentError, ~r/credentials/, fn ->
        Setup.exporter_config(secret_key: " ")
      end
    end

    test "blank host and CA overrides retain the configured defaults" do
      Application.put_env(:langfuse, :cacertfile, "/etc/ssl/configured.pem")

      for blank <- ["", "  \t"] do
        assert Setup.exporter_config([host: blank, cacertfile: blank] ++ @credentials) ==
                 Setup.exporter_config(@credentials)
      end
    end

    test "nil overrides retain the configured defaults" do
      assert Setup.exporter_config([host: nil] ++ @credentials) ==
               Setup.exporter_config(@credentials)
    end

    test "uses custom host" do
      config = Setup.exporter_config([host: "https://custom.langfuse.com"] ++ @credentials)

      assert config[:otlp_endpoint] == "https://custom.langfuse.com/api/public/otel"
    end

    test "uses custom credentials" do
      config =
        Setup.exporter_config(
          project_id: nil,
          public_key: "pk-test",
          secret_key: "sk-test"
        )

      expected_auth = "Basic " <> Base.encode64("pk-test:sk-test")
      assert {"Authorization", expected_auth} in config[:otlp_headers]
    end

    test "uses configured cacertfile as exporter ssl_options" do
      Application.put_env(:langfuse, :cacertfile, "/etc/ssl/langfuse-root-ca.pem")

      config = Setup.exporter_config(@credentials)

      assert config[:ssl_options] == [cacertfile: "/etc/ssl/langfuse-root-ca.pem"]
    end

    test "allows overriding cacertfile explicitly" do
      config = Setup.exporter_config([cacertfile: "/tmp/custom-root-ca.pem"] ++ @credentials)

      assert config[:ssl_options] == [cacertfile: "/tmp/custom-root-ca.pem"]
    end
  end

  test "builds native configuration without mutating the exporter application" do
    before = Application.get_all_env(:opentelemetry_exporter)

    opts =
      Langfuse.OpenTelemetry.exporter_config(
        [host: "https://example.org", cacertfile: nil] ++ @credentials
      )

    assert opts[:otlp_traces_endpoint] == "https://example.org/api/public/otel/v1/traces"
    refute Keyword.has_key?(opts, :ssl_options)
    assert Application.get_all_env(:opentelemetry_exporter) == before
  end

  describe "sdk_config/1" do
    test "returns SDK configuration" do
      config = Setup.sdk_config()

      assert config[:span_processor] == :batch
      assert config[:traces_exporter] == :otlp
      assert config[:resource][:service][:name]
    end

    test "allows custom service name" do
      config = Setup.sdk_config(service_name: "my-service")

      assert config[:resource][:service][:name] == "my-service"
    end
  end

  describe "status/0" do
    test "returns status info" do
      assert {:ok, info} = Setup.status()
      assert info.opentelemetry_loaded == true
      assert is_boolean(info.tracer_provider)
      assert is_boolean(info.langfuse_configured)
    end
  end

  describe "processor_config/1" do
    test "returns processor tuple with default config" do
      assert {Langfuse.OpenTelemetry.SpanProcessor, config} = Setup.processor_config()
      assert config.enabled == true
      assert config.filter_fn == nil
    end

    test "accepts enabled option" do
      assert {_, config} = Setup.processor_config(enabled: false)
      assert config.enabled == false
    end

    test "accepts filter_fn option" do
      filter = fn _span -> true end
      assert {_, config} = Setup.processor_config(filter_fn: filter)
      assert config.filter_fn == filter
    end
  end
end
