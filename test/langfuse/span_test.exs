defmodule Langfuse.SpanTest do
  use ExUnit.Case, async: false

  alias Langfuse.{Span, Trace}
  alias Langfuse.Test.Helpers

  test "explicit trace time defaults only roots and child context drops root payloads" do
    assert byte_size(Helpers.mock_trace().id) == 32
    time = ~U[2025-01-01 00:00:00Z]
    trace = Trace.new(name: "test", timestamp: time, input: "big", output: "big")
    root = Span.new(trace, name: "root")
    assert root.start_time == time

    assert Span.new(trace, name: "other", start_time: DateTime.add(time, 1)).start_time ==
             DateTime.add(time, 1)

    child = Langfuse.generation(root, name: "child")
    refute child.trace.input
    refute child.trace.output
    refute child.start_time == time
  end

  test "expired handle gives an actionable error" do
    span = Span.new(Trace.new(name: "test"), name: "root")
    assert_raise ArgumentError, ~r/local/, fn -> Span.end_span(%{span | exported: make_ref()}) end
  end

  describe "new/2" do
    test "creates a span from a trace" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      span = Span.new(trace, name: "test-span")

      assert span.name == "test-span"
      assert span.trace_id == "0123456789abcdef0123456789abcdef"
      assert span.parent_observation_id == nil
      assert is_binary(span.id)
      assert %DateTime{} = span.start_time
    end

    test "creates a span from a parent span" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      parent_span = Span.new(trace, name: "parent", id: "0123456789abcdef")
      child_span = Span.new(parent_span, name: "child")

      assert child_span.name == "child"
      assert child_span.trace_id == "0123456789abcdef0123456789abcdef"
      assert child_span.parent_observation_id == "0123456789abcdef"
    end

    test "creates a span with optional fields" do
      trace = Trace.new(name: "test-trace")

      span =
        Span.new(trace,
          name: "test-span",
          input: %{query: "test"},
          output: %{results: []},
          metadata: %{key: "value"},
          level: :warning,
          status_message: "in progress"
        )

      assert span.input == %{query: "test"}
      assert span.output == %{results: []}
      assert span.metadata == %{key: "value"}
      assert span.level == :warning
      assert span.status_message == "in progress"
    end

    test "allows custom id" do
      trace = Trace.new(name: "test-trace")
      span = Span.new(trace, name: "test-span", id: "0123456789abcdef")

      assert span.id == "0123456789abcdef"
    end

    test "raises when name is missing" do
      trace = Trace.new(name: "test-trace")

      assert_raise KeyError, fn ->
        Span.new(trace, [])
      end
    end
  end

  describe "update/2" do
    test "updates span fields" do
      trace = Trace.new(name: "test-trace")
      span = Span.new(trace, name: "test-span")

      updated =
        Span.update(span,
          output: %{result: "done"},
          status_message: "completed"
        )

      assert updated.output == %{result: "done"}
      assert updated.status_message == "completed"
      assert updated.id == span.id
    end

    test "preserves unchanged fields" do
      trace = Trace.new(name: "test-trace")
      span = Span.new(trace, name: "test-span", input: %{query: "test"})
      updated = Span.update(span, output: %{result: "done"})

      assert updated.input == %{query: "test"}
      assert updated.output == %{result: "done"}
    end
  end

  describe "end_span/1" do
    test "sets end_time" do
      trace = Trace.new(name: "test-trace")
      span = Span.new(trace, name: "test-span")

      assert span.end_time == nil

      ended = Span.end_span(span)

      assert %DateTime{} = ended.end_time
    end
  end

  describe "get_id/1" do
    test "returns the span id" do
      trace = Trace.new(name: "test-trace")
      span = Span.new(trace, name: "test-span", id: "0123456789abcdef")

      assert Span.get_id(span) == "0123456789abcdef"
    end
  end

  describe "get_trace_id/1" do
    test "returns the trace id" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      span = Span.new(trace, name: "test-span")

      assert Span.get_trace_id(span) == "0123456789abcdef0123456789abcdef"
    end
  end

  test "ending separate copies of the same observation exports once, even across processes" do
    trace = Trace.new(name: "request")

    for observation <- [
          Langfuse.span(trace, name: "span"),
          Langfuse.generation(trace, name: "llm")
        ] do
      {_, events} =
        Helpers.capture_events(fn ->
          tasks = for _ <- 1..3, do: Task.async(fn -> Langfuse.end_observation(observation) end)
          Task.await_many(tasks)
        end)

      assert [%{body: %{spanId: id}}] = events
      assert id == observation.id
    end
  end

  test "only completed spans are exported; ending an ended span is a no-op" do
    {span, []} =
      Helpers.capture_events(fn ->
        Trace.new(name: "local") |> Span.new(name: "work") |> Span.update(output: "ok")
      end)

    {ended, [%{type: "otlp", body: body}]} =
      Helpers.capture_events(fn -> span |> Span.end_span() |> Span.end_span() end)

    assert body.spanId == ended.id
    assert byte_size(body.spanId) == 16
    assert String.to_integer(body.endTimeUnixNano) >= String.to_integer(body.startTimeUnixNano)
    assert Helpers.attr(body, "langfuse.observation.output") == "ok"
  end

  for type <- [:span, :agent, :tool, :chain, :retriever, :embedding, :evaluator, :guardrail] do
    test "exports #{type} with level and version" do
      {_, [%{body: body}]} =
        Helpers.capture_events(fn ->
          Trace.new(name: "test")
          |> Span.new(
            name: "op",
            type: unquote(type),
            level: :warning,
            version: "1.2.3",
            end_time: DateTime.utc_now()
          )
        end)

      assert Helpers.attr(body, "langfuse.observation.type") == to_string(unquote(type))
      assert Helpers.attr(body, "langfuse.observation.level") == "WARNING"
      assert Helpers.attr(body, "langfuse.version") == "1.2.3"
    end
  end

  test "experiment identity follows nested observations; expected output stays on the root" do
    {_, [%{body: child}, %{body: root}]} =
      Helpers.capture_events(fn ->
        trace =
          Trace.new(
            name: "eval",
            experiment: %{
              id: "run",
              name: "baseline",
              dataset_id: "dataset",
              item_id: "item",
              description: "demo",
              item_metadata: %{case: 1},
              expected_output: %{answer: 42}
            }
          )

        parent = Span.new(trace, name: "item")
        Langfuse.event(parent, name: "step")
        Span.end_span(parent)
      end)

    for body <- [root, child] do
      assert Helpers.attr(body, "langfuse.experiment.item.root_observation_id") == root.spanId
      assert Helpers.attr(body, "langfuse.experiment.item.id") == "item"
      assert Helpers.attr(body, "langfuse.experiment.id") == "run"
    end

    assert Jason.decode!(Helpers.attr(root, "langfuse.experiment.item.expected_output")) == %{
             "answer" => 42
           }

    assert Helpers.attr(root, "langfuse.experiment.description") == "demo"
    assert Helpers.attr(root, "langfuse.experiment.item.metadata.case") == "1"
    refute Helpers.attr(child, "langfuse.experiment.item.metadata.case")
    refute Helpers.attr(child, "langfuse.experiment.item.expected_output")
  end

  test "invalid custom IDs are rejected before export" do
    assert_raise ArgumentError, fn -> Trace.new(name: "invalid", id: "bad") end

    assert_raise ArgumentError, fn ->
      Span.new(Trace.new(name: "test"), name: "bad", id: "0000000000000000")
    end
  end
end
