defmodule Langfuse.Observation do
  @moduledoc false

  alias Langfuse.{Generation, OTLP, Span, Trace}

  @common ~w(name end_time input output metadata level status_message version)a
  @generation @common ++ ~w(model model_parameters completion_start_time usage)a

  def context(%Trace{} = trace, id), do: {trace, id, nil}

  def context(parent, _) when is_struct(parent, Span) or is_struct(parent, Generation) do
    trace = %{parent.trace | input: nil, output: nil, root_start_time: nil}
    {trace, parent.root_id, parent.id}
  end

  def update(%{end_time: nil} = observation, opts) do
    fields =
      case observation do
        %Generation{} -> @generation
        %Span{} -> @common
      end

    changes = for key <- fields, not is_nil(opts[key]), do: {key, opts[key]}
    observation |> struct!(changes) |> export_if_complete()
  end

  def update(_, _), do: raise(ArgumentError, "cannot update an ended observation")

  def export_if_complete(%{end_time: nil} = observation), do: observation

  def export_if_complete(observation) do
    if claim_export(observation.exported) do
      OTLP.enqueue(observation, Map.get(observation, :type, :generation))
    end

    observation
  end

  defp claim_export(ref) do
    :atomics.compare_exchange(ref, 1, 0, 1) == :ok
  rescue
    ArgumentError ->
      reraise ArgumentError,
              [
                message:
                  "open observation handles are local to a live BEAM node; do not serialize them"
              ],
              __STACKTRACE__
  end
end
