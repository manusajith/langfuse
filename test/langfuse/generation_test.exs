defmodule Langfuse.GenerationTest do
  use ExUnit.Case, async: false

  alias Langfuse.{Generation, Span, Trace}
  alias Langfuse.Test.Helpers

  describe "new/2" do
    test "creates a generation from a trace" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      gen = Generation.new(trace, name: "llm-call")

      assert gen.name == "llm-call"
      assert gen.trace_id == "0123456789abcdef0123456789abcdef"
      assert gen.parent_observation_id == nil
      assert is_binary(gen.id)
      assert %DateTime{} = gen.start_time
    end

    test "creates a generation from a span" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      span = Span.new(trace, name: "parent-span", id: "0123456789abcdef")
      gen = Generation.new(span, name: "llm-call")

      assert gen.trace_id == "0123456789abcdef0123456789abcdef"
      assert gen.parent_observation_id == "0123456789abcdef"
    end

    test "creates a generation with model details" do
      trace = Trace.new(name: "test-trace")

      gen =
        Generation.new(trace,
          name: "chat-completion",
          model: "gpt-4",
          model_parameters: %{temperature: 0.7, max_tokens: 1000}
        )

      assert gen.model == "gpt-4"
      assert gen.model_parameters == %{temperature: 0.7, max_tokens: 1000}
    end

    test "creates a generation with input/output" do
      trace = Trace.new(name: "test-trace")

      gen =
        Generation.new(trace,
          name: "chat",
          input: [%{role: "user", content: "Hello"}],
          output: %{role: "assistant", content: "Hi!"}
        )

      assert gen.input == [%{role: "user", content: "Hello"}]
      assert gen.output == %{role: "assistant", content: "Hi!"}
    end

    test "creates a generation with usage" do
      trace = Trace.new(name: "test-trace")

      gen =
        Generation.new(trace,
          name: "chat",
          usage: %{input: 10, output: 20, total: 30}
        )

      assert gen.usage == %{input: 10, output: 20, total: 30}
    end

    test "creates a generation with prompt reference" do
      trace = Trace.new(name: "test-trace")

      gen =
        Generation.new(trace,
          name: "chat",
          prompt_name: "chat-template",
          prompt_version: 2
        )

      assert gen.prompt_name == "chat-template"
      assert gen.prompt_version == 2
    end

    test "raises when name is missing" do
      trace = Trace.new(name: "test-trace")

      assert_raise KeyError, fn ->
        Generation.new(trace, [])
      end
    end
  end

  describe "update/2" do
    test "updates generation fields" do
      trace = Trace.new(name: "test-trace")
      gen = Generation.new(trace, name: "chat", model: "gpt-4")

      updated =
        Generation.update(gen,
          output: %{content: "response"},
          usage: %{input: 10, output: 5, total: 15}
        )

      assert updated.output == %{content: "response"}
      assert updated.usage == %{input: 10, output: 5, total: 15}
      assert updated.id == gen.id
      assert updated.model == "gpt-4"
    end
  end

  describe "end_generation/1" do
    test "sets end_time" do
      trace = Trace.new(name: "test-trace")
      gen = Generation.new(trace, name: "chat")

      assert gen.end_time == nil

      ended = Generation.end_generation(gen)

      assert %DateTime{} = ended.end_time
    end
  end

  describe "get_id/1" do
    test "returns the generation id" do
      trace = Trace.new(name: "test-trace")
      gen = Generation.new(trace, name: "chat", id: "0123456789abcdef")

      assert Generation.get_id(gen) == "0123456789abcdef"
    end
  end

  describe "get_trace_id/1" do
    test "returns the trace id" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      gen = Generation.new(trace, name: "chat")

      assert Generation.get_trace_id(gen) == "0123456789abcdef0123456789abcdef"
    end
  end

  test "propagates context to nested generations and exports the final model response" do
    {gen, []} =
      Helpers.capture_events(fn ->
        Trace.new(name: "chat", user_id: "user", session_id: "session", metadata: %{tier: "pro"})
        |> Span.new(name: "parent")
        |> Generation.new(
          name: "completion",
          model: "gpt-4",
          prompt_name: "hello",
          prompt_version: 2
        )
        |> Generation.update(
          output: %{answer: "yes"},
          usage: %{prompt_tokens: 3, output: 2, total_cost: 0.1}
        )
      end)

    {_, [%{body: body}]} = Helpers.capture_events(fn -> Generation.end_generation(gen) end)
    assert body.parentSpanId == gen.parent_observation_id
    assert body.traceId == gen.trace_id
    assert Helpers.attr(body, "langfuse.session.id") == "session"
    assert Helpers.attr(body, "langfuse.user.id") == "user"
    assert Helpers.attr(body, "langfuse.trace.metadata.tier") == "pro"
    assert Helpers.attr(body, "langfuse.observation.model.name") == "gpt-4"
    assert Helpers.attr(body, "langfuse.observation.prompt.version") == "2"

    assert Jason.decode!(Helpers.attr(body, "langfuse.observation.output")) == %{
             "answer" => "yes"
           }

    assert Jason.decode!(Helpers.attr(body, "langfuse.observation.usage_details")) == %{
             "input" => 3,
             "output" => 2
           }

    assert Jason.decode!(Helpers.attr(body, "langfuse.observation.cost_details")) == %{
             "total" => 0.1
           }
  end
end
