defmodule Langfuse.Span do
  @moduledoc """
  A span represents a unit of work with duration within a trace.

  Spans track operations like data retrieval, preprocessing, postprocessing,
  or any logical step in your LLM pipeline. They have a start time and an
  end time, enabling duration analysis in the Langfuse dashboard.

  ## Creating Spans

  Spans are created as children of traces or other spans:

      trace = Langfuse.trace(name: "rag-pipeline")

      span = Langfuse.Span.new(trace, name: "document-retrieval")

  ## Nesting Spans

  Spans can be nested to represent hierarchical operations:

      trace = Langfuse.trace(name: "pipeline")
      outer_span = Langfuse.Span.new(trace, name: "retrieval")
      inner_span = Langfuse.Span.new(outer_span, name: "vector-search")

  ## Completing Spans

  Always end spans to record accurate duration:

      span = Langfuse.Span.new(trace, name: "process")
      # ... do work ...
      span = Langfuse.Span.end_span(span)

  Or use `update/2` to add output before ending:

      span = Langfuse.Span.update(span, output: result)
      span = Langfuse.Span.end_span(span)

  """

  alias Langfuse.{Observation, OTLP, Trace}

  @typedoc "Log level for the observation."
  @type level :: :debug | :default | :warning | :error

  @typedoc """
  Observation type for categorizing spans.

  Different types enable specialized views in the Langfuse dashboard:

    * `:span` - Generic unit of work (default)
    * `:agent` - AI agent decision spans
    * `:tool` - Tool/function call observations
    * `:chain` - Links between application steps
    * `:retriever` - RAG/data retrieval steps
    * `:embedding` - Embedding generation
    * `:evaluator` - Evaluation function spans
    * `:guardrail` - Safety/moderation checks

  """
  @type observation_type ::
          :span | :agent | :tool | :chain | :retriever | :embedding | :evaluator | :guardrail

  @typedoc "Valid parent types for a span."
  @type parent :: Langfuse.parent()

  @typedoc """
  A span struct containing all span attributes.

  The `:id` is auto-generated if not provided. The `:start_time` defaults
  to the current UTC time. The `:end_time` is set when `end_span/1` is called.
  """
  @type t :: %__MODULE__{
          id: String.t(),
          trace_id: String.t(),
          trace: Trace.t(),
          root_id: String.t(),
          exported: reference(),
          parent_observation_id: String.t() | nil,
          name: String.t(),
          type: observation_type(),
          start_time: DateTime.t(),
          end_time: DateTime.t() | nil,
          input: term(),
          output: term(),
          metadata: map() | nil,
          level: level() | nil,
          status_message: String.t() | nil,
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
    :start_time,
    :end_time,
    :input,
    :output,
    :metadata,
    :level,
    :status_message,
    :version,
    type: :span
  ]

  @doc """
  Creates a new span.

  The span is created as a child of the given trace, span or generation.
  It is exported once its end time is set. Open handles are node-local and must not be serialized.

  ## Options

    * `:name` - Name of the span (required)
    * `:id` - Custom span ID. Uses secure random hex if not provided.
    * `:type` - Observation type. Defaults to `:span`. See `t:observation_type/0`.
    * `:input` - Input data for the span.
    * `:output` - Output data for the span.
    * `:metadata` - Arbitrary metadata as a map.
    * `:level` - Log level: `:debug`, `:default`, `:warning`, or `:error`.
    * `:status_message` - Status description, useful for errors.
    * `:start_time` - Custom start time. Defaults to `DateTime.utc_now/0`.
    * `:end_time` - End time if already known.
    * `:version` - Application version string.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> span = Langfuse.Span.new(trace, name: "retrieval")
      iex> span.name
      "retrieval"
      iex> span.trace_id
      "0123456789abcdef0123456789abcdef"

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> span = Langfuse.Span.new(trace,
      ...>   name: "process",
      ...>   input: %{query: "test"},
      ...>   level: :debug
      ...> )
      iex> span.input
      %{query: "test"}
      iex> span.level
      :debug

  """
  @spec new(parent(), keyword()) :: t()
  def new(parent, opts) do
    name = Keyword.fetch!(opts, :name)
    id = OTLP.id(opts[:id], 8)
    {trace, root_id, parent_id} = Observation.context(parent, id)

    span = %__MODULE__{
      id: id,
      root_id: root_id,
      exported: :atomics.new(1, []),
      trace_id: trace.id,
      trace: trace,
      parent_observation_id: parent_id,
      name: name,
      type: opts[:type] || :span,
      start_time: opts[:start_time] || trace.root_start_time || DateTime.utc_now(),
      end_time: opts[:end_time],
      input: opts[:input],
      output: opts[:output],
      metadata: opts[:metadata],
      level: opts[:level],
      status_message: opts[:status_message],
      version: opts[:version]
    }

    Observation.export_if_complete(span)
  end

  @doc """
  Updates an existing span locally.

  Only the fields provided in `opts` are updated. Other fields retain
  their current values.

  ## Options

    * `:name` - Updated span name.
    * `:input` - Updated input data.
    * `:output` - Updated output data.
    * `:metadata` - Updated metadata map (replaces existing).
    * `:level` - Updated log level.
    * `:status_message` - Updated status description.
    * `:end_time` - End time. Use `end_span/1` to set automatically.
    * `:version` - Updated version string.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> span = Langfuse.Span.new(trace, name: "process")
      iex> span = Langfuse.Span.update(span, output: %{result: "done"})
      iex> span.output
      %{result: "done"}

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> span = Langfuse.Span.new(trace, name: "process")
      iex> span = Langfuse.Span.update(span,
      ...>   level: :error,
      ...>   status_message: "Failed to process"
      ...> )
      iex> span.level
      :error

  """
  @spec update(t(), keyword()) :: t()
  def update(%__MODULE__{} = span, opts), do: Observation.update(span, opts)

  @doc """
  Ends the span by setting its end time to now.

  This is equivalent to `update(span, end_time: DateTime.utc_now())`.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> span = Langfuse.Span.new(trace, name: "process")
      iex> span.end_time
      nil
      iex> span = Langfuse.Span.end_span(span)
      iex> span.end_time != nil
      true

  """
  @spec end_span(t()) :: t()
  def end_span(%__MODULE__{end_time: time} = ended) when not is_nil(time), do: ended

  def end_span(%__MODULE__{} = span) do
    update(span, end_time: DateTime.utc_now())
  end

  @doc """
  Returns the span ID.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> span = Langfuse.Span.new(trace, name: "process", id: "0123456789abcdef")
      iex> Langfuse.Span.get_id(span)
      "0123456789abcdef"

  """
  @spec get_id(t()) :: String.t()
  def get_id(%__MODULE__{id: id}), do: id

  @doc """
  Returns the trace ID that this span belongs to.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> span = Langfuse.Span.new(trace, name: "process")
      iex> Langfuse.Span.get_trace_id(span)
      "0123456789abcdef0123456789abcdef"

  """
  @spec get_trace_id(t()) :: String.t()
  def get_trace_id(%__MODULE__{trace_id: trace_id}), do: trace_id
end
