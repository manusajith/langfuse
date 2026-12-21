defmodule Langfuse.OpenTelemetry.Setup do
  @moduledoc """
  Build configuration in `config/runtime.exs`, before the OpenTelemetry SDK
  starts. The configuration builders do not mutate application configuration or reconfigure
  a running exporter. Calling them from `Application.start/2` is too late.

  For direct OTLP export, install `:opentelemetry` and `:opentelemetry_exporter`:

      alias Langfuse.OpenTelemetry.Setup
      config :opentelemetry, Setup.sdk_config(service_name: "my-app")
      config :opentelemetry_exporter, Setup.exporter_config()

  For Langfuse attribute mapping and masking, use this instead:

      config :opentelemetry, processors: [Langfuse.OpenTelemetry.Setup.processor_config()]

  Choose one path per span. Sending the same span through both paths can
  produce duplicate observations. Native export bypasses SDK masking.
  """

  @compile {:no_warn_undefined, :otel_tracer_provider}
  alias Langfuse.Config

  @doc """
  Returns OpenTelemetry exporter configuration for Langfuse.

  Generates the configuration needed for `opentelemetry_exporter` to send
  spans to Langfuse's OTEL ingestion endpoint. Non-nil options override the environment
  and applied application configuration. Pass values explicitly if configuring
  them in the same runtime script. Raises `ArgumentError` without a secret key
  and either a project ID (preferred) or public key.

  ## Options

    * `:host` - Langfuse host (default: from config)
    * `:project_id` - Project ID for bearer authentication (default: from config)
    * `:public_key` - Public API key (default: from config)
    * `:secret_key` - Secret API key (default: from config)
    * `:cacertfile` - Path to a PEM-encoded CA certificate file for self-hosted
      Langfuse instances with self-signed certificates (default: from config)

  ## Examples

      config = Langfuse.OpenTelemetry.Setup.exporter_config()
      config[:otlp_traces_endpoint]

  """
  @spec exporter_config(keyword()) :: keyword()
  def exporter_config(opts \\ []) do
    overrides =
      Map.reject(Map.new(opts), fn
        {key, value} when key in [:host, :cacertfile] and is_binary(value) ->
          String.trim(value) == ""

        {_, value} ->
          is_nil(value)
      end)

    config = Map.merge(Config.get(), overrides)

    endpoint = String.trim_trailing(config.host, "/") <> "/api/public/otel"

    auth =
      case Config.auth(config) do
        {:basic, public, secret} ->
          [{"Authorization", "Basic " <> Base.encode64("#{public}:#{secret}")}]

        {:bearer, secret, project_id} ->
          [{"Authorization", "Bearer #{secret}"}, {"langfuse-project-id", project_id}]

        nil ->
          raise ArgumentError,
                "Langfuse credentials require a secret key and a project ID or public key"
      end

    [
      otlp_protocol: :http_protobuf,
      otlp_endpoint: endpoint,
      otlp_traces_endpoint: endpoint <> "/v1/traces",
      otlp_headers: auth ++ [{"x-langfuse-ingestion-version", "4"}]
    ]
    |> maybe_put(:ssl_options, exporter_ssl_options(config.cacertfile))
  end

  @doc "Deprecated: use `exporter_config/1` in `config/runtime.exs`. Does not reconfigure a running exporter."
  @deprecated "Use exporter_config/1 in config/runtime.exs before OpenTelemetry starts"
  @spec configure_exporter(keyword()) :: :ok
  def configure_exporter(opts \\ []) do
    Application.put_all_env(opentelemetry_exporter: exporter_config(opts))
  end

  @doc """
  Returns the span processor configuration for adding to OpenTelemetry config.

  The Langfuse span processor intercepts completed spans and converts them to
  Langfuse observations. Add this to your OpenTelemetry configuration.

  ## Options

    * `:enabled` - Whether the processor is active (default: true)
    * `:filter_fn` - Function to filter which spans to process
    * `:unmapped_attribute_allowlist` - Exact string keys of additional span
      attributes to export after configured masking (default: `[]`). Only
      allow data safe to share. Does not expand the baggage allowlist.

  ## Examples

      # In config/runtime.exs:
      config :opentelemetry,
        processors: [
          Langfuse.OpenTelemetry.Setup.processor_config()
        ]

  """
  @spec processor_config(keyword()) :: {module(), map()}
  def processor_config(opts \\ []) do
    config = %{
      enabled: Keyword.get(opts, :enabled, true),
      filter_fn: Keyword.get(opts, :filter_fn),
      unmapped_attribute_allowlist: Keyword.get(opts, :unmapped_attribute_allowlist, [])
    }

    {Langfuse.OpenTelemetry.SpanProcessor, config}
  end

  @doc """
  Returns OpenTelemetry SDK configuration for use with Langfuse.

  Configures only the native batch processor. Use `exporter_config/1` to
  supply the endpoint and credentials. Do not combine with `processor_config/1`.

      config :opentelemetry, Langfuse.OpenTelemetry.Setup.sdk_config(service_name: "my-app")
  """
  @spec sdk_config(keyword()) :: keyword()
  def sdk_config(opts \\ []) do
    service_name = Keyword.get(opts, :service_name, "langfuse-elixir")

    [
      resource: [
        service: [name: service_name]
      ],
      span_processor: :batch,
      traces_exporter: :otlp
    ]
  end

  @doc """
  Checks if OpenTelemetry is available and properly configured.

  Returns information about the OTEL setup status.

  ## Examples

      case Langfuse.OpenTelemetry.Setup.status() do
        {:ok, info} -> IO.inspect(info)
        {:error, :not_available} -> IO.puts("OpenTelemetry not installed")
      end

  """
  @spec status() :: {:ok, map()} | {:error, atom()}
  def status do
    if Code.ensure_loaded?(:otel_span_processor) do
      {:ok,
       %{
         opentelemetry_loaded: true,
         tracer_provider: safe_get_tracer_provider(),
         langfuse_configured: Config.configured?()
       }}
    else
      {:error, :not_available}
    end
  end

  defp safe_get_tracer_provider do
    :otel_tracer_provider.resource() != :undefined
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp exporter_ssl_options(nil), do: nil
  defp exporter_ssl_options(path) when is_binary(path), do: [cacertfile: path]

  defp maybe_put(config, _key, nil), do: config
  defp maybe_put(config, key, value), do: Keyword.put(config, key, value)
end
