defmodule Langfuse.InstrumentationTest do
  use ExUnit.Case, async: false

  import Langfuse.Test.Helpers

  defmodule TestModule do
    use Langfuse.Instrumentation

    @observe name: "throwing"
    def throwing(reason), do: throw(reason)

    def run_private, do: private_op()

    @observe name: "private"
    defp private_op, do: :ok

    @observe name: "add-numbers"
    def add(a, b), do: a + b

    @observe as_type: :generation
    def generate_with_tools do
      result = add(1, 2)
      with_trace("format", do: to_string(result))
    end

    @observe as_type: :generation, model: "test-model"
    def generate(prompt), do: "Response to: #{prompt}"

    @observe capture_input: false
    def secret_op(password), do: String.length(password)

    @observe capture_output: false
    def side_effect(data) do
      send(self(), {:processed, data})
      :ok
    end

    @observe name: "risky-op"
    def risky(should_fail) do
      if should_fail, do: raise("Intentional error")
      :success
    end
  end

  describe "@observe attribute" do
    test "a generation can parent observed functions and with_trace blocks" do
      {"3", events} = capture_events(&TestModule.generate_with_tools/0)
      [add, format, generation] = Enum.map(events, & &1.body)

      for child <- [add, format] do
        assert child.traceId == generation.traceId
        assert child.parentSpanId == generation.spanId
      end
    end

    test "an event on a generation keeps its trace and parent" do
      {generation, [%{body: event}]} =
        capture_events(fn ->
          generation = Langfuse.trace(name: "chat") |> Langfuse.generation(name: "reply")
          Langfuse.event(generation, name: "first-token")
          generation
        end)

      assert event.traceId == generation.trace_id
      assert event.parentSpanId == generation.id
    end

    test "preserves private function visibility" do
      assert {:ok, [%{body: %{name: "private"}}]} = capture_events(&TestModule.run_private/0)
      refute function_exported?(TestModule, :private_op, 0)
    end

    test "traces function calls as spans" do
      {result, events} =
        capture_events(fn ->
          TestModule.add(2, 3)
        end)

      assert result == 5
      assert length(events) == 1

      span_create = Enum.find(events, &(&1.type == "otlp"))
      assert span_create
      assert span_create.body.name == "add-numbers"
      assert attr(span_create.body, "langfuse.observation.output") == "5"
    end

    test "traces generations with model info" do
      {result, events} =
        capture_events(fn ->
          TestModule.generate("Hello")
        end)

      assert result == "Response to: Hello"

      gen_create = Enum.find(events, &(&1.type == "otlp"))
      assert gen_create
      assert attr(gen_create.body, "langfuse.observation.model.name") == "test-model"
    end

    test "respects capture_input: false" do
      {result, events} =
        capture_events(fn ->
          TestModule.secret_op("my-secret-password")
        end)

      assert result == 18

      span_create = Enum.find(events, &(&1.type == "otlp"))
      assert span_create
      assert attr(span_create.body, "langfuse.observation.input") == nil
    end

    test "respects capture_output: false" do
      {result, events} =
        capture_events(fn ->
          TestModule.side_effect("test-data")
        end)

      assert result == :ok
      assert_received {:processed, "test-data"}

      span_update = Enum.find(events, &(&1.type == "otlp"))
      assert span_update
      assert attr(span_update.body, "langfuse.observation.output") == nil
    end

    test "tuple-keyed input cannot replace the application's exception" do
      {_, [%{body: body}]} =
        capture_events(fn ->
          assert_raise RuntimeError, "Intentional error", fn ->
            TestModule.risky(%{{:key, 1} => "secret"})
          end
        end)

      assert attr(body, "langfuse.observation.input") == "[unencodable]"
      assert attr(body, "langfuse.observation.status_message") == "Intentional error"
    end

    test "captures errors with status message" do
      {_events_before, events} =
        capture_events(fn ->
          try do
            TestModule.risky(true)
          rescue
            _ -> :caught
          end
        end)

      span_update = Enum.find(events, &(&1.type == "otlp"))
      assert span_update
      assert attr(span_update.body, "langfuse.observation.level") == "ERROR"
      assert attr(span_update.body, "langfuse.observation.status_message") =~ "Intentional error"
    end

    test "successful operations don't set error level" do
      {result, events} =
        capture_events(fn ->
          TestModule.risky(false)
        end)

      assert result == :success

      span_update = Enum.find(events, &(&1.type == "otlp"))
      assert span_update
      refute attr(span_update.body, "langfuse.observation.level")
    end
  end

  describe "with_trace/2 macro" do
    test "disabled instrumentation bypasses tracing unless a handler is installed" do
      import Langfuse.Instrumentation

      refute Langfuse.Config.enabled?()
      assert with_trace("disabled", [id: "not-a-trace-id"], do: :ok) == :ok

      assert {5, [%{body: %{name: "add-numbers"}}]} =
               capture_events(fn ->
                 Application.put_env(:langfuse, :enabled, false)
                 TestModule.add(2, 3)
               end)
    end

    test "nested calls share a trace and restore the parent after failure and success" do
      import Langfuse.Instrumentation

      {_, events} =
        capture_events(fn ->
          with_trace "outer" do
            assert_raise RuntimeError, fn -> TestModule.risky(true) end
            TestModule.generate("ok")
            TestModule.add(1, 2)
          end

          TestModule.run_private()
        end)

      [failed, generation, sibling, root, next] = Enum.map(events, & &1.body)

      for child <- [failed, generation, sibling] do
        assert child.traceId == root.traceId
        assert child.parentSpanId == root.spanId
      end

      refute next.traceId == root.traceId
      refute next[:parentSpanId]
    end

    test "exports errors and propagates original throws and exits" do
      import Langfuse.Instrumentation

      {_, events} =
        capture_events(fn ->
          assert catch_throw(TestModule.throwing(:halt)) == :halt
          assert catch_exit(with_trace("exiting", do: exit(:shutdown))) == :shutdown
        end)

      assert [%{body: thrown}, %{body: exited}] = events
      refute thrown.traceId == exited.traceId

      for body <- [thrown, exited] do
        assert attr(body, "langfuse.observation.level") == "ERROR"
      end
    end

    test "skips invalid metadata keys without losing valid fields or changing the result" do
      import Langfuse.Instrumentation
      result = %{{:key, 1} => "secret"}
      metadata = Map.merge(result, %{<<255>> => "secret", source: "test"})

      {^result, [%{body: body}]} =
        capture_events(fn -> with_trace("op", [metadata: metadata], do: result) end)

      assert attr(body, "langfuse.observation.metadata.source") == "test"
      assert attr(body, "langfuse.observation.output") == "[unencodable]"
      refute Jason.encode!(body) =~ "secret"
    end

    test "keeps metadata on the observation only" do
      import Langfuse.Instrumentation

      {_, [%{body: body}]} =
        capture_events(fn ->
          with_trace "op", metadata: %{source: "test"} do
            :ok
          end
        end)

      assert attr(body, "langfuse.observation.metadata.source") == "test"
      refute attr(body, "langfuse.trace.metadata.source")
    end

    test "creates trace and span for block" do
      import Langfuse.Instrumentation

      {result, events} =
        capture_events(fn ->
          with_trace "test-block" do
            1 + 1
          end
        end)

      assert result == 2

      trace_create = Enum.find(events, &(&1.type == "otlp"))
      assert trace_create
      assert trace_create.body.name == "test-block"

      span_create = Enum.find(events, &(&1.type == "otlp"))
      assert span_create
      assert span_create.body.name == "test-block"
    end

    test "evaluates the name once and exports a false return value" do
      import Langfuse.Instrumentation

      name = fn ->
        send(self(), :named)
        "block"
      end

      {false, [%{body: body}]} =
        capture_events(fn ->
          with_trace name.() do
            false
          end
        end)

      assert_received :named
      refute_received :named
      assert attr(body, "langfuse.observation.output") == "false"
    end

    test "with_trace/3 accepts options" do
      import Langfuse.Instrumentation

      {result, events} =
        capture_events(fn ->
          with_trace "user-action", user_id: "user-123", tags: ["test"] do
            :done
          end
        end)

      assert result == :done

      trace_create = Enum.find(events, &(&1.type == "otlp"))
      assert trace_create
      assert attr(trace_create.body, "langfuse.user.id") == "user-123"
      assert attr(trace_create.body, "langfuse.trace.tags") == %{values: [%{stringValue: "test"}]}
    end

    @tag :error_test
    test "captures errors in with_trace block" do
      import Langfuse.Instrumentation

      {_result, events} =
        capture_events(fn ->
          assert_raise RuntimeError, "Block failed", fn ->
            with_trace "failing-block" do
              raise "Block failed"
            end
          end
        end)

      span_update = Enum.find(events, &(&1.type == "otlp"))
      assert span_update
      assert attr(span_update.body, "langfuse.observation.level") == "ERROR"
      assert attr(span_update.body, "langfuse.observation.status_message") =~ "Block failed"
    end
  end
end
