defmodule Langfuse.TraceTest do
  use ExUnit.Case, async: true

  alias Langfuse.Trace

  test "validates experiments at creation and update" do
    trace = Trace.new(name: "test")

    for invalid <- [%{}, %{id: "x", name: "test", item_id: " "}, "bad"] do
      assert_raise ArgumentError, ~r/experiment/, fn ->
        Trace.new(name: "test", experiment: invalid)
      end

      assert_raise ArgumentError, ~r/experiment/, fn ->
        Trace.update(trace, experiment: invalid)
      end
    end

    experiment = %{id: "x", name: "test", item_id: "a"}
    assert Trace.update(trace, experiment: experiment).experiment == experiment
    assert_raise ArgumentError, ~r/timestamp/, fn -> Trace.new(name: "test", timestamp: 123) end
  end

  describe "new/1" do
    test "creates a trace with required fields" do
      trace = Trace.new(name: "test-trace")

      assert trace.name == "test-trace"
      assert is_binary(trace.id)
      assert String.length(trace.id) == 32
      assert %DateTime{} = trace.timestamp
    end

    test "creates a trace with optional fields" do
      trace =
        Trace.new(
          name: "test-trace",
          user_id: "user-123",
          session_id: "session-456",
          metadata: %{key: "value"},
          tags: ["prod", "v1"],
          public: true,
          input: %{prompt: "hello"},
          output: %{response: "world"}
        )

      assert trace.name == "test-trace"
      assert trace.user_id == "user-123"
      assert trace.session_id == "session-456"
      assert trace.metadata == %{key: "value"}
      assert trace.tags == ["prod", "v1"]
      assert trace.public == true
      assert trace.input == %{prompt: "hello"}
      assert trace.output == %{response: "world"}
    end

    test "allows custom id" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")

      assert trace.id == "0123456789abcdef0123456789abcdef"
    end

    test "allows custom timestamp" do
      timestamp = ~U[2025-01-15 10:30:00Z]
      trace = Trace.new(name: "test-trace", timestamp: timestamp)

      assert trace.timestamp == timestamp
    end

    test "raises when name is missing" do
      assert_raise KeyError, fn ->
        Trace.new([])
      end
    end
  end

  describe "update/2" do
    test "updates trace fields" do
      trace = Trace.new(name: "original")
      updated = Trace.update(trace, name: "updated", user_id: "user-456")

      assert updated.name == "updated"
      assert updated.user_id == "user-456"
      assert updated.id == trace.id
    end

    test "preserves unchanged fields" do
      trace = Trace.new(name: "test", user_id: "user-123", session_id: "session-456")
      updated = Trace.update(trace, name: "updated")

      assert updated.name == "updated"
      assert updated.user_id == "user-123"
      assert updated.session_id == "session-456"
    end
  end

  describe "get_id/1" do
    test "returns the trace id" do
      trace = Trace.new(name: "test", id: "0123456789abcdef0123456789abcdef")

      assert Trace.get_id(trace) == "0123456789abcdef0123456789abcdef"
    end
  end

  describe "get_session_id/1" do
    test "returns the session id" do
      trace = Trace.new(name: "test", session_id: "session-123")

      assert Trace.get_session_id(trace) == "session-123"
    end

    test "returns nil when no session id" do
      trace = Trace.new(name: "test")

      assert Trace.get_session_id(trace) == nil
    end
  end
end
