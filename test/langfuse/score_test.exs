defmodule Langfuse.ScoreTest do
  use ExUnit.Case, async: false

  alias Langfuse.{Generation, Score, Span, Trace}
  import Langfuse.Test.Helpers

  test "session corrections never enter the batch" do
    opts = [name: "fix", data_type: :correction, value: "corrected"]

    assert {{:error, :invalid_score}, []} =
             capture_events(fn -> Score.score_session("s", opts) end)
  end

  describe "free-text masking" do
    setup do
      previous = Application.get_env(:langfuse, :masking, [])
      on_exit(fn -> Application.put_env(:langfuse, :masking, previous) end)
      :ok
    end

    test "rejects invalid masked values before enqueue" do
      for {type, masked} <- [
            text: "",
            text: String.duplicate("😀", 251),
            correction: nil,
            correction: <<255>>
          ] do
        Application.put_env(:langfuse, :masking, enabled: true, mask_fn: fn _ -> masked end)

        assert {{:error, :invalid_score}, []} =
                 capture_events(fn ->
                   Score.create("trace", name: "feedback", data_type: type, value: "valid")
                 end)
      end
    end

    test "masks text and corrections without changing category labels" do
      Application.put_env(:langfuse, :masking, enabled: true)
      email = "user@example.com"

      {_, [text, correction, category]} =
        capture_events(fn ->
          Score.score_session("s", name: "feedback", data_type: :text, value: email)
          Score.create("trace", name: "fix", data_type: :correction, string_value: email)
          Score.create("trace", name: "label", string_value: email)
        end)

      assert text.body.value == "[MASKED_EMAIL]"
      assert correction.body.value == "[MASKED_EMAIL]"
      assert category.body.value == email
    end
  end

  test "corrections with a score configuration never enter the batch" do
    opts = [name: "fix", data_type: :correction, value: "corrected", config_id: "config"]

    assert {{:error, :invalid_score}, []} = capture_events(fn -> Score.create("trace", opts) end)
  end

  test "invalid values and timestamps never enter the batch" do
    {_, events} =
      capture_events(fn ->
        for {type, value} <- [
              boolean: "yes",
              numeric: nil,
              categorical: 3,
              text: "",
              text: String.duplicate("x", 501),
              unknown: 0
            ] do
          assert {:error, :invalid_score} =
                   Score.create("trace", name: "test", data_type: type, value: value)
        end

        assert {:error, :invalid_timestamp} =
                 Score.score_session("s", name: "test", value: 1, timestamp: "bad")
      end)

    assert events == []
  end

  test "score bodies preserve creation time for updates and omit non-object metadata" do
    timestamp = ~U[2026-01-01 01:02:03Z]

    {_, [a, b]} =
      capture_events(fn ->
        assert :ok =
                 Score.create("trace",
                   name: "feedback",
                   data_type: :text,
                   value: "ok",
                   timestamp: timestamp,
                   metadata: "invalid"
                 )

        assert :ok =
                 Score.create("trace", name: "fix", data_type: :correction, value: "corrected")
      end)

    assert a.body.timestamp == DateTime.to_iso8601(timestamp)
    assert a.body.dataType == "TEXT"
    refute Map.has_key?(a.body, :metadata)
    assert b.body.timestamp == b.timestamp
    assert b.body.dataType == "CORRECTION"
  end

  describe "create/2" do
    test "creates a numeric score on a trace" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      result = Score.create(trace, name: "quality", value: 0.85)

      assert result == :ok
    end

    test "creates a numeric score on a span" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      span = Span.new(trace, name: "test-span", id: "0123456789abcdef")
      result = Score.create(span, name: "relevance", value: 0.9)

      assert result == :ok
    end

    test "creates a numeric score on a generation" do
      trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")
      gen = Generation.new(trace, name: "llm-call", id: "0123456789abcdef")
      result = Score.create(gen, name: "accuracy", value: 0.75)

      assert result == :ok
    end

    test "creates a categorical score" do
      trace = Trace.new(name: "test-trace")

      result =
        Score.create(trace,
          name: "sentiment",
          string_value: "positive",
          data_type: :categorical
        )

      assert result == :ok
    end

    test "creates a boolean score" do
      trace = Trace.new(name: "test-trace")

      result =
        Score.create(trace,
          name: "hallucination",
          value: false,
          data_type: :boolean
        )

      assert result == :ok
    end

    test "creates a boolean score with numeric value" do
      trace = Trace.new(name: "test-trace")

      result =
        Score.create(trace,
          name: "factual",
          value: 1,
          data_type: :boolean
        )

      assert result == :ok
    end

    test "creates a score with comment" do
      trace = Trace.new(name: "test-trace")

      result =
        Score.create(trace,
          name: "feedback",
          value: 5,
          comment: "Excellent response"
        )

      assert result == :ok
    end

    test "creates a score using trace_id string" do
      result = Score.create("0123456789abcdef0123456789abcdef", name: "quality", value: 0.8)

      assert result == :ok
    end

    test "infers numeric data type when value is provided" do
      trace = Trace.new(name: "test-trace")
      result = Score.create(trace, name: "score", value: 42.5)

      assert result == :ok
    end

    test "infers categorical data type when string_value is provided" do
      trace = Trace.new(name: "test-trace")
      result = Score.create(trace, name: "category", string_value: "good")

      assert result == :ok
    end

    test "infers boolean data type when value is boolean" do
      trace = Trace.new(name: "test-trace")
      result = Score.create(trace, name: "passed", value: true)

      assert result == :ok
    end

    test "raises when name is missing" do
      trace = Trace.new(name: "test-trace")

      assert_raise KeyError, fn ->
        Score.create(trace, value: 0.5)
      end
    end
  end

  describe "score_session/2" do
    test "creates a score for a session" do
      result = Score.score_session("session-123", name: "satisfaction", value: 4.5)

      assert result == :ok
    end

    test "creates a categorical session score" do
      result =
        Score.score_session("session-123",
          name: "outcome",
          string_value: "converted",
          data_type: :categorical
        )

      assert result == :ok
    end

    test "creates a boolean session score" do
      result =
        Score.score_session("session-123",
          name: "goal_achieved",
          value: true,
          data_type: :boolean
        )

      assert result == :ok
    end
  end

  describe "event body verification" do
    test "creates score with metadata" do
      {_result, events} =
        capture_events(fn ->
          trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")

          Score.create(trace,
            name: "quality",
            value: 0.9,
            metadata: %{evaluator: "gpt-4", prompt_version: 3}
          )
        end)

      score_event = Enum.find(events, &(&1.type == "score-create"))
      assert score_event != nil
      assert score_event.body.metadata == %{evaluator: "gpt-4", prompt_version: 3}
    end

    test "session score includes sessionId in body" do
      {_result, events} =
        capture_events(fn ->
          Score.score_session("session-456", name: "satisfaction", value: 5)
        end)

      score_event = Enum.find(events, &(&1.type == "score-create"))
      assert score_event != nil
      assert score_event.body.sessionId == "session-456"
    end

    test "session score includes metadata" do
      {_result, events} =
        capture_events(fn ->
          Score.score_session("session-789",
            name: "completion",
            value: 1,
            data_type: :boolean,
            metadata: %{reason: "user_completed_goal"}
          )
        end)

      score_event = Enum.find(events, &(&1.type == "score-create"))
      assert score_event != nil
      assert score_event.body.sessionId == "session-789"
      assert score_event.body.metadata == %{reason: "user_completed_goal"}
    end

    test "score includes all expected fields" do
      {_result, events} =
        capture_events(fn ->
          trace = Trace.new(name: "test-trace", id: "0123456789abcdef0123456789abcdef")

          Score.create(trace,
            name: "accuracy",
            value: 0.95,
            comment: "Very accurate",
            id: "score-custom-id",
            config_id: "config-123",
            metadata: %{version: 1}
          )
        end)

      score_event = Enum.find(events, &(&1.type == "score-create"))
      assert score_event != nil

      body = score_event.body
      assert body.id == "score-custom-id"
      assert body.name == "accuracy"
      assert body.value == 0.95
      assert body.dataType == "NUMERIC"
      assert body.comment == "Very accurate"
      assert body.configId == "config-123"
      assert body.metadata == %{version: 1}
      assert body.traceId == "0123456789abcdef0123456789abcdef"
    end
  end
end
