defmodule Langfuse.OTLP do
  @moduledoc false
  alias Langfuse.{Config, Generation, Ingestion, Masking}

  def id(nil, bytes), do: :crypto.strong_rand_bytes(bytes) |> Base.encode16(case: :lower)

  def id(value, bytes) do
    with true <- is_binary(value) and byte_size(value) == bytes * 2,
         {:ok, raw} <- Base.decode16(value, case: :mixed),
         true <- :binary.decode_unsigned(raw) != 0 do
      String.downcase(value)
    else
      _ -> raise ArgumentError, "expected a nonzero #{bytes * 2}-digit hexadecimal OTLP ID"
    end
  end

  def capture_enabled? do
    Config.enabled?() or is_function(Application.get_env(:langfuse, :event_handler), 1)
  end

  def enqueue(observation, type) do
    if capture_enabled?(), do: do_enqueue(observation, type), else: :ok
  end

  defp do_enqueue(observation, type) do
    span = %{
      traceId: observation.trace_id,
      spanId: observation.id,
      name: observation.name,
      kind: 1,
      startTimeUnixNano: nanos(observation.start_time),
      endTimeUnixNano: nanos(Map.get(observation, :end_time, observation.start_time)),
      attributes: native_attributes(observation, type)
    }

    span =
      if observation.parent_observation_id do
        Map.put(span, :parentSpanId, observation.parent_observation_id)
      else
        span
      end

    Ingestion.enqueue(%{type: "otlp", body: span})
  end

  defp nanos(time), do: time |> DateTime.to_unix(:nanosecond) |> Integer.to_string()

  defp native_attributes(obs, type) do
    trace = obs.trace

    obs
    |> Map.from_struct()
    |> Map.merge(%{
      trace_name: trace.name,
      trace_metadata: trace.metadata,
      tags: trace.tags,
      public: trace.public,
      user_id: trace.user_id,
      session_id: trace.session_id,
      release: trace.release,
      version: obs.version || trace.version,
      observation_type: to_string(type),
      root?: is_nil(obs.parent_observation_id),
      trace_input: trace.input,
      trace_output: trace.output,
      level: obs.level && String.upcase(to_string(obs.level))
    })
    |> generation_attributes()
    |> observation_attributes(experiment_attributes(obs, trace.experiment))
  end

  defp io_value(attrs, key, fallback) do
    if attrs[:root?] && is_nil(attrs[key]), do: attrs[fallback], else: attrs[key]
  end

  def observation_attributes(attrs, extra \\ %{}) do
    %{
      "langfuse.trace.name" => attrs[:trace_name],
      "langfuse.trace.tags" => attrs[:tags],
      "langfuse.trace.public" => attrs[:public],
      "langfuse.user.id" => attrs[:user_id],
      "langfuse.session.id" => attrs[:session_id],
      "langfuse.release" => attrs[:release],
      "langfuse.version" => attrs[:version],
      "langfuse.environment" => attrs[:environment] || Config.get(:environment),
      "langfuse.observation.type" => attrs[:observation_type],
      "langfuse.observation.input" => mask(io_value(attrs, :input, :trace_input)),
      "langfuse.observation.output" => mask(io_value(attrs, :output, :trace_output)),
      "langfuse.observation.level" => attrs[:level],
      "langfuse.observation.status_message" => mask(attrs[:status_message]),
      "langfuse.observation.model.name" => attrs[:model],
      "langfuse.observation.model.parameters" => mask(attrs[:model_parameters]),
      "langfuse.observation.prompt.name" => attrs[:prompt_name],
      "langfuse.observation.prompt.version" => attrs[:prompt_version],
      "langfuse.observation.completion_start_time" => attrs[:completion_start_time],
      "langfuse.observation.usage_details" => attrs[:usage],
      "langfuse.observation.cost_details" => attrs[:cost]
    }
    |> Map.merge(extra)
    |> metadata("langfuse.trace.metadata.", attrs[:trace_metadata])
    |> metadata("langfuse.observation.metadata.", attrs[:metadata])
    |> attributes()
  end

  defp mask(nil), do: nil

  defp mask(value) do
    Masking.mask(value)
  rescue
    _ -> "[unencodable]"
  end

  defp experiment_attributes(_, nil), do: %{}

  defp experiment_attributes(obs, experiment) do
    attrs =
      %{
        "langfuse.experiment.id" => experiment.id,
        "langfuse.experiment.name" => experiment.name,
        "langfuse.experiment.dataset.id" => experiment[:dataset_id],
        "langfuse.experiment.item.id" => experiment.item_id,
        "langfuse.experiment.item.version" => experiment[:item_version],
        "langfuse.experiment.item.root_observation_id" => obs.root_id
      }
      |> metadata("langfuse.experiment.metadata.", experiment[:metadata])

    if obs.id == obs.root_id do
      attrs
      |> Map.put("langfuse.experiment.description", mask(experiment[:description]))
      |> metadata("langfuse.experiment.item.metadata.", experiment[:item_metadata])
      |> Map.put(
        "langfuse.experiment.item.expected_output",
        mask(experiment[:expected_output])
      )
    else
      attrs
    end
  end

  defp metadata(attrs, _, nil), do: attrs

  defp metadata(attrs, prefix, values) do
    case mask(values) do
      map when is_map(map) and not is_struct(map) ->
        for {key, value} <- map,
            is_atom(key) or is_binary(key) or is_number(key),
            name = to_string(key),
            String.valid?(name),
            into: attrs,
            do: {prefix <> name, text(value)}

      _ ->
        attrs
    end
  end

  defp generation_attributes(%{model: _} = gen) do
    usage = Generation.format_usage(gen.usage) || %{}

    costs =
      %{input: usage[:inputCost], output: usage[:outputCost], total: usage[:totalCost]}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    counts = Map.drop(usage, [:inputCost, :outputCost, :totalCost, :unit])

    Map.merge(gen, %{
      completion_start_time:
        gen.completion_start_time && DateTime.to_iso8601(gen.completion_start_time),
      usage: if(map_size(counts) > 0, do: counts),
      cost: if(map_size(costs) > 0, do: costs)
    })
  end

  defp generation_attributes(attrs), do: attrs

  defp attributes(map) do
    for {key, value} <- map, not is_nil(value) do
      encoded =
        case key do
          "langfuse.observation.input" -> %{stringValue: text(value)}
          "langfuse.observation.output" -> %{stringValue: text(value)}
          "langfuse.experiment.item.expected_output" -> %{stringValue: text(value)}
          _ -> any_value(value)
        end

      %{key: to_string(key), value: encoded}
    end
  end

  defp any_value(value) when is_boolean(value), do: %{boolValue: value}
  defp any_value(value) when is_integer(value), do: %{intValue: to_string(value)}
  defp any_value(value) when is_float(value), do: %{doubleValue: value}

  defp any_value(values) when is_list(values),
    do: %{arrayValue: %{values: Enum.map(values, &any_value/1)}}

  defp any_value(value), do: %{stringValue: text(value)}

  defp normalize_tuples(value) when is_tuple(value), do: normalize_tuples(Tuple.to_list(value))
  defp normalize_tuples(value) when is_list(value), do: Enum.map(value, &normalize_tuples/1)

  defp normalize_tuples(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {k, v} -> {k, normalize_tuples(v)} end)

  defp normalize_tuples(value), do: value

  defp text(value) when is_binary(value) do
    if String.valid?(value), do: value, else: "[unencodable]"
  end

  defp text(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)

  defp text(value) do
    value |> normalize_tuples() |> Jason.encode!()
  rescue
    _ -> "[unencodable]"
  end
end
