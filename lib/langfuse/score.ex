defmodule Langfuse.Score do
  @moduledoc """
  Attach evaluation scores to traces and observations.

  Scores are evaluation metrics that enable quality tracking, filtering,
  and analysis in the Langfuse dashboard. They can be attached to traces,
  spans, or generations.

  ## Score Types

  Langfuse supports five score types:

    * **Numeric** - Floating point values for quantitative metrics
      (e.g., 0.0 to 1.0 for quality scores, 1-5 for ratings)

    * **Categorical** - String values from a predefined set
      (e.g., "positive", "negative", "neutral" for sentiment)

    * **Text** - Free text (1–500 characters)
    * **Correction** - Corrected output as a string
    * **Boolean** - True/false values for binary classifications
      (e.g., hallucination detection, relevance checks)

  ## Creating Scores

  Scores are created via `Langfuse.score/2`:

      trace = Langfuse.trace(name: "chat")

      Langfuse.score(trace, name: "quality", value: 0.85)

      Langfuse.score(trace,
        name: "sentiment",
        string_value: "positive",
        data_type: :categorical
      )

  ## Type Inference

  If `:data_type` is not specified, it is inferred:

    * If `:string_value` is present, type is `:categorical`
    * If `:value` is a boolean, type is `:boolean`
    * Otherwise, type is `:numeric`

  ## Score Configurations

  Scores can reference a predefined configuration via `:config_id`,
  which defines allowed values, ranges, and metadata in Langfuse.

  """

  alias Langfuse.{Generation, Ingestion, Span, Trace}

  @typedoc "Score data type classification."
  @type data_type :: :numeric | :categorical | :boolean | :text | :correction

  @typedoc "Valid targets for scoring: traces, spans, generations, or trace IDs."
  @type target :: Trace.t() | Span.t() | Generation.t() | String.t()

  @doc """
  Creates a score and enqueues it for ingestion.

  The score is attached to the given target (trace, span, or generation)
  and immediately queued for asynchronous delivery to Langfuse.

  ## Options

    * `:name` - Score name (required). Examples: "accuracy", "relevance".
    * `:value` - Numeric value for numeric or boolean scores.
    * `:string_value` - String value for categorical, text or correction scores.
    * `:timestamp` - Creation `DateTime` (defaults to now).
    * `:data_type` - Score type: `:numeric`, `:categorical`, `:boolean`, `:text` or `:correction`.
      Auto-inferred from values if not provided.
    * `:comment` - Free-text comment or reasoning for the score.
    * `:id` - Custom score ID. Reuse both ID and timestamp for updates.
    * `:config_id` - Score configuration reference. Not allowed for corrections.
    * `:metadata` - Arbitrary metadata map for additional context.

  ## Examples

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> Langfuse.Score.create(trace, name: "quality", value: 0.95)
      :ok

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> Langfuse.Score.create(trace,
      ...>   name: "sentiment",
      ...>   string_value: "positive",
      ...>   data_type: :categorical
      ...> )
      :ok

      iex> trace = Langfuse.Trace.new(name: "test")
      iex> Langfuse.Score.create(trace,
      ...>   name: "factual",
      ...>   value: true,
      ...>   data_type: :boolean,
      ...>   comment: "Verified against source"
      ...> )
      :ok

  """
  @spec create(target(), keyword()) :: :ok | {:error, term()}
  def create(target, opts) do
    enqueue(subject(target), opts)
  end

  @doc """
  Creates a score for a session.

  Session scores evaluate the entire session rather than individual
  traces or observations.

  ## Options

    * `:name` - Score name (required).
    * `:value` - Numeric value for numeric or boolean scores.
    * `:string_value` - String value for categorical or text scores.
    * `:timestamp` - Creation `DateTime` (defaults to now).
    * `:data_type` - `:numeric`, `:categorical`, `:boolean` or `:text`. Corrections require a trace or observation.
    * `:comment` - Free-text comment or reasoning.
    * `:id` - Custom score ID.
    * `:config_id` - Score configuration reference.
    * `:metadata` - Arbitrary metadata map for additional context.

  ## Examples

      iex> Langfuse.Score.score_session("session-123", name: "satisfaction", value: 4.5)
      :ok

  """
  @spec score_session(String.t(), keyword()) :: :ok | {:error, term()}
  def score_session(session_id, opts) when is_binary(session_id) do
    enqueue(%{sessionId: session_id}, opts)
  end

  defp enqueue(subject, opts) do
    name = Keyword.fetch!(opts, :name)
    type = Keyword.get_lazy(opts, :data_type, fn -> infer_data_type(opts) end)

    value =
      if type in [:categorical, :text, :correction] do
        Keyword.get(opts, :string_value, opts[:value])
      else
        opts[:value]
      end

    with :ok <- validate_context(type, subject, opts[:config_id]),
         {:ok, value} <- normalize_value(type, value),
         {:ok, timestamp} <- timestamp(opts[:timestamp]) do
      score =
        subject
        |> Map.merge(%{
          id: opts[:id] || generate_id(),
          name: name,
          value: value,
          timestamp: timestamp,
          dataType: String.upcase(Atom.to_string(type))
        })
        |> maybe_put(:comment, Langfuse.Masking.mask(opts[:comment]))
        |> maybe_put(:configId, opts[:config_id])
        |> maybe_put(:metadata, metadata(opts[:metadata]))
        |> maybe_put(:environment, Langfuse.Config.get(:environment))

      Ingestion.enqueue(%{
        id: generate_id(),
        type: "score-create",
        timestamp: timestamp,
        body: score
      })
    end
  end

  defp validate_context(:correction, %{sessionId: _}, _), do: {:error, :invalid_score}
  defp validate_context(:correction, _, id) when not is_nil(id), do: {:error, :invalid_score}
  defp validate_context(_, _, _), do: :ok

  defp metadata(value) do
    case Langfuse.Masking.mask(value) do
      map when is_map(map) and not is_struct(map) -> map
      _ -> nil
    end
  end

  defp timestamp(nil), do: timestamp(DateTime.utc_now())
  defp timestamp(%DateTime{} = dt), do: {:ok, DateTime.to_iso8601(dt)}
  defp timestamp(_), do: {:error, :invalid_timestamp}

  defp subject(%Trace{} = trace), do: %{traceId: trace.id}
  defp subject(trace_id) when is_binary(trace_id), do: %{traceId: trace_id}

  defp subject(obs) when is_struct(obs, Span) or is_struct(obs, Generation) do
    maybe_put(%{traceId: obs.trace_id}, :observationId, obs.id)
  end

  defp infer_data_type(opts) do
    cond do
      Keyword.has_key?(opts, :string_value) -> :categorical
      is_boolean(opts[:value]) -> :boolean
      true -> :numeric
    end
  end

  defp normalize_value(:numeric, n) when is_number(n), do: {:ok, n}
  defp normalize_value(:boolean, b) when b in [true, 1, 1.0], do: {:ok, 1}
  defp normalize_value(:boolean, b) when b in [false, 0, 0.0], do: {:ok, 0}

  defp normalize_value(type, value) when type in [:text, :correction] and is_binary(value) do
    if String.valid?(value),
      do: validate_string(type, Langfuse.Masking.mask(value)),
      else: {:error, :invalid_score}
  end

  defp normalize_value(:categorical, value), do: validate_string(:categorical, value)
  defp normalize_value(_, _), do: {:error, :invalid_score}

  defp validate_string(type, value) do
    if is_binary(value) and String.valid?(value) and
         (type != :text or
            byte_size(:unicode.characters_to_binary(value, :utf8, :utf16)) in 2..1000),
       do: {:ok, value},
       else: {:error, :invalid_score}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp generate_id do
    Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
  end
end
