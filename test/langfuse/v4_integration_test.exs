defmodule Langfuse.V4IntegrationTest do
  use ExUnit.Case, async: false
  alias Langfuse.Client

  @moduletag :langfuse_live
  @moduletag timeout: 180_000

  setup do
    host = System.fetch_env!("LANGFUSE_HOST")
    assert URI.parse(host).host in ["127.0.0.1", "localhost", "::1"]
    assert Langfuse.Config.configured?()
    enabled = Application.get_env(:langfuse, :enabled)
    masking = Application.get_env(:langfuse, :masking, [])
    Application.put_env(:langfuse, :enabled, true)
    Application.put_env(:langfuse, :masking, enabled: true)
    Langfuse.Config.reload()

    on_exit(fn ->
      Application.put_env(:langfuse, :enabled, enabled)
      Application.put_env(:langfuse, :masking, masking)
      Langfuse.Config.reload()
    end)

    :ok
  end

  test "Langfuse v4 persists a prompt-linked generation, event, trace context and score" do
    assert {:ok, %{"version" => "4." <> _}} = Client.get("/api/public/health")
    name = "elixir-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    assert {:ok, %{"version" => version}} =
             Client.create_prompt(name: name, prompt: "Hello {{name}}")

    assert {:ok, prompt} = Langfuse.Prompt.get(name, version: version)
    trace = Langfuse.trace(name: name, user_id: "user", session_id: name, tags: ["integration"])
    input = %{password: "do-not-export", created: ~U[2026-01-01 00:00:00Z]}
    root = Langfuse.span(trace, name: "request", input: input, metadata: %{attributes: "mine"})

    generation =
      Langfuse.generation(root,
        name: "reply",
        model: "test-model",
        prompt_name: prompt.name,
        prompt_version: prompt.version,
        input: Langfuse.Prompt.compile(prompt, %{name: "world"})
      )

    tool = Langfuse.span(generation, name: "lookup", type: :tool)
    Langfuse.end_observation(tool)
    Langfuse.event(generation, name: "done")

    generation
    |> Langfuse.update(output: "Hi!", usage: %{input: 3, output: 2, total: 5, total_cost: 0.01})
    |> Langfuse.end_observation()

    root |> Langfuse.update(output: "ok") |> Langfuse.end_observation()
    scored_at = DateTime.utc_now() |> DateTime.add(-5) |> DateTime.truncate(:second)

    assert :ok =
             Langfuse.score(generation,
               name: "quality",
               value: 0.9,
               id: name,
               timestamp: scored_at
             )

    assert :ok = Langfuse.flush(timeout: 30_000)

    rows =
      eventually(fn ->
        assert {:ok, %{"data" => rows}} =
                 Client.list_observations(
                   trace_id: trace.id,
                   fields: ~w(core basic io usage model prompt trace_context metadata),
                   parse_io_as_json: true
                 )

        if length(rows) >= 4, do: rows
      end)

    assert length(rows) == 4
    assert Enum.all?(rows, &(&1["sessionId"] == name and &1["userId"] == "user"))

    request = Enum.find(rows, &(&1["id"] == root.id))
    assert request["metadata"]["attributes"] == "mine"
    assert %{"password" => "[MASKED]", "created" => "2026-01-01T00:00:00Z"} = request["input"]

    for type <- ["TOOL", "EVENT"] do
      assert Enum.any?(rows, &(&1["type"] == type and &1["parentObservationId"] == generation.id))
    end

    row = Enum.find(rows, &(&1["id"] == generation.id))
    assert row["parentObservationId"] == root.id
    assert row["type"] == "GENERATION"
    assert row["output"] == "Hi!"
    assert row["promptName"] == name
    assert row["usageDetails"]["input"] == 3
    assert row["costDetails"]["total"] == 0.01

    assert {:error, :max_pages_exceeded} =
             Client.list_traces(trace_id: trace.id, limit: 1, max_pages: 1)

    assert {:ok, %{"data" => [summary]}} = Client.list_traces(trace_id: trace.id)
    assert summary["id"] == trace.id
    refute Enum.any?(summary["observations"], &(&1["input"] || &1["output"]))

    assert {:ok, %{"observations" => [_, _, _, _], "totalCost" => 0.01}} =
             Client.get_trace(trace.id, limit: 1)

    assert {:ok, %{"traces" => [%{"id" => trace_id}]}} = Client.get_session(name)
    assert trace_id == trace.id
    assert {:ok, %{"id" => observation_id}} = Client.get_observation(generation.id)
    assert observation_id == generation.id

    score =
      eventually(fn ->
        assert {:ok, %{"data" => scores}} =
                 Client.list_scores(trace_id: trace.id, fields: "subject")

        Enum.find(scores, &(&1["id"] == name))
      end)

    assert score["subject"] == %{
             "id" => generation.id,
             "kind" => "observation",
             "traceId" => trace.id
           }

    assert {:ok, returned_at, _} = DateTime.from_iso8601(score["timestamp"])
    assert DateTime.compare(scored_at, returned_at) == :eq
    assert score["value"] == 0.9
    assert {:ok, %{"value" => 0.9}} = Client.get_score(name)
  end

  test "project authentication, chat prompt listing and label changes" do
    assert Langfuse.auth_check()
    name = "chat-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    assert {:ok, %{"type" => "chat", "version" => version}} =
             Client.create_prompt(name: name, prompt: [%{role: "user", content: "Hello"}])

    assert {:ok, %{"data" => [%{"name" => ^name}]}} =
             Client.list_prompts(name: name, version: version)

    assert {:ok, _} = Client.update_prompt_labels(name, version, labels: ["review"])
    assert {:ok, %{"labels" => added}} = Client.get_prompt(name, version: version)
    assert "review" in added
    assert {:ok, _} = Client.update_prompt_labels(name, version, remove_labels: ["review"])
    assert {:ok, %{"labels" => removed}} = Client.get_prompt(name, version: version)
    refute "review" in removed
  end

  test "custom model creation defaults to token pricing" do
    name = "custom-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    assert {:ok, %{"id" => id}} =
             Client.create_model(
               model_name: name,
               match_pattern: "^#{name}$",
               input_price: 0.001,
               output_price: 0.002
             )

    assert {:ok, %{"modelName" => ^name, "unit" => "TOKENS"}} = Client.get_model(id)
  end

  test "dataset item upsert and experiment export round trip" do
    name = "eval-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    start = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    assert {:ok, dataset} = Client.create_dataset(name: name)
    assert {:ok, item} = Client.create_dataset_item(dataset_name: name, input: "question")

    assert {:ok, %{"expectedOutput" => "answer"}} =
             Client.update_dataset_item(item["id"], expected_output: "answer")

    trace =
      Langfuse.trace(
        name: name,
        experiment: %{
          name: name,
          id: name,
          dataset_id: dataset["id"],
          item_id: item["id"],
          expected_output: "answer"
        }
      )

    Langfuse.span(trace, name: "evaluate", input: "question", output: "answer")
    |> Langfuse.end_observation()

    assert :ok = Langfuse.flush(timeout: 30_000)

    experiment =
      eventually(fn ->
        assert {:ok, %{"data" => rows}} =
                 Client.list_experiments(from_start_time: start, dataset_id: dataset["id"])

        Enum.find(rows, &(&1["id"] == name))
      end)

    assert experiment["name"] == name

    assert {:ok, %{"datasetRunItems" => [_]}} =
             Client.get_dataset_run(name, name, from_start_time: start)
  end

  defp eventually(check, attempts \\ 60)
  defp eventually(_check, 0), do: flunk("Langfuse did not return the ingested records within 60s")

  defp eventually(check, attempts) do
    case check.() do
      nil ->
        Process.sleep(1_000)
        eventually(check, attempts - 1)

      value ->
        value
    end
  end
end
