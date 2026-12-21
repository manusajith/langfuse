defmodule Langfuse.Config do
  @moduledoc """
  Configuration management for the Langfuse SDK.

  The SDK reads configuration from application config and environment
  variables. Environment variables take precedence over application config.

  ## Application Configuration

  Configure Langfuse in your `config/config.exs` or runtime config:

      config :langfuse,
        public_key: "pk-lf-...",
        secret_key: "sk-lf-...",
        host: "https://cloud.langfuse.com",
        environment: "production",
        flush_interval: 5_000,
        batch_size: 100,
        max_retries: 3,
        enabled: true

  ## Environment Variables

  These environment variables override application config:

    * `LANGFUSE_PROJECT_ID` - Project ID for Bearer authentication
    * `LANGFUSE_PUBLIC_KEY` - API public key
    * `LANGFUSE_SECRET_KEY` - API secret key
    * `LANGFUSE_HOST` - Langfuse server URL
    * `LANGFUSE_ENVIRONMENT` - Environment name (e.g., "production", "staging")
    * `LANGFUSE_CACERTFILE` - Path to a custom CA certificate PEM file

  ## Configuration Options

    * `:project_id` - Project ID for Bearer authentication
    * `:public_key` - Public key for Basic authentication when no project ID is set
    * `:secret_key` - Langfuse API secret key (required for API calls)
    * `:host` - Langfuse server URL. Defaults to `"https://cloud.langfuse.com"`.
    * `:environment` - Environment name for filtering in Langfuse dashboard.
      Common values: `"production"`, `"staging"`, `"development"`.
    * `:flush_interval` - Interval in milliseconds between automatic flushes.
      Defaults to 5,000 (5 seconds).
    * `:max_queue_size` - Maximum buffered events (default 2048).
    * `:batch_size` - Maximum events per batch before automatic flush.
      Defaults to 100.
    * `:max_retries` - Maximum retries for transient failures on reads and OTLP
      exports. Defaults to 3. Scores and other mutations are not retried.
    * `:enabled` - Whether tracing is enabled. Defaults to `true`.
      Set to `false` to disable all tracing (useful for tests).
    * `:debug` - Whether debug logging is enabled. Defaults to `false`.
      When enabled, logs detailed information about HTTP requests, batching,
      and event processing. Useful for troubleshooting integration issues.
    * `:cacertfile` - Path to a custom CA certificate PEM file for
      self-hosted Langfuse instances with self-signed certificates.

  ## Self-Hosted Langfuse

  For self-hosted Langfuse instances, set the host:

      config :langfuse,
        host: "https://langfuse.mycompany.com",
        public_key: "pk-...",
        secret_key: "sk-...",
        cacertfile: "/etc/ssl/langfuse-root-ca.pem"

  """

  @default_host "https://cloud.langfuse.com"
  @default_flush_interval 5_000
  @default_batch_size 100
  @default_max_retries 3

  defstruct [
    :public_key,
    :project_id,
    :secret_key,
    :host,
    :environment,
    :flush_interval,
    :batch_size,
    :max_queue_size,
    :max_retries,
    :enabled,
    :debug,
    :cacertfile
  ]

  @typedoc """
  Configuration struct containing all SDK settings.

  The struct is populated on demand from application config
  and environment variables.
  """
  @type t :: %__MODULE__{
          public_key: String.t() | nil,
          project_id: String.t() | nil,
          secret_key: String.t() | nil,
          host: String.t(),
          environment: String.t() | nil,
          flush_interval: pos_integer(),
          batch_size: pos_integer(),
          max_queue_size: pos_integer(),
          max_retries: non_neg_integer(),
          enabled: boolean(),
          debug: boolean(),
          cacertfile: String.t() | nil
        }

  @doc """
  Returns the current configuration struct.

  ## Examples

      config = Langfuse.Config.get()
      config.host
      # => "https://cloud.langfuse.com"

  """
  @spec get() :: t()
  def get, do: load_config()

  @doc """
  Returns a specific configuration value by key.

  ## Examples

      Langfuse.Config.get(:host)
      # => "https://cloud.langfuse.com"

      Langfuse.Config.get(:batch_size)
      # => 100

  """
  @spec get(atom()) :: term()
  def get(:environment), do: get_value(:environment, "LANGFUSE_ENVIRONMENT")
  def get(:enabled), do: get_boolean(:enabled, true)
  def get(:debug), do: get_boolean(:debug, false)
  def get(:max_queue_size), do: get_integer(:max_queue_size) || 2048
  def get(:batch_size), do: get_integer(:batch_size) || @default_batch_size
  def get(:flush_interval), do: get_integer(:flush_interval) || @default_flush_interval
  def get(key) when is_atom(key), do: Map.get(get(), key)

  @doc """
  Returns whether tracing is enabled.

  When disabled, all tracing operations become no-ops.

  ## Examples

      Langfuse.Config.enabled?()
      # => true

  """
  @spec enabled?() :: boolean()
  def enabled? do
    get(:enabled)
  end

  @doc """
  Returns whether API credentials are configured.

  Returns `true` if `:secret_key` and either `:project_id` or `:public_key` are set.

  ## Examples

      Langfuse.Config.configured?()
      # => true

  """
  @spec configured?() :: boolean()
  def configured?, do: not is_nil(auth(get()))

  @doc false
  def auth(config) do
    cond do
      blank?(config.secret_key) -> nil
      not blank?(config.project_id) -> {:bearer, config.secret_key, config.project_id}
      not blank?(config.public_key) -> {:basic, config.public_key, config.secret_key}
      true -> nil
    end
  end

  @doc false
  def destination(config) do
    :crypto.hash(:sha256, :erlang.term_to_binary({config.host, auth(config)}))
  end

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""

  @doc """
  Returns whether debug logging is enabled.

  When enabled, the SDK logs detailed information about HTTP requests,
  batching, and event processing to help troubleshoot integration issues.

  ## Examples

      Langfuse.Config.debug?()
      # => false

  """
  @spec debug?() :: boolean()
  def debug? do
    get(:debug)
  end

  @doc "Retained for compatibility. Configuration changes are now read directly."
  @spec reload() :: :ok
  def reload, do: :ok

  defp load_config do
    %__MODULE__{
      public_key: get_value(:public_key, "LANGFUSE_PUBLIC_KEY"),
      project_id: get_value(:project_id, "LANGFUSE_PROJECT_ID"),
      secret_key: get_value(:secret_key, "LANGFUSE_SECRET_KEY"),
      host: String.trim_trailing(get_value(:host, "LANGFUSE_HOST") || @default_host, "/"),
      environment: get(:environment),
      flush_interval: get(:flush_interval),
      batch_size: get(:batch_size),
      max_queue_size: get(:max_queue_size),
      max_retries: get_integer(:max_retries) || @default_max_retries,
      enabled: get(:enabled),
      debug: get(:debug),
      cacertfile: get_value(:cacertfile, "LANGFUSE_CACERTFILE")
    }
  end

  defp get_value(key, env_var) do
    Enum.find([System.get_env(env_var), Application.get_env(:langfuse, key)], &(not blank?(&1)))
  end

  defp get_integer(key) do
    value = Application.get_env(:langfuse, key)
    parsed = if is_binary(value), do: Integer.parse(value), else: {value, ""}
    min = if key == :max_retries, do: 0, else: 1

    case parsed do
      {nil, ""} -> nil
      {n, ""} when is_integer(n) and n >= min -> n
      _ -> raise ArgumentError, "expected :#{key} to be an integer >= #{min}"
    end
  end

  defp get_boolean(key, default) do
    case Application.get_env(:langfuse, key) do
      nil -> default
      val when is_boolean(val) -> val
      "true" -> true
      "false" -> false
      _ -> default
    end
  end
end
