defmodule Langfuse.HTTP do
  @moduledoc """
  HTTP client for Langfuse API.

  This module handles all HTTP communication with the Langfuse API,
  including authentication, automatic retries with exponential backoff,
  and telemetry instrumentation.

  ## Authentication

  Requests are authenticated using a Bearer token with a project ID, or
  HTTP Basic Auth with the public key and secret key.

  ## Retries

  Failed reads and transient OTLP exports are retried with exponential backoff.
  Scores and other mutations are not retried.
  The base delay starts at 1 second and doubles with each attempt,
  capped at 30 seconds. Random jitter is added to prevent thundering herd.

  ## Telemetry

  HTTP requests emit telemetry events. See `Langfuse.Telemetry` for details.

  This module is used internally by the SDK. For direct API access,
  use `Langfuse.Client` instead.
  """

  @behaviour Langfuse.HTTPBehaviour

  require Logger
  alias Langfuse.Config

  @ingestion_path "/api/public/otel/v1/traces"
  @prompts_path "/api/public/v2/prompts"
  @scores_path "/api/public/scores"
  @projects_path "/api/public/projects"

  @typedoc "HTTP response result."
  @type response :: {:ok, map()} | {:error, term()}

  @doc """
  Sends a batch of events to the ingestion API.

  Used internally by `Langfuse.Ingestion` to flush event batches.
  """
  @impl true
  @spec ingest(list(map())) :: response()
  def ingest(events) when is_list(events) do
    config = Config.get()
    destination = Config.destination(config)
    batches = Enum.group_by(events, &classify(&1, destination))
    spans = Map.get(batches, "otlp", [])
    scores = Map.get(batches, "score-create", [])

    rejected =
      for reason <- [:invalid_event, :destination_changed],
          Map.has_key?(batches, reason),
          do: reason

    span_result = export_spans(spans, config)
    score_results = scores |> Enum.chunk_every(100) |> Enum.map(&export_scores(&1, config))
    errors = for {:error, reason} <- [span_result | score_results], do: reason

    case rejected ++ errors do
      [] -> {:ok, %{}}
      [reason] -> {:error, reason}
      reasons -> {:error, {:ingestion_errors, reasons}}
    end
  end

  defp classify(%{destination: id}, current) when id != current, do: :destination_changed

  defp classify(%{type: type, body: body}, _)
       when type in ["score-create", "otlp"] and is_map(body), do: type

  defp classify(_, _), do: :invalid_event

  defp export_spans([], _config), do: :ok

  defp export_spans(events, config) do
    groups = Enum.group_by(events, &Map.get(&1, :scope, "langfuse-sdk-elixir"), & &1.body)
    scopes = for {name, spans} <- groups, do: %{scope: %{name: name}, spans: spans}
    payload = %{resourceSpans: [%{scopeSpans: scopes}]}

    with {:ok, response} <-
           send_request(:post, @ingestion_path, [json: payload, retry: &retry_otlp?/2], config) do
      case decode(response) do
        %{"partialSuccess" => partial} when is_map(partial) -> partial_result(partial)
        %{"partialSuccess" => _} -> {:error, {:unexpected_response, :partial_success}}
        %{} -> :ok
        other -> {:error, {:unexpected_response, other}}
      end
    end
  end

  defp partial_result(partial) do
    case {count(partial["rejectedSpans"]), partial["errorMessage"]} do
      {0, message} when message in [nil, ""] ->
        :ok

      {0, message} when is_binary(message) ->
        Logger.warning("[Langfuse] OTLP warning: all spans accepted with a collector warning")
        :ok

      {n, message} when is_integer(n) and message in [nil, ""] ->
        {:error, {:rejected_spans, n}}

      {n, message} when is_integer(n) and is_binary(message) ->
        {:error, {:rejected_spans, n, message}}

      _ ->
        {:error, {:unexpected_response, partial}}
    end
  end

  defp count(nil), do: 0
  defp count(n) when is_integer(n) and n >= 0, do: n

  defp count(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> :invalid
    end
  end

  defp count(_), do: :invalid

  defp export_scores(events, config) do
    with {:ok, response} <-
           send_request(:post, @scores_path, [json: Enum.map(events, & &1.body)], config) do
      case decode(response) do
        %{"rejected" => n} = body when is_integer(n) and n > 0 ->
          {:error, {:rejected_scores, body}}

        %{"rejected" => 0} ->
          :ok

        %{"message" => "Accepted"} ->
          :ok

        other ->
          {:error, {:unexpected_response, other}}
      end
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp decode(body), do: body

  @doc """
  Checks if the connection to Langfuse is working.

  Makes a simple authenticated request to verify credentials are valid
  and the Langfuse server is reachable.

  Returns `true` if the connection is successful, `false` otherwise.
  """
  @impl true
  @spec auth_check() :: boolean()
  def auth_check do
    case get(@projects_path) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Fetches a prompt from the prompts API.

  Used internally by `Langfuse.Prompt`.

  ## Options

    * `:version` - Specific version number
    * `:label` - Label to fetch (e.g., "production")
    * `:resolve` - Whether to resolve prompt dependencies before returning (defaults to `true` on server)

  """
  @impl true
  @spec get_prompt(String.t(), keyword()) :: response()
  def get_prompt(name, opts \\ []), do: get_prompt(name, opts, Config.get())

  @doc false
  def get_prompt(name, opts, config) do
    params =
      []
      |> maybe_add(:version, opts[:version])
      |> maybe_add(:label, opts[:label])
      |> maybe_add(:resolve, opts[:resolve])

    path = "#{@prompts_path}/#{URI.encode(name, &URI.char_unreserved?/1)}"
    send_request(:get, path, [params: params], config)
  end

  @doc """
  Makes a GET request to the Langfuse API.

  Returns `{:error, :not_configured}` if credentials are not set.
  """
  @impl true
  @spec get(String.t(), keyword()) :: response()
  def get(path, params \\ []) do
    send_request(:get, path, params: params)
  end

  @doc """
  Makes a POST request to the Langfuse API.

  Returns `{:error, :not_configured}` if credentials are not set.
  """
  @impl true
  @spec post(String.t(), map() | list()) :: response()
  def post(path, body) do
    request(:post, path, body)
  end

  @doc false
  def request(method, path, body) do
    send_request(method, path, if(is_nil(body), do: [], else: [json: body]))
  end

  defp send_request(method, path, opts, config \\ Config.get()) do
    case Config.auth(config) do
      nil -> {:error, :not_configured}
      auth -> request(method, path, config, auth, opts)
    end
  end

  defp request(method, path, config, credentials, opts) do
    url = String.trim_trailing(config.host, "/") <> path

    {auth, headers} =
      case credentials do
        {:bearer, key, id} -> {{:bearer, key}, [{"langfuse-project-id", id}]}
        {:basic, public, secret} -> {{:basic, "#{public}:#{secret}"}, []}
      end

    headers =
      if path == @ingestion_path,
        do: [{"x-langfuse-ingestion-version", "4"} | headers],
        else: headers

    start_time = System.monotonic_time()
    metadata = %{method: method, path: path, host: config.host}

    debug_log("HTTP #{method} #{path}")

    :telemetry.execute(
      [:langfuse, :http, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    result =
      [
        method: method,
        url: url,
        auth: auth,
        headers: headers,
        receive_timeout: 30_000
      ]
      |> Keyword.merge(retry_options(config))
      |> Keyword.merge(ssl_options(config))
      |> Keyword.merge(opts)
      |> Req.request()
      |> handle_response(path)

    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    debug_log("HTTP #{method} #{path} completed in #{duration_ms}ms: #{result_type(result)}")

    :telemetry.execute(
      [:langfuse, :http, :request, :stop],
      %{duration: duration},
      Map.merge(metadata, %{result: result_type(result)})
    )

    result
  end

  @doc false
  @spec ssl_options(Config.t()) :: keyword()
  def ssl_options(%{cacertfile: path}) when is_binary(path) do
    if String.trim(path) == "",
      do: [],
      else: [connect_options: [transport_opts: [cacertfile: path]]]
  end

  def ssl_options(_config), do: []

  defp retry_otlp?(_, %Req.Response{status: status}), do: status in [408, 429, 502, 503, 504]

  defp retry_otlp?(_, %Req.TransportError{reason: reason}),
    do: reason in [:econnrefused, :nxdomain]

  defp retry_otlp?(_, %Req.HTTPError{reason: :unprocessed}), do: true
  defp retry_otlp?(_, _), do: false

  defp retry_options(config) do
    [
      retry: :safe_transient,
      max_retries: config.max_retries,
      retry_delay: &exponential_backoff/1,
      retry_log_level: :warning
    ]
  end

  defp exponential_backoff(attempt) do
    base_delay = 1000
    max_delay = 30_000
    delay = base_delay * Integer.pow(2, attempt)
    jitter = :rand.uniform(500)
    min(delay + jitter, max_delay)
  end

  defp handle_response({:ok, %Req.Response{status: 207, body: body}}, @scores_path),
    do: {:error, {:rejected_scores, decode(body)}}

  defp handle_response({:ok, %Req.Response{status: 207, body: body}}, @ingestion_path),
    do: {:error, %{status: 207, body: body}}

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, _path)
       when status in 200..299 do
    {:ok, body}
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, _path) do
    {:error, %{status: status, body: body}}
  end

  defp handle_response({:error, reason}, _path) do
    {:error, reason}
  end

  defp result_type({:ok, _}), do: :ok
  defp result_type({:error, _}), do: :error

  defp maybe_add(params, _key, nil), do: params
  defp maybe_add(params, key, value), do: Keyword.put(params, key, value)

  defp debug_log(message) do
    if Config.debug?() do
      Logger.debug("[Langfuse] #{message}")
    end
  end
end
