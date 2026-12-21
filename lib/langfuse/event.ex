defmodule Langfuse.Event do
  @moduledoc """
  An event represents a point-in-time occurrence within a trace.

  Unlike spans and generations, events have no duration. They mark
  discrete moments such as user actions, errors, milestones, or
  any significant occurrence you want to track.

  ## Creating Events

  Events are created as children of traces or spans:

      trace = Langfuse.trace(name: "user-session")

      event = Langfuse.Event.new(trace,
        name: "button-click",
        input: %{button_id: "submit"}
      )

  ## Use Cases

  Common uses for events include:

    * User interactions (clicks, form submissions)
    * Error occurrences with context
    * State transitions
    * External API calls (when duration isn't important)
    * Logging significant application milestones

  """

  alias Langfuse.{Observation, OTLP, Trace}

  @typedoc "Log level for the observation."
  @type level :: :debug | :default | :warning | :error

  @typedoc "Valid parent types for an event."
  @type parent :: Langfuse.parent()

  @typedoc """
  An event struct containing all event attributes.

  Events are immutable after creation. The `:id` is auto-generated
  if not provided. The `:start_time` defaults to the current UTC time.
  """
  @type t :: %__MODULE__{
          id: String.t(),
          trace_id: String.t(),
          trace: Trace.t(),
          root_id: String.t(),
          parent_observation_id: String.t() | nil,
          name: String.t(),
          start_time: DateTime.t(),
          input: term(),
          output: term(),
          metadata: map() | nil,
          level: level() | nil,
          status_message: String.t() | nil,
          version: String.t() | nil
        }

  @enforce_keys [:id, :trace_id, :trace, :root_id, :name, :start_time]
  defstruct [
    :id,
    :trace_id,
    :trace,
    :root_id,
    :parent_observation_id,
    :name,
    :start_time,
    :input,
    :output,
    :metadata,
    :level,
    :status_message,
    :version
  ]

  @doc """
  Creates a new event.

  The event is created as a child of the given trace, span or generation.
  It is exported immediately.

  Events are immutable after creation; there is no update function.

  ## Options

    * `:name` - Name of the event (required)
    * `:id` - Custom event ID. Uses secure random hex if not provided.
    * `:input` - Input data associated with the event.
    * `:output` - Output data associated with the event.
    * `:metadata` - Arbitrary metadata as a map.
    * `:level` - Log level: `:debug`, `:default`, `:warning`, or `:error`.
    * `:status_message` - Status description.
    * `:start_time` - Event timestamp. Defaults to `DateTime.utc_now/0`.
    * `:version` - Application version string.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> event = Langfuse.Event.new(trace, name: "user-click")
      iex> event.name
      "user-click"
      iex> event.trace_id
      "0123456789abcdef0123456789abcdef"

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> event = Langfuse.Event.new(trace,
      ...>   name: "error",
      ...>   level: :error,
      ...>   input: %{error: "Connection failed"},
      ...>   status_message: "Database unavailable"
      ...> )
      iex> event.level
      :error

  """
  @spec new(parent(), keyword()) :: t()
  def new(parent, opts) do
    name = Keyword.fetch!(opts, :name)
    id = OTLP.id(opts[:id], 8)
    {trace, root_id, parent_id} = Observation.context(parent, id)

    event = %__MODULE__{
      id: id,
      root_id: root_id,
      trace_id: trace.id,
      trace: trace,
      parent_observation_id: parent_id,
      name: name,
      start_time: opts[:start_time] || trace.root_start_time || DateTime.utc_now(),
      input: opts[:input],
      output: opts[:output],
      metadata: opts[:metadata],
      level: opts[:level],
      status_message: opts[:status_message],
      version: opts[:version]
    }

    OTLP.enqueue(event, :event)
    event
  end

  @doc """
  Returns the event ID.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> event = Langfuse.Event.new(trace, name: "click", id: "0123456789abcdef")
      iex> Langfuse.Event.get_id(event)
      "0123456789abcdef"

  """
  @spec get_id(t()) :: String.t()
  def get_id(%__MODULE__{id: id}), do: id

  @doc """
  Returns the trace ID that this event belongs to.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")
      iex> event = Langfuse.Event.new(trace, name: "click")
      iex> Langfuse.Event.get_trace_id(event)
      "0123456789abcdef0123456789abcdef"

  """
  @spec get_trace_id(t()) :: String.t()
  def get_trace_id(%__MODULE__{trace_id: trace_id}), do: trace_id
end
