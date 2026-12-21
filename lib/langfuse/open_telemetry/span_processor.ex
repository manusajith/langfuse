defmodule Langfuse.OpenTelemetry.SpanProcessor do
  @moduledoc """
  OpenTelemetry span processor that exports spans to Langfuse.

  Exports one complete v4 observation per sampled, finished span. The processor maps
  GenAI conventions to generations unless the span specifies an observation
  type. Legacy trace I/O is used only as a fallback on the root observation.

      config :opentelemetry, processors: [Langfuse.OpenTelemetry.processor_config()]

  To propagate context, set `langfuse.trace.name`, `langfuse.trace.tags`,
  `langfuse.trace.metadata.<key>`, user/session IDs, version, release or
  environment or supported `langfuse.experiment.*` keys in OTEL baggage before starting the spans. Only use baggage
  for values safe to send across service boundaries.

  Unmapped attributes are dropped by default. Explicitly opt in by exact key:

      Langfuse.OpenTelemetry.processor_config(unmapped_attribute_allowlist: ["http.method"])

  Only allow values safe to send; masking is configurable and may be disabled.
  Experiment fields (including metadata and expected output) and allowlisted
  attributes use the configured masking rules before export.

  Do not also export the same spans directly to Langfuse.
  """

  require Logger
  alias Langfuse.{Ingestion, Masking, OTLP}
  alias Langfuse.OpenTelemetry.AttributeMapper

  @typedoc "Processor configuration options."
  @type config :: %{
          optional(:enabled) => boolean(),
          optional(:filter_fn) => (term() -> boolean()),
          optional(:unmapped_attribute_allowlist) => [String.t()]
        }

  if Code.ensure_loaded?(:otel_span_processor) do
    @behaviour :otel_span_processor
    @baggage_keys ~w(langfuse.user.id user.id langfuse.session.id session.id gen_ai.conversation.id
                   langfuse.trace.name langfuse.trace.tags langfuse.version langfuse.release langfuse.environment)

    require Record

    Record.defrecordp(
      :span,
      Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
    )

    def on_start(ctx, span(attributes: attrs) = record, config) when is_map(ctx) do
      if disabled?(config) do
        record
      else
        existing_keys = MapSet.new(:otel_attributes.map(attrs), fn {key, _} -> to_string(key) end)

        inherited =
          for {key, {value, _}} <- :otel_baggage.get_all(ctx),
              key in @baggage_keys or AttributeMapper.experiment_key?(key) or
                String.starts_with?(key, "langfuse.trace.metadata."),
              not MapSet.member?(existing_keys, key),
              into: %{},
              do: {key, value}

        span(record, attributes: :otel_attributes.set(inherited, attrs))
      end
    rescue
      error in [
        ArgumentError,
        FunctionClauseError,
        BadMapError,
        KeyError,
        Protocol.UndefinedError
      ] ->
        Logger.warning("Langfuse on_start skipped baggage: #{inspect(error.__struct__)}")
        record
    end
  end

  def on_start(_, record, _), do: record

  def on_end(span, config) do
    if not disabled?(config) and sampled?(span) and should_process?(span, config) do
      process_span(normalize_span(span), config)
    else
      true
    end
  rescue
    error ->
      Logger.warning("Langfuse on_end skipped span: #{inspect(error.__struct__)}")
      true
  catch
    kind, _ ->
      Logger.warning("Langfuse on_end skipped span: #{kind}")
      true
  end

  if Code.ensure_loaded?(:otel_span_processor) do
    defp sampled?(span(trace_flags: flags)), do: sampled_flags?(flags)
  end

  defp sampled?(tuple) when tuple_size(tuple) == 13, do: sampled_flags?(elem(tuple, 2))
  defp sampled?(_), do: true
  defp sampled_flags?(flags), do: is_integer(flags) and Bitwise.band(flags, 1) == 1

  def force_flush(_config) do
    Ingestion.flush()
  catch
    :exit, reason -> {:error, reason}
  end

  defp disabled?(config) do
    config[:enabled] == false or Process.get({Ingestion, :exporting}, false)
  end

  defp should_process?(span, config) do
    case config[:filter_fn] do
      nil -> true
      fun when is_function(fun, 1) -> fun.(span) == true
      _ -> true
    end
  end

  if Code.ensure_loaded?(:otel_span_processor) do
    defp normalize_span(
           span(
             trace_id: trace,
             span_id: id,
             parent_span_id: parent,
             name: name,
             kind: kind,
             start_time: start,
             end_time: stop,
             attributes: attrs,
             status: status
           )
         )
         when is_integer(start) and is_integer(stop) do
      {trace, id, parent, name, kind, :opentelemetry.timestamp_to_nano(start),
       :opentelemetry.timestamp_to_nano(stop), :otel_attributes.map(attrs), status}
    end
  end

  defp normalize_span({trace, id, parent, name, kind, start, stop, attrs, _, _, status, _}) do
    {trace, id, parent, name, kind, start, stop, attrs, status}
  end

  defp normalize_span({trace, id, _, _, parent, name, kind, start, stop, attrs, _, _, status}) do
    {trace, id, parent, name, kind, start, stop, attrs, status}
  end

  defp normalize_span(_), do: nil

  @kinds %{internal: 1, server: 2, client: 3, producer: 4, consumer: 5}

  defguardp valid_span_id(id) when is_integer(id) and id in 1..0xFFFFFFFFFFFFFFFF
  defguardp valid_time(time) when (is_integer(time) and time > 0) or is_struct(time, DateTime)

  defp process_span({trace, id, parent, name, kind, start, stop, attrs, status}, config)
       when trace in 1..0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF and valid_span_id(id) and
              (parent in [nil, :undefined, 0] or valid_span_id(parent)) and
              valid_time(start) and valid_time(stop) and is_map(attrs) do
    root? = parent in [nil, :undefined, 0]
    name = to_string(name)
    mapped = AttributeMapper.map_attributes(attrs, config[:unmapped_attribute_allowlist])
    {status, mapped} = status(status, mapped)

    attributes =
      mapped
      |> Map.put(:root?, root?)
      |> Map.put_new(:trace_name, if(root?, do: name))
      |> Map.put_new_lazy(:observation_type, fn -> inferred_type(mapped, attrs) end)
      |> OTLP.observation_attributes(mask_extras(mapped[:extra_attributes]))

    span = %{
      traceId: hex(trace, 32),
      spanId: hex(id, 16),
      name: name,
      kind: Map.get(@kinds, kind, 1),
      startTimeUnixNano: nanos(start),
      endTimeUnixNano: nanos(stop),
      status: status,
      attributes: attributes
    }

    span = if root?, do: span, else: Map.put(span, :parentSpanId, hex(parent, 16))
    Ingestion.enqueue(%{type: "otlp", scope: "langfuse-elixir", body: span})
    true
  end

  defp process_span(_, _) do
    Logger.warning("Langfuse on_end skipped invalid span")
    true
  end

  defp mask_extras(nil), do: %{}

  defp mask_extras(extras) do
    extras
    |> Enum.group_by(fn {key, _} -> metadata_prefix(key) end)
    |> Enum.reduce(%{}, &mask_group/2)
  end

  defp mask_group({prefix, entries}, acc) do
    values =
      Map.new(entries, fn {key, value} -> {String.replace_prefix(key, prefix, ""), value} end)

    case Masking.mask(values) do
      masked when is_map(masked) and not is_struct(masked) ->
        for {key, value} <- masked,
            Map.has_key?(values, key),
            into: acc,
            do: {prefix <> key, value}

      _ ->
        acc
    end
  end

  defp metadata_prefix("langfuse.experiment.metadata." <> _), do: "langfuse.experiment.metadata."

  defp metadata_prefix("langfuse.experiment.item.metadata." <> _),
    do: "langfuse.experiment.item.metadata."

  defp metadata_prefix(_), do: ""

  defp inferred_type(%{model: _}, _), do: "generation"

  defp inferred_type(_, raw) do
    if Enum.any?(raw, fn {key, _} -> String.starts_with?(to_string(key), ["gen_ai.", "llm."]) end),
       do: "generation",
       else: "span"
  end

  defp status({:status, :ok, _}, attrs), do: {%{code: 1}, attrs}

  defp status({:status, :error, message}, attrs) do
    attrs = Map.put(attrs, :level, "ERROR")

    if message in [nil, :undefined, ""] do
      {%{code: 2}, attrs}
    else
      message = to_string(message)
      {%{code: 2, message: Masking.mask(message)}, Map.put(attrs, :status_message, message)}
    end
  end

  defp status(_, attrs), do: {%{code: 0}, attrs}

  defp hex(id, width),
    do: id |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")

  defp nanos(%DateTime{} = time), do: time |> DateTime.to_unix(:nanosecond) |> nanos()
  defp nanos(time), do: Integer.to_string(time)
end
