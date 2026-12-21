defmodule Langfuse.Generation do
  @moduledoc """
  A generation represents an LLM API call within a trace.

  Generations are specialized observations for tracking model invocations.
  They capture model information, input prompts, output completions,
  token usage, costs, and can be linked to Langfuse prompts for
  version tracking.

  ## Creating Generations

  Generations are created as children of traces or spans:

      trace = Langfuse.trace(name: "chat")

      generation = Langfuse.Generation.new(trace,
        name: "completion",
        model: "gpt-4",
        input: [%{role: "user", content: "Hello"}]
      )

  ## Recording Output and Usage

  After receiving the model response, update the generation:

      generation = Langfuse.Generation.update(generation,
        output: %{role: "assistant", content: "Hi there!"},
        usage: %{input: 10, output: 5, total: 15}
      )

      generation = Langfuse.Generation.end_generation(generation)

  ## Linking Prompts

  Track which prompt version was used:

      {:ok, prompt} = Langfuse.Prompt.get("chat-template")

      generation = Langfuse.Generation.new(trace,
        name: "completion",
        model: "gpt-4",
        prompt_name: prompt.name,
        prompt_version: prompt.version
      )

  ## Token Usage and Costs

  The `:usage` option accepts a map with token counts and optional costs:

      usage: %{
        input: 150,
        output: 50,
        total: 200,
        input_cost: 0.003,
        output_cost: 0.006,
        total_cost: 0.009
      }

  """

  alias Langfuse.{Observation, OTLP, Trace}

  @typedoc "Log level for the observation."
  @type level :: :debug | :default | :warning | :error

  @typedoc "Valid parent types for a generation."
  @type parent :: Langfuse.parent()

  @typedoc """
  Token usage and cost information.

  All fields are optional. Costs should be in USD.

  ## Standard Fields

    * `:input` - Input token/unit count
    * `:output` - Output token/unit count
    * `:total` - Total token/unit count
    * `:unit` - Unit type (e.g., "TOKENS", "CHARACTERS")
    * `:input_cost` - Input cost in USD
    * `:output_cost` - Output cost in USD
    * `:total_cost` - Total cost in USD

  ## OpenAI-Compatible Fields

    * `:prompt_tokens` - Prompt tokens (maps to input)
    * `:completion_tokens` - Completion tokens (maps to output)
    * `:total_tokens` - Total tokens (maps to total)

  ## Extended Usage Details

  Any additional keys are passed through as usage details, supporting
  provider-specific fields like `:cache_read_input_tokens` or
  `:reasoning_tokens`.
  """
  @type usage :: %{
          optional(:input) => non_neg_integer(),
          optional(:output) => non_neg_integer(),
          optional(:total) => non_neg_integer(),
          optional(:unit) => String.t(),
          optional(:input_cost) => float(),
          optional(:output_cost) => float(),
          optional(:total_cost) => float(),
          optional(:prompt_tokens) => non_neg_integer(),
          optional(:completion_tokens) => non_neg_integer(),
          optional(:total_tokens) => non_neg_integer(),
          optional(atom() | String.t()) => term()
        }

  @typedoc """
  A generation struct containing all generation attributes.

  The `:id` is auto-generated if not provided. The `:start_time` defaults
  to the current UTC time.
  """
  @type t :: %__MODULE__{
          id: String.t(),
          trace_id: String.t(),
          trace: Trace.t(),
          root_id: String.t(),
          exported: reference(),
          parent_observation_id: String.t() | nil,
          name: String.t(),
          model: String.t() | nil,
          model_parameters: map() | nil,
          start_time: DateTime.t(),
          end_time: DateTime.t() | nil,
          completion_start_time: DateTime.t() | nil,
          input: term(),
          output: term(),
          usage: usage() | nil,
          metadata: map() | nil,
          level: level() | nil,
          status_message: String.t() | nil,
          prompt_name: String.t() | nil,
          prompt_version: pos_integer() | nil,
          version: String.t() | nil
        }

  @enforce_keys [:id, :trace_id, :trace, :root_id, :name, :start_time, :exported]
  defstruct [
    :id,
    :trace_id,
    :trace,
    :root_id,
    :exported,
    :parent_observation_id,
    :name,
    :model,
    :model_parameters,
    :start_time,
    :end_time,
    :completion_start_time,
    :input,
    :output,
    :usage,
    :metadata,
    :level,
    :status_message,
    :prompt_name,
    :prompt_version,
    :version
  ]

  @doc """
  Creates a new generation.

  The generation is created as a child of the given parent (trace, span,
  or another generation). It is exported once its end time is set. Open handles are node-local and must not be serialized.

  ## Options

    * `:name` - Name of the generation (required)
    * `:id` - Custom generation ID. Uses secure random hex if not provided.
    * `:model` - Model identifier (e.g., "gpt-4", "claude-3-opus").
    * `:model_parameters` - Model parameters as a map (temperature, etc.).
    * `:input` - Input messages or prompt.
    * `:output` - Model response/completion.
    * `:usage` - Token usage map. See `t:usage/0`.
    * `:metadata` - Arbitrary metadata as a map.
    * `:level` - Log level: `:debug`, `:default`, `:warning`, or `:error`.
    * `:status_message` - Status description.
    * `:prompt_name` - Name of linked Langfuse prompt.
    * `:prompt_version` - Version of linked Langfuse prompt.
    * `:start_time` - Custom start time. Defaults to `DateTime.utc_now/0`.
    * `:end_time` - End time if already known.
    * `:completion_start_time` - When streaming response started.
    * `:version` - Application version string.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> gen = Langfuse.Generation.new(trace, name: "llm", model: "gpt-4")
      iex> gen.model
      "gpt-4"
      iex> gen.trace_id
      "0123456789abcdef0123456789abcdef"

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> gen = Langfuse.Generation.new(trace,
      ...>   name: "completion",
      ...>   model: "gpt-4",
      ...>   model_parameters: %{temperature: 0.7},
      ...>   input: [%{role: "user", content: "Hello"}]
      ...> )
      iex> gen.model_parameters
      %{temperature: 0.7}

  """
  @spec new(parent(), keyword()) :: t()
  def new(parent, opts) do
    name = Keyword.fetch!(opts, :name)
    id = OTLP.id(opts[:id], 8)
    {trace, root_id, parent_id} = Observation.context(parent, id)

    generation = %__MODULE__{
      id: id,
      root_id: root_id,
      exported: :atomics.new(1, []),
      trace_id: trace.id,
      trace: trace,
      parent_observation_id: parent_id,
      name: name,
      model: opts[:model],
      model_parameters: opts[:model_parameters],
      start_time: opts[:start_time] || trace.root_start_time || DateTime.utc_now(),
      end_time: opts[:end_time],
      completion_start_time: opts[:completion_start_time],
      input: opts[:input],
      output: opts[:output],
      usage: opts[:usage],
      metadata: opts[:metadata],
      level: opts[:level],
      status_message: opts[:status_message],
      prompt_name: opts[:prompt_name],
      prompt_version: opts[:prompt_version],
      version: opts[:version]
    }

    Observation.export_if_complete(generation)
  end

  @doc """
  Updates an existing generation locally.

  Commonly used to add output and usage after receiving the model response.

  ## Options

    * `:model` - Updated model identifier.
    * `:model_parameters` - Updated model parameters.
    * `:input` - Updated input data.
    * `:output` - Model response/completion.
    * `:usage` - Token usage map.
    * `:metadata` - Updated metadata map.
    * `:level` - Updated log level.
    * `:status_message` - Updated status description.
    * `:end_time` - End time. Use `end_generation/1` to set automatically.
    * `:completion_start_time` - When streaming started.
    * `:version` - Updated version string.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> gen = Langfuse.Generation.new(trace, name: "llm", model: "gpt-4")
      iex> gen = Langfuse.Generation.update(gen,
      ...>   output: %{content: "Hello!"},
      ...>   usage: %{input: 10, output: 5, total: 15}
      ...> )
      iex> gen.output
      %{content: "Hello!"}

  """
  @spec update(t(), keyword()) :: t()
  def update(%__MODULE__{} = generation, opts), do: Observation.update(generation, opts)

  @doc """
  Ends the generation by setting its end time to now.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> gen = Langfuse.Generation.new(trace, name: "llm", model: "gpt-4")
      iex> gen.end_time
      nil
      iex> gen = Langfuse.Generation.end_generation(gen)
      iex> gen.end_time != nil
      true

  """
  @spec end_generation(t()) :: t()
  def end_generation(%__MODULE__{end_time: time} = ended) when not is_nil(time), do: ended

  def end_generation(%__MODULE__{} = generation) do
    update(generation, end_time: DateTime.utc_now())
  end

  @doc """
  Returns the generation ID.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> gen = Langfuse.Generation.new(trace, name: "llm", id: "0123456789abcdef")
      iex> Langfuse.Generation.get_id(gen)
      "0123456789abcdef"

  """
  @spec get_id(t()) :: String.t()
  def get_id(%__MODULE__{id: id}), do: id

  @doc """
  Returns the trace ID that this generation belongs to.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> gen = Langfuse.Generation.new(trace, name: "llm")
      iex> Langfuse.Generation.get_trace_id(gen)
      "0123456789abcdef0123456789abcdef"

  """
  @spec get_trace_id(t()) :: String.t()
  def get_trace_id(%__MODULE__{trace_id: trace_id}), do: trace_id

  @doc """
  Formats usage data for the Langfuse API.

  Accepts atom and string keys. Maps OpenAI token aliases and preserves
  custom pricing keys exactly as strings.

  ## Examples

      iex> Langfuse.Generation.format_usage(nil)
      nil

      iex> Langfuse.Generation.format_usage(%{input: 10, output: 5})
      %{input: 10, output: 5}

      iex> Langfuse.Generation.format_usage(%{input: 100, output: 50, input_cost: 0.001, output_cost: 0.002})
      %{input: 100, output: 50, inputCost: 0.001, outputCost: 0.002}

      iex> Langfuse.Generation.format_usage(%{prompt_tokens: 100, completion_tokens: 50})
      %{input: 100, output: 50}

      iex> Langfuse.Generation.format_usage(%{cache_read_input_tokens: 50, reasoning_tokens: 100})
      %{"cache_read_input_tokens" => 50, "reasoning_tokens" => 100}

  """
  @spec format_usage(usage() | nil) :: map() | nil
  def format_usage(nil), do: nil

  def format_usage(usage) when is_map(usage) do
    usage = Map.new(usage, fn {key, value} -> {to_string(key), value} end)

    extras =
      Map.drop(
        usage,
        ~w(input output total prompt_tokens completion_tokens total_tokens unit input_cost output_cost total_cost)
      )

    Map.merge(extras, %{
      input: usage["input"] || usage["prompt_tokens"],
      output: usage["output"] || usage["completion_tokens"],
      total: usage["total"] || usage["total_tokens"],
      unit: usage["unit"],
      inputCost: usage["input_cost"],
      outputCost: usage["output_cost"],
      totalCost: usage["total_cost"]
    })
    |> Map.reject(fn {_, v} -> is_nil(v) or v == %{} end)
  end
end
