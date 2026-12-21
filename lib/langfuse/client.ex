defmodule Langfuse.Client do
  @moduledoc """
  Direct access to the Langfuse REST API.

  This module provides functions for interacting with Langfuse management
  APIs that are not covered by the tracing SDK. Use this for datasets,
  score configurations, listing traces/sessions, and other administrative
  operations.

  ## Datasets

  Create and manage evaluation datasets:

      {:ok, dataset} = Langfuse.Client.create_dataset(name: "qa-eval")

      {:ok, item} = Langfuse.Client.create_dataset_item(
        dataset_name: "qa-eval",
        input: %{question: "What is Elixir?"},
        expected_output: %{answer: "A functional programming language"}
      )

  ## Experiments

  Read dataset runs as experiments. Writes require OpenTelemetry experiment attributes.

      {:ok, runs} = Langfuse.Client.list_dataset_runs("qa-eval", from_start_time: "2026-01-01T00:00:00Z")

  ## Querying Data

  Observation, score, prompt and experiment lists use `:cursor`, not `:page`.
  Pass the response's `meta.cursor` into the next call until it is absent,
  even if a page is empty. Trace and session helpers aggregate up to `:max_pages`
  (10 for lists, 100 for ID lookups). If more pages remain, they return
  `{:error, :max_pages_exceeded}` instead of partial results. Narrow the time
  range or raise this positive integer to read more pages. ID lookups reject
  structured filters on the lookup column with `{:error, :conflicting_filter}`.

      {:ok, traces} = Langfuse.Client.list_traces(from_start_time: "2026-01-01T00:00:00Z", user_id: "user-123")
      {:ok, trace} = Langfuse.Client.get_trace("trace-id")
      {:ok, sessions} = Langfuse.Client.list_sessions(from_start_time: "2026-01-01T00:00:00Z")

  ## Score Configurations

  Manage score configurations:

      {:ok, config} = Langfuse.Client.create_score_config(
        name: "accuracy",
        data_type: "NUMERIC",
        min_value: 0,
        max_value: 1
      )

  """

  alias Langfuse.Client.Aggregation
  alias Langfuse.Client.Pagination
  alias Langfuse.HTTP

  @typedoc "API response result."
  @type response :: {:ok, map()} | {:ok, list(map())} | {:error, term()}

  @doc """
  Lists prompts via v3, with `:cursor`, `:limit`, `:name`, `:label`, `:tag`,
  `:version`, `:from_updated_at`, `:to_updated_at` and `:filter` options.
  """
  @spec list_prompts(keyword()) :: response()
  def list_prompts(opts \\ []) do
    filtered_cursor_get("/api/public/v3/prompts", opts,
      name: :name,
      label: :label,
      tag: :tag,
      version: :version,
      from_updated_at: :fromUpdatedAt,
      to_updated_at: :toUpdatedAt,
      filter: :filter
    )
  end

  @doc """
  Creates a new prompt version.

  ## Options

    * `:name` - Prompt name (required)
    * `:prompt` - Prompt content (required). String for text, list of messages for chat.
    * `:type` - Prompt type: "text" or "chat" (inferred from `:prompt`)
    * `:labels` - List of labels (e.g., ["production", "latest"])
    * `:tags` - List of tags
    * `:config` - Configuration map (model parameters, etc.)

  ## Examples

      Langfuse.Client.create_prompt(
        name: "greeting",
        prompt: "Hello {{name}}!",
        labels: ["production"]
      )

      Langfuse.Client.create_prompt(
        name: "chat-assistant",
        type: "chat",
        prompt: [
          %{"role" => "system", "content" => "You are helpful."},
          %{"role" => "user", "content" => "{{question}}"}
        ]
      )

  """
  @spec create_prompt(keyword()) :: response()
  def create_prompt(opts) do
    prompt = Keyword.fetch!(opts, :prompt)

    body =
      %{
        name: Keyword.fetch!(opts, :name),
        prompt: prompt,
        type: opts[:type] || if(is_list(prompt), do: "chat", else: "text")
      }
      |> maybe_put(:labels, opts[:labels])
      |> maybe_put(:tags, opts[:tags])
      |> maybe_put(:config, opts[:config])

    post("/api/public/v2/prompts", body)
  end

  @doc """
  Updates labels for a specific prompt version.

  ## Options

    * `:labels` - Labels to add (required unless removing labels)
    * `:remove_labels` - Labels to remove

  ## Examples

      Langfuse.Client.update_prompt_labels("my-prompt", 3, labels: ["production", "v3"])

  """
  @spec update_prompt_labels(String.t(), pos_integer(), keyword()) :: response()
  def update_prompt_labels(name, version, opts) do
    labels = if opts[:remove_labels], do: opts[:labels], else: Keyword.fetch!(opts, :labels)
    body = %{} |> maybe_put(:newLabels, labels) |> maybe_put(:removeLabels, opts[:remove_labels])

    patch(
      "/api/public/v2/prompts/#{URI.encode(name, &URI.char_unreserved?/1)}/versions/#{version}",
      body
    )
  end

  @doc """
  Gets a prompt by name.

  Returns the prompt with optional version or label filtering. If neither
  version nor label is specified, returns the latest production version.

  For cached prompt fetching with variable compilation, use `Langfuse.Prompt.get/2`.

  ## Options

    * `:version` - Specific version number to fetch
    * `:label` - Label to fetch (e.g., "production", "latest")
    * `:resolve` - Whether to resolve prompt dependencies before returning (defaults to `true` on server)

  ## Examples

      Langfuse.Client.get_prompt("my-prompt")
      #=> {:ok, %{"name" => "my-prompt", "version" => 1, "prompt" => "...", ...}}

      Langfuse.Client.get_prompt("my-prompt", version: 2)

      Langfuse.Client.get_prompt("my-prompt", label: "production")

  """
  @spec get_prompt(String.t(), keyword()) :: response()
  def get_prompt(name, opts \\ []) do
    params =
      []
      |> maybe_add_param(:version, opts[:version])
      |> maybe_add_param(:label, opts[:label])
      |> maybe_add_param(:resolve, opts[:resolve])

    get("/api/public/v2/prompts/#{URI.encode(name, &URI.char_unreserved?/1)}", params)
  end

  @doc """
  Gets a dataset by name.

  ## Examples

      Langfuse.Client.get_dataset("qa-evaluation")
      #=> {:ok, %{"id" => "...", "name" => "qa-evaluation", "items" => [...]}}

  """
  @spec get_dataset(String.t()) :: response()
  def get_dataset(name) do
    get("/api/public/v2/datasets/#{URI.encode(name, &URI.char_unreserved?/1)}")
  end

  @doc """
  Creates a new dataset.

  ## Options

    * `:name` - Dataset name (required)
    * `:description` - Dataset description
    * `:metadata` - Additional metadata

  ## Examples

      Langfuse.Client.create_dataset(name: "qa-evaluation")
      #=> {:ok, %{"id" => "...", "name" => "qa-evaluation"}}

      Langfuse.Client.create_dataset(
        name: "rag-benchmark",
        description: "Evaluation dataset for RAG pipeline",
        metadata: %{version: "1.0"}
      )

  """
  @spec create_dataset(keyword()) :: response()
  def create_dataset(opts) do
    body =
      %{
        name: Keyword.fetch!(opts, :name)
      }
      |> maybe_put(:description, opts[:description])
      |> maybe_put(:metadata, opts[:metadata])

    post("/api/public/v2/datasets", body)
  end

  @doc """
  Lists datasets.

  ## Options

    * `:limit` - Maximum number of results (default: 50)
    * `:page` - Page number for pagination (1-indexed)

  ## Examples

      Langfuse.Client.list_datasets()
      #=> {:ok, %{"data" => [...], "meta" => %{"page" => 1, "totalPages" => 1}}}

      Langfuse.Client.list_datasets(limit: 10, page: 2)

  """
  @spec list_datasets(keyword()) :: response()
  def list_datasets(opts \\ []) do
    params = build_pagination_params(opts)
    get("/api/public/v2/datasets", params)
  end

  @doc """
  Creates a dataset item.

  ## Options

    * `:dataset_name` - Dataset name (required)
    * `:id` - Project-unique item ID for upserts
    * `:input` - Input data (optional)
    * `:expected_output` - Expected output data
    * `:metadata` - Additional metadata
    * `:source_trace_id` - Source trace ID
    * `:source_observation_id` - Source observation ID
    * `:status` - Item status ("ACTIVE" or "ARCHIVED")

  ## Examples

      Langfuse.Client.create_dataset_item(
        dataset_name: "qa-evaluation",
        input: %{question: "What is Elixir?"},
        expected_output: %{answer: "A functional programming language"}
      )
      #=> {:ok, %{"id" => "...", "input" => %{...}}}

  """
  @spec create_dataset_item(keyword()) :: response()
  def create_dataset_item(opts) do
    body =
      %{datasetName: Keyword.fetch!(opts, :dataset_name)}
      |> maybe_put(:input, opts[:input])
      |> maybe_put(:id, opts[:id])
      |> maybe_put(:expectedOutput, opts[:expected_output])
      |> maybe_put(:metadata, opts[:metadata])
      |> maybe_put(:sourceTraceId, opts[:source_trace_id])
      |> maybe_put(:sourceObservationId, opts[:source_observation_id])
      |> maybe_put(:status, opts[:status])

    post("/api/public/dataset-items", body)
  end

  @doc """
  Gets a dataset item by ID.

  ## Examples

      Langfuse.Client.get_dataset_item("item-abc-123")
      #=> {:ok, %{"id" => "item-abc-123", "input" => %{...}, "expectedOutput" => %{...}}}

  """
  @spec get_dataset_item(String.t()) :: response()
  def get_dataset_item(id) do
    get("/api/public/dataset-items/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc """
  Reads the current item and upserts it by ID. Changes `:input`, `:expected_output`,
  `:metadata` or `:status`. This read-modify-write is not atomic.
  """
  @spec update_dataset_item(String.t(), keyword()) :: response()
  def update_dataset_item(id, opts) do
    with {:ok, item} <- get_dataset_item(id) do
      body =
        Map.take(
          item,
          ~w(datasetName input expectedOutput metadata status sourceTraceId sourceObservationId)
        )

      changes =
        for {key, field} <- [
              input: "input",
              expected_output: "expectedOutput",
              metadata: "metadata",
              status: "status"
            ],
            Keyword.has_key?(opts, key),
            into: %{},
            do: {field, opts[key]}

      post("/api/public/dataset-items", body |> Map.merge(changes) |> Map.put("id", id))
    end
  end

  @doc "Export observations with OpenTelemetry experiment attributes instead. Returns an error without making an HTTP request."
  @deprecated "Export observations with OpenTelemetry experiment attributes instead."
  @spec create_dataset_run(keyword()) :: {:error, :unsupported_operation}
  def create_dataset_run(_opts), do: {:error, :unsupported_operation}

  @doc "Export observations with OpenTelemetry experiment attributes instead. Returns an error without making an HTTP request."
  @deprecated "Export observations with OpenTelemetry experiment attributes instead."
  @spec create_dataset_run_item(keyword()) :: {:error, :unsupported_operation}
  def create_dataset_run_item(_opts), do: {:error, :unsupported_operation}

  @doc """
  Finds an experiment by dataset and run name and attaches all matching experiment
  items as `datasetRunItems`. Bound the lookup with `:from_start_time` (defaults
  to the Unix epoch) and `:to_start_time`. Use `:item_fields` to select item fields.
  `:max_pages` (default 100) applies separately to run and item searches.
  """
  @spec get_dataset_run(String.t(), String.t(), keyword()) :: response()
  def get_dataset_run(dataset_name, run_name, opts \\ []) do
    window =
      opts
      |> Keyword.take([:from_start_time, :to_start_time, :max_pages])
      |> Keyword.put_new(:from_start_time, "1970-01-01T00:00:00Z")

    name = unless String.contains?(run_name, ","), do: run_name

    with :ok <- Pagination.validate_pages(Keyword.get(window, :max_pages, 100)),
         {:ok, %{"id" => dataset_id}} <- get_dataset(dataset_name),
         {:ok, %{"id" => id} = run} <-
           Pagination.first(
             [dataset_id: dataset_id, name: name, fields: "core,metadata,scores"] ++ window,
             &list_experiments/1,
             &(&1["name"] == run_name)
           ),
         {:ok, items} <-
           Pagination.all(
             [experiment_id: id, fields: opts[:item_fields]] ++ window,
             &list_experiment_items/1
           ) do
      {:ok, Map.put(run, "datasetRunItems", items)}
    end
  end

  @doc """
  Resolves a dataset name and lists its experiments. Accepts `list_experiments/1`
  options; for compatibility, `:from_start_time` defaults to the Unix epoch.
  """
  @spec list_dataset_runs(String.t(), keyword()) :: response()
  def list_dataset_runs(dataset_name, opts \\ []) do
    with {:ok, %{"id" => id}} <- get_dataset(dataset_name) do
      opts
      |> Keyword.put(:dataset_id, id)
      |> Keyword.put_new(:from_start_time, "1970-01-01T00:00:00Z")
      |> list_experiments()
    end
  end

  @doc """
  Lists a cursor page of experiments. Requires `:from_start_time` (ISO 8601).
  Optional: `:to_start_time`, `:dataset_id`, `:id`, `:name`, `:fields`, `:score_limit`,
  `:filter`, `:cursor`, `:limit`.
  """
  @spec list_experiments(keyword()) :: response()
  def list_experiments(opts \\ []) do
    if opts[:from_start_time] do
      filtered_cursor_get("/api/public/experiments", opts,
        fields: :fields,
        score_limit: :scoreLimit,
        from_start_time: :fromStartTime,
        to_start_time: :toStartTime,
        id: :id,
        name: :name,
        dataset_id: :datasetId,
        filter: :filter
      )
    else
      {:error, :missing_from_start_time}
    end
  end

  @doc "Langfuse v4 has no direct experiment deletion endpoint. Returns an error without making an HTTP request."
  @deprecated "Langfuse v4 has no direct experiment deletion endpoint."
  @spec delete_dataset_run(String.t(), String.t()) :: {:error, :unsupported_operation}
  def delete_dataset_run(_dataset_name, _run_name), do: {:error, :unsupported_operation}

  @doc """
  Lists dataset items.

  ## Options

    * `:limit` - Maximum number of results (default: 50)
    * `:page` - Page number for pagination (1-indexed)
    * `:dataset_name` - Filter by dataset name
    * `:source_trace_id`, `:source_observation_id` - Filter by source
    * `:version` - Dataset version timestamp

  ## Examples

      Langfuse.Client.list_dataset_items()
      #=> {:ok, %{"data" => [...], "meta" => %{...}}}

      Langfuse.Client.list_dataset_items(dataset_name: "qa-evaluation", limit: 10)

  """
  @spec list_dataset_items(keyword()) :: response()
  def list_dataset_items(opts \\ []) do
    params =
      build_pagination_params(opts)
      |> maybe_add_param(:datasetName, opts[:dataset_name])
      |> maybe_add_param(:sourceTraceId, opts[:source_trace_id])
      |> maybe_add_param(:sourceObservationId, opts[:source_observation_id])
      |> maybe_add_param(:version, opts[:version])

    get("/api/public/dataset-items", params)
  end

  @doc """
  Lists experiment items with `:run_name` and `:dataset_item_id` aliases for
  `:experiment_name` and `:experiment_item_id`. Accepts `list_experiment_items/1`
  options; `:from_start_time` defaults to the Unix epoch.
  """
  @spec list_dataset_run_items(keyword()) :: response()
  def list_dataset_run_items(opts \\ []) do
    opts
    |> Keyword.put_new(:experiment_name, opts[:run_name])
    |> Keyword.put_new(:experiment_item_id, opts[:dataset_item_id])
    |> Keyword.put_new(:from_start_time, "1970-01-01T00:00:00Z")
    |> list_experiment_items()
  end

  @doc """
  Lists a cursor page of experiment items. Requires `:from_start_time` (ISO 8601).
  Filter by `:experiment_id`, `:experiment_name`, `:experiment_item_id`, `:dataset_id`,
  `:to_start_time` or `:filter`. Supports `:fields`, `:score_limit`, `:limit`, `:cursor`.
  """
  @spec list_experiment_items(keyword()) :: response()
  def list_experiment_items(opts \\ []) do
    if opts[:from_start_time] do
      filtered_cursor_get("/api/public/experiment-items", opts,
        fields: :fields,
        score_limit: :scoreLimit,
        from_start_time: :fromStartTime,
        to_start_time: :toStartTime,
        experiment_id: :experimentId,
        experiment_name: :experimentName,
        experiment_item_id: :experimentItemId,
        dataset_id: :datasetId,
        filter: :filter
      )
    else
      {:error, :missing_from_start_time}
    end
  end

  @doc """
  Lists score configurations.

  ## Options

    * `:limit` - Maximum number of results (default: 50)
    * `:page` - Page number for pagination (1-indexed)

  ## Examples

      Langfuse.Client.list_score_configs()
      #=> {:ok, %{"data" => [...], "meta" => %{...}}}

  """
  @spec list_score_configs(keyword()) :: response()
  def list_score_configs(opts \\ []) do
    params = build_pagination_params(opts)
    get("/api/public/score-configs", params)
  end

  @doc """
  Gets a score configuration by ID.

  ## Examples

      Langfuse.Client.get_score_config("config-abc-123")
      #=> {:ok, %{"id" => "config-abc-123", "name" => "accuracy", "dataType" => "NUMERIC"}}

  """
  @spec get_score_config(String.t()) :: response()
  def get_score_config(id) do
    get("/api/public/score-configs/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc """
  Creates a score configuration.

  Score configurations define the schema for scores, including allowed
  values, ranges, and categories.

  ## Options

    * `:name` - Config name (required)
    * `:data_type` - One of "NUMERIC", "CATEGORICAL", "BOOLEAN" (required)
    * `:min_value` - Minimum value (for numeric)
    * `:max_value` - Maximum value (for numeric)
    * `:categories` - List of category maps (for categorical)
    * `:description` - Config description

  ## Examples

      Langfuse.Client.create_score_config(
        name: "accuracy",
        data_type: "NUMERIC",
        min_value: 0,
        max_value: 1
      )
      #=> {:ok, %{"id" => "...", "name" => "accuracy", ...}}

      Langfuse.Client.create_score_config(
        name: "sentiment",
        data_type: "CATEGORICAL",
        categories: [
          %{label: "positive", value: 1},
          %{label: "neutral", value: 0},
          %{label: "negative", value: -1}
        ]
      )

  """
  @spec create_score_config(keyword()) :: response()
  def create_score_config(opts) do
    body =
      %{
        name: Keyword.fetch!(opts, :name),
        dataType: Keyword.fetch!(opts, :data_type)
      }
      |> maybe_put(:minValue, opts[:min_value])
      |> maybe_put(:maxValue, opts[:max_value])
      |> maybe_put(:categories, opts[:categories])
      |> maybe_put(:description, opts[:description])

    post("/api/public/score-configs", body)
  end

  @all_fields "core,basic,time,io,metadata,model,usage,prompt,metrics,trace_context"

  @doc "Fetches an observation by ID (`:max_pages` defaults to 100). Pass `:trace_id` to scope it to a trace."
  @spec get_observation(String.t(), keyword()) :: response()
  def get_observation(id, opts \\ []) do
    trace_id = opts[:trace_id]
    fixed = if trace_id, do: ["id", "traceId"], else: ["id"]

    with {:ok, opts} <- filters(opts, [string_filter("id", id)], fixed) do
      opts
      |> Keyword.put_new(:fields, @all_fields)
      |> Pagination.first(
        &observation_page/1,
        &(&1["id"] == id and (is_nil(trace_id) or &1["traceId"] == trace_id))
      )
    end
  end

  @doc """
  Lists one cursor page of observations. Use `:fields` (CSV or list), `:limit`,
  `:cursor`, `:from_start_time`, `:to_start_time` and `:filter` (JSON or list).
  Other filters include `:name`, `:type`, `:trace_id`, `:parent_observation_id`,
  `:user_id`, `:session_id`, `:level`, `:environment`, `:is_root_observation`
  and `:version`. Set `:parse_io_as_json` to decode JSON locally, leaving plain
  text unchanged. Pass `:expand_metadata` as a list or CSV string of keys to
  return without truncation. Flags return `{:error, :invalid_expand_metadata}`.
  """
  @spec list_observations(keyword()) :: response()
  def list_observations(opts \\ []) do
    with {:ok, opts} <- filters(opts, [], nil), do: observation_page(opts)
  end

  defp observation_page(opts) do
    case opts[:expand_metadata] do
      keys when is_nil(keys) or is_list(keys) or is_binary(keys) -> fetch_observations(opts)
      _ -> {:error, :invalid_expand_metadata}
    end
  end

  defp fetch_observations(opts) do
    environments = for env <- List.wrap(opts[:environment]), do: {:environment, env}

    cursor_get(
      "/api/public/v2/observations",
      opts,
      [
        fields: :fields,
        expand_metadata: :expandMetadata,
        name: :name,
        user_id: :userId,
        session_id: :sessionId,
        type: :type,
        trace_id: :traceId,
        level: :level,
        parent_observation_id: :parentObservationId,
        is_root_observation: :isRootObservation,
        from_start_time: :fromStartTime,
        to_start_time: :toStartTime,
        version: :version,
        filter: :filter
      ],
      environments
    )
    |> maybe_decode_io(opts[:parse_io_as_json])
  end

  defp maybe_decode_io({:ok, %{"data" => rows} = page}, true) when is_list(rows) do
    decoded = for row <- rows, do: Map.new(row, &decode_field/1)
    {:ok, %{page | "data" => decoded}}
  end

  defp maybe_decode_io(result, _), do: result

  defp decode_field({key, value} = field) when key in ["input", "output"] and is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} -> {key, parsed}
      {:error, _} -> field
    end
  end

  defp decode_field(field), do: field

  @doc "Reconstructs a trace with all observation fields (`:max_pages` defaults to 100), or returns `{:error, :not_found}`."
  @spec get_trace(String.t(), keyword()) :: response()
  def get_trace(id, opts \\ []) do
    with {:ok, rows} <- observations(Keyword.put(opts, :trace_id, id), "traceId") do
      Aggregation.one(rows, "traceId", id, &Aggregation.trace/2)
    end
  end

  @doc """
  Groups matching observations by trace ID and sums `totalCost`. Pass
  `fields: [:io]` to include input and output from the root. Accepts observation options plus `:tags`, trace `:name`
  and `:from_timestamp` / `:to_timestamp` aliases. Reads from `:cursor` up to `:max_pages`
  (default 10); `:limit` is the observation page size. Costs only cover matching observations.
  """
  @spec list_traces(keyword()) :: response()
  def list_traces(opts \\ []) do
    with {:ok, rows} <- observations(opts), do: {:ok, %{"data" => Aggregation.traces(rows)}}
  end

  defp observations(opts, fixed \\ nil) do
    defaults = if fixed, do: @all_fields, else: "core,basic,usage,trace_context"

    fields = [defaults | List.wrap(opts[:fields])]

    extra = [
      if(opts[:tags] not in [nil, []],
        do: %{
          column: "tags",
          type: "arrayOptions",
          operator: "all of",
          value: List.wrap(opts[:tags])
        }
      ),
      opts[:name] && string_filter("traceName", opts[:name])
    ]

    max_pages = Keyword.get(opts, :max_pages, if(fixed, do: 100, else: 10))

    with {:ok, opts} <- filters(opts, Enum.reject(extra, &is_nil/1), fixed) do
      opts
      |> Keyword.put(:fields, fields)
      |> Keyword.put_new(:from_start_time, opts[:from_timestamp])
      |> Keyword.put_new(:to_start_time, opts[:to_timestamp])
      |> Keyword.delete(:name)
      |> Pagination.all(&observation_page/1, max_pages)
    end
  end

  @doc "Reconstructs one session with all observation fields (`:max_pages` defaults to 100), or returns `{:error, :not_found}`."
  @spec get_session(String.t(), keyword()) :: response()
  def get_session(id, opts \\ []) do
    with {:ok, rows} <- observations(Keyword.put(opts, :session_id, id), "sessionId") do
      Aggregation.one(rows, "sessionId", id, &Aggregation.session/2)
    end
  end

  @doc """
  Groups observations by session, then by trace. Accepts the same options and
  page budget as `list_traces/1`. Rows without a session are excluded.
  """
  @spec list_sessions(keyword()) :: response()
  def list_sessions(opts \\ []) do
    with {:ok, rows} <- observations(opts), do: {:ok, %{"data" => Aggregation.sessions(rows)}}
  end

  @doc "Fetches a score with details, subject and annotation (`:max_pages` defaults to 100), or returns `{:error, :not_found}`."
  @spec get_score(String.t(), keyword()) :: response()
  def get_score(id, opts \\ []) do
    Pagination.first(
      [id: id, fields: "details,subject,annotation"] ++ Keyword.take(opts, [:max_pages]),
      &list_scores/1,
      &(&1["id"] == id)
    )
  end

  @doc """
  Lists a v3 score page with `:cursor`, `:limit` and `:fields`. Supply one of
  `:trace_id`, `:session_id`, `:experiment_id`; `:observation_id` requires `:trace_id`.
  Filters include `:name`, `:data_type`, `:source`, `:from_timestamp`, `:to_timestamp`
  and `:author_user_id` (the annotator). Trace `:user_id` and `:trace_tags` are unsupported.
  """
  @spec list_scores(keyword()) :: response()
  def list_scores(opts \\ []) do
    opts =
      Keyword.reject(opts, fn {key, value} ->
        key in [:trace_id, :session_id, :experiment_id, :observation_id] and
          value in [nil, "", []]
      end)

    cond do
      opts[:trace_tags] ->
        {:error, :unsupported_trace_tags}

      opts[:user_id] ->
        {:error, :unsupported_user_id}

      opts[:observation_id] && is_nil(opts[:trace_id]) ->
        {:error, :missing_trace_id}

      Enum.count([:trace_id, :session_id, :experiment_id], &opts[&1]) > 1 ->
        {:error, :conflicting_filter}

      true ->
        cursor_get("/api/public/v3/scores", opts,
          fields: :fields,
          id: :id,
          name: :name,
          source: :source,
          data_type: :dataType,
          environment: :environment,
          config_id: :configId,
          queue_id: :queueId,
          author_user_id: :authorUserId,
          value: :value,
          value_min: :valueMin,
          value_max: :valueMax,
          trace_id: :traceId,
          session_id: :sessionId,
          observation_id: :observationId,
          experiment_id: :experimentId,
          from_timestamp: :fromTimestamp,
          to_timestamp: :toTimestamp
        )
    end
  end

  @doc """
  Deletes a score by ID.

  ## Examples

      Langfuse.Client.delete_score("score-abc-123")
      #=> :ok

  """
  @spec delete_score(String.t()) :: :ok | {:error, term()}
  def delete_score(id) do
    delete("/api/public/scores/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc "Dataset deletion is not supported by the public API. Returns an error without making an HTTP request."
  @deprecated "Dataset deletion is not supported by the public API."
  @spec delete_dataset(String.t()) :: {:error, :unsupported_operation}
  def delete_dataset(_name), do: {:error, :unsupported_operation}

  @doc """
  Deletes a dataset item by ID.

  ## Examples

      Langfuse.Client.delete_dataset_item("item-abc-123")
      #=> :ok

  """
  @spec delete_dataset_item(String.t()) :: :ok | {:error, term()}
  def delete_dataset_item(id) do
    delete("/api/public/dataset-items/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc """
  Lists available models with pricing information.

  Filter visible models by `:scope` (`PROJECT`, `ORGANIZATION`, or `LANGFUSE`).

  ## Options

    * `:limit` - Maximum number of results (default: 50)
    * `:page` - Page number for pagination (1-indexed)

  ## Examples

      Langfuse.Client.list_models()
      #=> {:ok, %{"data" => [...], "meta" => %{...}}}

  """
  @spec list_models(keyword()) :: response()
  def list_models(opts \\ []) do
    params = build_pagination_params(opts) |> maybe_add_param(:scope, opts[:scope])
    get("/api/public/models", params)
  end

  @doc """
  Gets a model by ID.

  ## Examples

      Langfuse.Client.get_model("model-abc-123")
      #=> {:ok, %{"id" => "model-abc-123", "modelName" => "gpt-4", ...}}

  """
  @spec get_model(String.t()) :: response()
  def get_model(id) do
    get("/api/public/models/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc """
  Creates a custom model definition.

  Custom models allow you to define pricing for models not in Langfuse's
  default model list, enabling accurate cost tracking.

  ## Options

    * `:model_name` - Model identifier (required). Must match what's sent in generations.
    * `:match_pattern` - Regex pattern for matching model names (required).
    * `:pricing_tiers` - List of API tier maps. Include exactly one default tier
      with `isDefault: true`, `priority: 0`, `conditions: []`, `name` and `prices`.
    * `:input_price`, `:output_price` or `:total_price` - Deprecated flat prices
      in USD. Use instead of, not alongside, `:pricing_tiers`.
    * `:unit` - Pricing unit: "TOKENS", "CHARACTERS", "IMAGES", etc. (default: "TOKENS")
    * `:tokenizer_id` - Tokenizer to use for token counting.
    * `:tokenizer_config` - Tokenizer configuration map.

  ## Examples

      Langfuse.Client.create_model(
        model_name: "my-custom-model",
        match_pattern: "my-custom-.*",
        pricing_tiers: [
          %{name: "Standard", isDefault: true, priority: 0, conditions: [],
            prices: %{input: 0.0001, output: 0.0002}}
        ]
      )

  """
  @spec create_model(keyword()) :: response()
  def create_model(opts) do
    body =
      %{
        modelName: Keyword.fetch!(opts, :model_name),
        matchPattern: Keyword.fetch!(opts, :match_pattern),
        unit: opts[:unit] || "TOKENS"
      }
      |> maybe_put(:totalPrice, opts[:total_price])
      |> maybe_put(:inputPrice, opts[:input_price])
      |> maybe_put(:outputPrice, opts[:output_price])
      |> maybe_put(:pricingTiers, opts[:pricing_tiers])
      |> maybe_put(:tokenizerId, opts[:tokenizer_id])
      |> maybe_put(:tokenizerConfig, opts[:tokenizer_config])

    post("/api/public/models", body)
  end

  @doc """
  Deletes a custom model definition.

  Only custom models created via the API can be deleted.
  Built-in models cannot be deleted.

  ## Examples

      Langfuse.Client.delete_model("model-abc-123")
      #=> :ok

  """
  @spec delete_model(String.t()) :: :ok | {:error, term()}
  def delete_model(id) do
    delete("/api/public/models/#{URI.encode(id, &URI.char_unreserved?/1)}")
  end

  @doc """
  Makes a raw GET request to the Langfuse API.

  Use this for API endpoints not covered by the higher-level functions.

  ## Examples

      Langfuse.Client.get("/api/public/health")
      #=> {:ok, %{"status" => "OK"}}

      Langfuse.Client.get("/api/public/v2/observations", limit: 5)

  """
  @spec get(String.t(), keyword()) :: response()
  def get(path, params \\ []) do
    HTTP.get(path, params)
  end

  @doc """
  Makes a raw POST request to the Langfuse API.

  Use this for API endpoints not covered by the higher-level functions.

  ## Examples

      Langfuse.Client.post("/api/public/v2/datasets", %{name: "my-dataset"})
      #=> {:ok, %{"id" => "...", "name" => "my-dataset"}}

  """
  @spec post(String.t(), map() | list()) :: response()
  def post(path, body) do
    HTTP.post(path, body)
  end

  @doc """
  Makes a raw DELETE request to the Langfuse API.

  ## Examples

      Langfuse.Client.delete("/api/public/scores/score-abc-123")
      #=> :ok

  """
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(path) do
    with {:ok, _} <- HTTP.request(:delete, path, nil), do: :ok
  end

  @doc "Makes a raw PATCH request to the Langfuse API."
  @spec patch(String.t(), map()) :: response()
  def patch(path, body), do: HTTP.request(:patch, path, body)

  defp cursor_get(path, opts, fields, extra \\ []) do
    if opts[:page] do
      {:error, :unsupported_page}
    else
      params =
        for {key, param} <- [cursor: :cursor, limit: :limit] ++ fields,
            value <- [opts[key]],
            not is_nil(value),
            do: {param, query_value(key, value)}

      get(path, params ++ extra)
    end
  end

  defp filtered_cursor_get(path, opts, fields) do
    with {:ok, opts} <- filters(opts, [], nil), do: cursor_get(path, opts, fields)
  end

  defp query_value(:fields, value) do
    value
    |> List.wrap()
    |> Enum.join(",")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(",")
  end

  defp query_value(_, value) when is_list(value), do: Enum.join(value, ",")
  defp query_value(_, value), do: value

  defp string_filter(column, value),
    do: %{column: column, type: "string", operator: "=", value: value}

  defp filters(opts, extra, fixed) do
    if extra == [] and is_nil(opts[:filter]),
      do: {:ok, opts},
      else: encode_filters(opts, extra, fixed)
  end

  defp encode_filters(opts, extra, fixed) do
    with {:ok, list} when is_list(list) <- decode_filter(opts[:filter]),
         :ok <- validate_filters(list, List.wrap(fixed)),
         {:ok, json} <- Jason.encode(extra ++ list, maps: :strict) do
      {:ok, Keyword.put(opts, :filter, json)}
    else
      {:error, :conflicting_filter} = error -> error
      _ -> {:error, :invalid_filter}
    end
  end

  defp validate_filters([], _), do: :ok

  defp validate_filters([filter | rest], fixed) when is_map(filter) do
    column = Map.get(filter, :column) || Map.get(filter, "column")

    case column do
      value when is_binary(value) and value != "" ->
        check_column(value, fixed, rest)

      value when is_atom(value) and value not in [nil, true, false] ->
        check_column(Atom.to_string(value), fixed, rest)

      _ ->
        {:error, :invalid_filter}
    end
  end

  defp validate_filters(_, _), do: {:error, :invalid_filter}

  defp check_column(column, fixed, rest) do
    if column in fixed, do: {:error, :conflicting_filter}, else: validate_filters(rest, fixed)
  end

  defp decode_filter(nil), do: {:ok, []}
  defp decode_filter(json) when is_binary(json), do: Jason.decode(json)
  defp decode_filter(list), do: {:ok, list}

  defp build_pagination_params(opts) do
    []
    |> maybe_add_param(:limit, opts[:limit])
    |> maybe_add_param(:page, opts[:page])
  end

  defp maybe_add_param(params, _key, nil), do: params
  defp maybe_add_param(params, key, value), do: Keyword.put(params, key, value)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
