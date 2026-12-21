defmodule Langfuse.ClientTest do
  use ExUnit.Case, async: false

  use ExUnitProperties

  alias Langfuse.Client
  alias Langfuse.Client.Pagination

  def capture_method(_event, _measurements, %{method: method}, pid),
    do: send(pid, {:request, method})

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, Jason.encode!(body))
  end

  test "invalid pagination metadata cannot end a search or return partial results" do
    for meta <- [nil, "oops", [], 1, %{"cursor" => false}, %{"cursor" => []}, %{"cursor" => 1}] do
      page = %{"data" => [%{"id" => "hit"}], "meta" => meta}
      fetch = fn _ -> {:ok, page} end
      assert {:error, {:unexpected_response, ^page}} = Pagination.all([], fetch)
      assert {:error, {:unexpected_response, ^page}} = Pagination.first([], fetch)
    end
  end

  property "pagination accepts exactly the budget and rejects another page or a cycle" do
    check all(n <- integer(1..30), repeated <- integer(1..n)) do
      opts = [cursor: "1", max_pages: n]
      assert Pagination.all(opts, pages(n, nil)) == {:ok, Enum.to_list(1..n)}
      assert Pagination.all(opts, pages(n + 1, nil)) == {:error, :max_pages_exceeded}
      assert Pagination.all(opts, pages(n, to_string(repeated))) == {:error, :repeated_cursor}
    end
  end

  defp pages(count, last_cursor) do
    fn opts ->
      i = String.to_integer(opts[:cursor])
      cursor = if i == count, do: last_cursor, else: to_string(i + 1)
      {:ok, %{"data" => [i], "meta" => %{"cursor" => cursor}}}
    end
  end

  property "logical roots keep IO, recover empty context and aggregate by instant" do
    check all(
            empty <- member_of([nil, "", []]),
            costs <- list_of(integer(1..1000), min_length: 1, max_length: 12),
            position <- integer(0..length(costs)),
            fraction <- integer(100..999)
          ) do
      earliest = "2026-01-01T01:00:00+01:00"

      root = %{
        "isRootObservation" => true,
        "parentObservationId" => "external",
        "input" => false,
        "output" => [],
        "tags" => [],
        "userId" => empty,
        "release" => "",
        "sessionId" => "root-session",
        "traceName" => empty,
        "startTime" => earliest,
        "totalCost" => 0.25
      }

      children =
        for cost <- costs do
          %{
            "input" => "child",
            "userId" => "u",
            "tags" => ["tag"],
            "release" => "v",
            "sessionId" => "child-session",
            "traceName" => "trace",
            "totalCost" => cost / 1000,
            "startTime" => "2026-01-01T00:00:00.#{fraction}Z"
          }
        end

      trace = Client.Aggregation.trace("t", List.insert_at(children, position, root))

      assert %{
               "input" => false,
               "output" => [],
               "userId" => "u",
               "tags" => ["tag"],
               "release" => "v",
               "sessionId" => "root-session",
               "name" => "trace",
               "timestamp" => ^earliest
             } = trace

      assert_in_delta trace["totalCost"], 0.25 + Enum.sum(costs) / 1000, 1.0e-10
    end
  end

  describe "dataset operations" do
    test "create_dataset/1 requires name" do
      assert_raise KeyError, fn ->
        Client.create_dataset(description: "test")
      end
    end

    test "create_dataset_item/1 requires dataset_name" do
      assert_raise KeyError, fn ->
        Client.create_dataset_item(input: %{})
      end
    end
  end

  describe "score config operations" do
    test "create_score_config/1 requires name and data_type" do
      assert_raise KeyError, fn ->
        Client.create_score_config(data_type: "NUMERIC")
      end

      assert_raise KeyError, fn ->
        Client.create_score_config(name: "test")
      end
    end
  end

  describe "with bypass" do
    setup do
      bypass = Bypass.open()

      original_host = Application.get_env(:langfuse, :host)
      original_public_key = Application.get_env(:langfuse, :public_key)
      original_secret_key = Application.get_env(:langfuse, :secret_key)
      original_max_retries = Application.get_env(:langfuse, :max_retries)

      Application.put_env(:langfuse, :host, "http://localhost:#{bypass.port}")
      Application.put_env(:langfuse, :public_key, "pk-test")
      Application.put_env(:langfuse, :secret_key, "sk-test")
      Application.put_env(:langfuse, :max_retries, 0)

      Langfuse.Config.reload()

      on_exit(fn ->
        if original_host do
          Application.put_env(:langfuse, :host, original_host)
        else
          Application.delete_env(:langfuse, :host)
        end

        if original_public_key do
          Application.put_env(:langfuse, :public_key, original_public_key)
        else
          Application.delete_env(:langfuse, :public_key)
        end

        if original_secret_key do
          Application.put_env(:langfuse, :secret_key, original_secret_key)
        else
          Application.delete_env(:langfuse, :secret_key)
        end

        if original_max_retries do
          Application.put_env(:langfuse, :max_retries, original_max_retries)
        else
          Application.delete_env(:langfuse, :max_retries)
        end

        Langfuse.Config.reload()
      end)

      {:ok, bypass: bypass}
    end

    test "prompt labels can be removed without adding any", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PATCH", "/api/public/v2/prompts/a/versions/1", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body) == %{"removeLabels" => ["old"]}
        json(conn, %{})
      end)

      assert {:ok, _} = Client.update_prompt_labels("a", 1, remove_labels: ["old"])
    end

    test "message lists infer chat prompts", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/v2/prompts", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        json(conn, Jason.decode!(body))
      end)

      assert {:ok, %{"type" => "chat"}} =
               Client.create_prompt(name: "chat", prompt: [%{role: "user", content: "hi"}])
    end

    test "dataset item input is optional", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/dataset-items", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        json(conn, Jason.decode!(body))
      end)

      assert Client.create_dataset_item(dataset_name: "test") == {:ok, %{"datasetName" => "test"}}
    end

    test "tiered pricing defaults to token units without legacy prices", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/models", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        json(conn, Jason.decode!(body))
      end)

      tiers = [
        %{
          "name" => "Standard",
          "isDefault" => true,
          "priority" => 0,
          "conditions" => [],
          "prices" => %{"input" => 0.001}
        }
      ]

      assert Client.create_model(model_name: "m", match_pattern: "m", pricing_tiers: tiers) ==
               {:ok,
                %{
                  "modelName" => "m",
                  "matchPattern" => "m",
                  "pricingTiers" => tiers,
                  "unit" => "TOKENS"
                }}
    end

    test "v3 rejects trace tags instead of returning unfiltered scores", %{bypass: bypass} do
      Bypass.stub(bypass, "GET", "/api/public/v3/scores", &json(&1, %{data: []}))
      assert {:error, :unsupported_trace_tags} = Client.list_scores(trace_tags: ["prod"])
    end

    test "empty score subjects are absent from validation and the query", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v3/scores", fn conn ->
        json(conn, URI.decode_query(conn.query_string))
      end)

      for empty <- ["", [], nil] do
        assert {:error, :missing_trace_id} =
                 Client.list_scores(trace_id: empty, observation_id: "o")

        assert Client.list_scores(
                 trace_id: empty,
                 session_id: "s",
                 experiment_id: empty,
                 observation_id: empty
               ) == {:ok, %{"sessionId" => "s"}}
      end
    end

    test "score observation filters require a trace and exclude other subjects" do
      assert {:error, :missing_trace_id} = Client.list_scores(observation_id: "o")
      assert {:error, :conflicting_filter} = Client.list_scores(trace_id: "t", session_id: "s")

      assert {:error, :conflicting_filter} =
               Client.list_scores(session_id: "s", experiment_id: "e")
    end

    test "expand_metadata accepts keys as CSV or a list, not flags", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{data: [], query: URI.decode_query(conn.query_string)})
      end)

      for keys <- ["a,b", ["a", "b"]] do
        assert {:ok, %{"query" => %{"expandMetadata" => "a,b"}}} =
                 Client.list_observations(expand_metadata: keys)
      end

      for flag <- [true, false] do
        assert {:error, :invalid_expand_metadata} =
                 Client.list_observations(expand_metadata: flag)
      end
    end

    test "empty tags do not add an array filter", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        refute URI.decode_query(conn.query_string)["filter"]
        json(conn, %{data: []})
      end)

      assert {:ok, _} = Client.list_traces(tags: [])
    end

    test "logical roots with external parents supply trace IO", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{
          data: [
            %{
              traceId: "t",
              isRootObservation: true,
              parentObservationId: "external",
              input: false,
              name: "app"
            }
          ]
        })
      end)

      assert {:ok, %{"input" => false, "name" => "app"}} = Client.get_trace("t")
    end

    test "filtered traces recover context from children but never their IO", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{
          data: [
            %{traceId: "t", parentObservationId: "root", input: "child", userId: "u"},
            %{
              traceId: "t",
              parentObservationId: "root",
              sessionId: "s",
              tags: ["tag"],
              release: "r"
            }
          ]
        })
      end)

      assert {:ok, %{"data" => [trace]}} = Client.list_traces(type: "GENERATION")
      assert %{"userId" => "u", "sessionId" => "s", "tags" => ["tag"], "release" => "r"} = trace
      refute Map.has_key?(trace, "input")
    end

    test "trace timestamps compare instants and preserve the original spelling", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        rows =
          for time <- [
                "2026-01-01T00:00:00.500Z",
                "2026-01-01T00:00:00Z",
                "2025-12-31T23:59:59-01:00",
                nil
              ],
              do: %{traceId: "t", startTime: time}

        json(conn, %{data: rows})
      end)

      assert {:ok, %{"timestamp" => "2026-01-01T00:00:00Z"}} = Client.get_trace("t")
    end

    test "malformed cursor pages are errors, even with IO decoding", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        case URI.decode_query(conn.query_string)["traceId"] do
          "missing" -> json(conn, %{message: "missing"})
          "invalid" -> json(conn, %{data: "invalid"})
        end
      end)

      assert {:error, {:unexpected_response, %{"message" => "missing"}}} =
               Client.get_trace("missing")

      assert {:error, {:unexpected_response, %{"data" => "invalid"}}} =
               Client.get_trace("invalid", parse_io_as_json: true)
    end

    test "single-row searches stop at a positive page budget", %{bypass: bypass} do
      for path <- ["/api/public/v2/observations", "/api/public/v3/scores"] do
        Bypass.expect_once(bypass, "GET", path, fn conn ->
          json(conn, %{data: [], meta: %{cursor: "more"}})
        end)
      end

      assert {:error, :max_pages_exceeded} = Client.get_observation("o", max_pages: 1)
      assert {:error, :max_pages_exceeded} = Client.get_score("s", max_pages: 1)
      assert {:error, :invalid_max_pages} = Client.get_observation("o", max_pages: 0)
      assert {:error, :invalid_max_pages} = Client.get_score("s", max_pages: nil)
    end

    test "run names containing commas are matched exactly across pages", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v2/datasets/set", &json(&1, %{id: "ds"}))

      Bypass.expect(bypass, "GET", "/api/public/experiments", fn conn ->
        query = URI.decode_query(conn.query_string)
        refute query["name"]

        case query["cursor"] do
          nil -> json(conn, %{data: [%{id: "wrong", name: "a"}], meta: %{cursor: "more"}})
          "more" -> json(conn, %{data: [%{id: "exact", name: "a,b"}]})
        end
      end)

      Bypass.expect_once(bypass, "GET", "/api/public/experiment-items", fn conn ->
        assert URI.decode_query(conn.query_string)["experimentId"] == "exact"
        json(conn, %{data: []})
      end)

      assert {:error, :invalid_max_pages} = Client.get_dataset_run("set", "a,b", max_pages: -1)
      assert {:error, :max_pages_exceeded} = Client.get_dataset_run("set", "a,b", max_pages: 1)
      assert {:ok, %{"id" => "exact"}} = Client.get_dataset_run("set", "a,b", max_pages: 2)
    end

    test "run item pagination is bounded independently", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/datasets/set", &json(&1, %{id: "ds"}))

      Bypass.expect_once(
        bypass,
        "GET",
        "/api/public/experiments",
        &json(&1, %{data: [%{id: "e", name: "run"}]})
      )

      Bypass.expect_once(
        bypass,
        "GET",
        "/api/public/experiment-items",
        &json(&1, %{data: [], meta: %{cursor: "more"}})
      )

      assert {:error, :max_pages_exceeded} = Client.get_dataset_run("set", "run", max_pages: 1)
    end

    test "get_dataset/1 fetches dataset by name", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/datasets/my-dataset", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{name: "my-dataset", id: "ds-123"}))
      end)

      assert {:ok, dataset} = Client.get_dataset("my-dataset")
      assert dataset["name"] == "my-dataset"
    end

    test "create_dataset/1 creates a dataset", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/v2/datasets", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["name"] == "test-dataset"
        assert payload["description"] == "A test dataset"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{name: "test-dataset", id: "ds-456"}))
      end)

      assert {:ok, result} =
               Client.create_dataset(name: "test-dataset", description: "A test dataset")

      assert result["name"] == "test-dataset"
    end

    test "list_datasets/1 returns datasets", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/datasets", fn conn ->
        assert conn.query_string =~ "limit=10"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: [%{name: "ds-1"}, %{name: "ds-2"}]}))
      end)

      assert {:ok, result} = Client.list_datasets(limit: 10)
      assert result["data"] |> length() == 2
    end

    test "create_dataset_item/1 creates an item", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/dataset-items", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["datasetName"] == "test-ds"
        assert payload["id"] == "item-123"
        assert payload["input"] == %{"question" => "What is AI?"}

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "item-123"}))
      end)

      assert {:ok, result} =
               Client.create_dataset_item(
                 id: "item-123",
                 dataset_name: "test-ds",
                 input: %{question: "What is AI?"}
               )

      assert result["id"] == "item-123"
    end

    test "get_dataset_item/1 fetches item", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/dataset-items/item-123", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "item-123", input: %{}}))
      end)

      assert {:ok, item} = Client.get_dataset_item("item-123")
      assert item["id"] == "item-123"
    end

    test "updates by upserting the current dataset item", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/dataset-items/item", fn conn ->
        json(conn, %{datasetName: "set", input: 42, expectedOutput: true, createdAt: "ignored"})
      end)

      Bypass.expect_once(bypass, "POST", "/api/public/dataset-items", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(body) == %{
                 "id" => "item",
                 "datasetName" => "set",
                 "input" => 42,
                 "expectedOutput" => false
               }

        json(conn, %{id: "item"})
      end)

      assert {:ok, %{"id" => "item"}} = Client.update_dataset_item("item", expected_output: false)
    end

    test "list_score_configs/1 returns configs", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/score-configs", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: [%{name: "accuracy"}]}))
      end)

      assert {:ok, result} = Client.list_score_configs()
      assert result["data"] |> length() == 1
    end

    test "get_score_config/1 fetches config", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/score-configs/cfg-123", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "cfg-123", name: "accuracy"}))
      end)

      assert {:ok, config} = Client.get_score_config("cfg-123")
      assert config["name"] == "accuracy"
    end

    test "create_score_config/1 creates config", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/score-configs", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["name"] == "quality"
        assert payload["dataType"] == "NUMERIC"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "cfg-456", name: "quality"}))
      end)

      assert {:ok, result} = Client.create_score_config(name: "quality", data_type: "NUMERIC")
      assert result["name"] == "quality"
    end

    test "malformed filters return errors before composing additional conditions" do
      for filter <- [
            "{",
            "{}",
            "[null]",
            %{},
            [42],
            [%{}],
            [%{column: 42}],
            [%{column: "level", value: self()}]
          ] do
        assert {:error, :invalid_filter} = Client.get_observation("o", filter: filter)
        assert {:error, :invalid_filter} = Client.get_trace("t", filter: filter, name: "qa")
        assert {:error, :invalid_filter} = Client.list_sessions(filter: filter)
        assert {:error, :invalid_filter} = Client.list_observations(filter: filter)
        assert {:error, :invalid_filter} = Client.list_prompts(filter: filter)
        opts = [from_start_time: "2026-01-01T00:00:00Z", filter: filter]
        assert {:error, :invalid_filter} = Client.list_experiments(opts)
        assert {:error, :invalid_filter} = Client.list_experiment_items(opts)
      end
    end

    test "structured filters cannot override a lookup ID" do
      for {get, column} <- [
            {&Client.get_trace/2, "traceId"},
            {&Client.get_session/2, "sessionId"},
            {&Client.get_observation/2, "id"}
          ] do
        filters = [%{column: column, type: "string", operator: "=", value: "other"}]

        for filter <- [
              filters,
              Jason.encode!(filters),
              [hd(Jason.decode!(Jason.encode!(filters)))]
            ] do
          assert {:error, :conflicting_filter} = get.("wanted", filter: filter)
        end
      end
    end

    test "ID lookups skip unrelated rows and never return an unrelated ID", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{
          data: for(id <- ["other", "wanted"], do: %{id: id, traceId: id, sessionId: id})
        })
      end)

      for get <- [&Client.get_trace/1, &Client.get_session/1, &Client.get_observation/1] do
        assert {:ok, %{"id" => "wanted"}} = get.("wanted")
        assert {:error, :not_found} = get.("missing")
      end
    end

    test "lists omit IO unless requested; getters include it", %{bypass: bypass} do
      pid = self()

      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        send(pid, {:fields, URI.decode_query(conn.query_string)["fields"]})
        json(conn, %{data: [%{traceId: "t", sessionId: "s"}]})
      end)

      for list <- [&Client.list_traces/1, &Client.list_sessions/1] do
        assert {:ok, _} = list.([])
        assert_received {:fields, "core,basic,usage,trace_context"}
        assert {:ok, _} = list.(fields: [:io])
        assert_received {:fields, fields}
        assert "io" in String.split(fields, ",")
        assert {:ok, _} = list.(fields: " core, io , ,io")
        assert_received {:fields, "core,basic,usage,trace_context,io"}
      end

      for lookup <- [fn -> Client.get_session("s") end, fn -> Client.get_trace("t") end] do
        assert {:ok, _} = lookup.()
        assert_received {:fields, fields}
        assert fields == "core,basic,time,io,metadata,model,usage,prompt,metrics,trace_context"
      end
    end

    test "aggregation fails at the page budget rather than returning partial costs", %{
      bypass: bypass
    } do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        query = URI.decode_query(conn.query_string)
        assert query["limit"] == "1"
        refute Map.has_key?(query, "max_pages")
        page = String.to_integer(query["cursor"] || "1")
        cursor = if page < 11, do: Integer.to_string(page + 1)

        json(conn, %{
          data: [%{traceId: "t", sessionId: "s", totalCost: 1}],
          meta: %{cursor: cursor}
        })
      end)

      assert {:error, :max_pages_exceeded} = Client.list_traces(limit: 1)
      assert {:error, :max_pages_exceeded} = Client.list_sessions(limit: 1, max_pages: 2)
      assert {:error, :invalid_max_pages} = Client.list_traces(max_pages: 0)

      assert {:ok, %{"data" => [%{"totalCost" => 11}]}} =
               Client.list_traces(limit: 1, max_pages: 11)

      assert {:ok, %{"totalCost" => 11}} = Client.get_trace("t", limit: 1)
      assert {:ok, %{"traces" => [%{"totalCost" => 11}]}} = Client.get_session("s", limit: 1)
    end

    test "score lookup verifies the returned ID", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v3/scores", fn conn ->
        json(conn, %{data: [%{id: "other"}]})
      end)

      assert {:error, :not_found} = Client.get_score("s")
    end

    test "observation lookup protects an explicit trace scope", %{bypass: bypass} do
      filter = [%{column: "traceId", type: "string", operator: "=", value: "other"}]

      assert {:error, :conflicting_filter} =
               Client.get_observation("o", trace_id: "t", filter: filter)

      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{data: [%{id: "o", traceId: "other"}]})
      end)

      assert {:error, :not_found} = Client.get_observation("o", trace_id: "t")
    end

    test "aggregation stops when the API repeats a cursor", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        json(conn, %{data: [], meta: %{cursor: "same"}})
      end)

      assert {:error, :repeated_cursor} = Client.list_traces(cursor: "same")
    end

    test "trace costs include later pages, with name and IO from the root", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        query = URI.decode_query(conn.query_string)
        assert query["traceId"] == "t"

        for field <- ~w(core basic usage io trace_context),
            do: assert(field in String.split(query["fields"], ","))

        case query["cursor"] do
          nil ->
            json(conn, %{
              data: [
                %{
                  traceId: "t",
                  parentObservationId: "root",
                  totalCost: 1,
                  startTime: "2026-01-02"
                }
              ],
              meta: %{cursor: "c"}
            })

          "c" ->
            json(conn, %{data: [], meta: %{cursor: "d"}})

          "d" ->
            json(conn, %{
              data: [
                %{
                  traceId: "t",
                  id: "root",
                  name: "answer",
                  parentObservationId: nil,
                  input: "q",
                  output: false,
                  totalCost: 2,
                  startTime: "2026-01-01"
                }
              ]
            })
        end
      end)

      assert {:ok,
              %{
                "id" => "t",
                "timestamp" => "2026-01-01",
                "totalCost" => 3,
                "name" => "answer",
                "input" => "q",
                "output" => false,
                "observations" => [_, _]
              }} = Client.get_trace("t")
    end

    test "trace queries translate filters and group rows by trace", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        assert %{
                 "fromStartTime" => "a",
                 "toStartTime" => "b",
                 "userId" => "u",
                 "sessionId" => "s",
                 "filter" => filter
               } = URI.decode_query(conn.query_string)

        filters = Jason.decode!(filter)

        assert %{"type" => "string", "column" => "traceName", "operator" => "=", "value" => "qa"} in filters

        assert %{
                 "type" => "arrayOptions",
                 "column" => "tags",
                 "operator" => "all of",
                 "value" => ["prod"]
               } in filters

        json(conn, %{
          data: [
            %{traceId: "t", traceName: "qa"},
            %{traceId: "j", totalCost: nil},
            %{traceId: "t"}
          ]
        })
      end)

      assert {:ok,
              %{"data" => [%{"id" => "t", "name" => "qa"}, %{"id" => "j", "totalCost" => 0}]}} =
               Client.list_traces(
                 from_timestamp: "a",
                 to_timestamp: "b",
                 user_id: "u",
                 session_id: "s",
                 name: "qa",
                 tags: ["prod"]
               )
    end

    test "get_session filters by session ID and groups its traces", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        assert %{"sessionId" => "s"} = URI.decode_query(conn.query_string)
        json(conn, %{data: [%{sessionId: "s", traceId: "t"}, %{sessionId: "s", traceId: "j"}]})
      end)

      assert {:ok, %{"id" => "s", "traces" => [%{"id" => "t"}, %{"id" => "j"}]}} =
               Client.get_session("s")
    end

    test "list_sessions excludes observations without sessions", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        assert %{"fromStartTime" => "from"} = URI.decode_query(conn.query_string)

        json(conn, %{
          data: [
            %{sessionId: nil},
            %{sessionId: "s", traceId: "t"},
            %{sessionId: "s", traceId: "t"}
          ]
        })
      end)

      assert {:ok, %{"data" => [%{"id" => "s", "traces" => [%{"observations" => [_, _]}]}]}} =
               Client.list_sessions(from_timestamp: "from")
    end

    test "score lookup requests details and unwraps the result", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v3/scores", fn conn ->
        assert %{"id" => "s", "fields" => "details,subject,annotation"} =
                 URI.decode_query(conn.query_string)

        json(conn, %{data: [%{id: "s"}]})
      end)

      assert {:ok, %{"id" => "s"}} = Client.get_score("s")
    end

    test "v3 score queries use subject filters and cursors, not trace user IDs", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v3/scores", fn conn ->
        assert %{
                 "traceId" => "t1,t2",
                 "dataType" => "NUMERIC",
                 "authorUserId" => "a",
                 "fields" => "subject",
                 "cursor" => "more"
               } == URI.decode_query(conn.query_string)

        json(conn, %{data: []})
      end)

      assert {:ok, _} =
               Client.list_scores(
                 trace_id: ["t1", "t2"],
                 fields: "subject",
                 data_type: "NUMERIC",
                 author_user_id: "a",
                 cursor: "more"
               )

      assert {:error, :unsupported_user_id} = Client.list_scores(user_id: "u")
    end

    test "DELETE and PATCH use shared HTTP instrumentation and propagate errors", %{
      bypass: bypass
    } do
      id = make_ref()

      :ok =
        :telemetry.attach(
          id,
          [:langfuse, :http, :request, :start],
          &__MODULE__.capture_method/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(id) end)

      for method <- ["DELETE", "PATCH"] do
        Bypass.expect_once(bypass, method, "/resource", fn conn ->
          Plug.Conn.resp(conn, 400, "invalid")
        end)
      end

      assert {:error, %{status: 400}} = Client.delete("/resource")
      assert {:error, %{status: 400}} = Client.patch("/resource", %{})
      assert_received {:request, :delete}
      assert_received {:request, :patch}
    end

    test "delete_score/1 deletes score", %{bypass: bypass} do
      Bypass.expect_once(bypass, "DELETE", "/api/public/scores/score-123", fn conn ->
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = Client.delete_score("score-123")
    end

    test "single observations follow empty cursor pages before reporting not found", %{
      bypass: bypass
    } do
      Bypass.expect(bypass, "GET", "/api/public/v2/observations", fn conn ->
        case URI.decode_query(conn.query_string) do
          %{"cursor" => "next"} ->
            json(conn, %{data: [%{id: "o"}]})

          %{"filter" => filter} ->
            if hd(Jason.decode!(filter))["value"] == "o",
              do: json(conn, %{data: [], meta: %{cursor: "next"}}),
              else: json(conn, %{data: []})
        end
      end)

      assert {:ok, %{"id" => "o"}} = Client.get_observation("o")
      assert {:error, :not_found} = Client.get_observation("missing")
    end

    test "get_observation filters on the id column and unwraps the row", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        query = URI.decode_query(conn.query_string)

        assert [%{"type" => "string", "column" => "id", "operator" => "=", "value" => "obs"}] =
                 Jason.decode!(query["filter"])

        assert "io" in String.split(query["fields"], ",")
        json(conn, %{data: [%{id: "obs"}]})
      end)

      assert {:ok, %{"id" => "obs"}} = Client.get_observation("obs")
    end

    test "observations encode multiple environments as repeated query parameters", %{
      bypass: bypass
    } do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        assert Enum.to_list(URI.query_decoder(conn.query_string)) == [
                 {"environment", "alpha"},
                 {"environment", "beta"}
               ]

        json(conn, %{data: []})
      end)

      assert {:ok, _} = Client.list_observations(environment: ["alpha", "beta"])
    end

    test "observation queries use field groups, time windows and opaque cursors", %{
      bypass: bypass
    } do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/observations", fn conn ->
        assert URI.decode_query(conn.query_string) == %{
                 "fields" => "core,io",
                 "cursor" => "+abc=",
                 "traceId" => "t",
                 "fromStartTime" => "from",
                 "toStartTime" => "to",
                 "filter" => "[]"
               }

        json(conn, %{data: [], meta: %{cursor: "more"}})
      end)

      assert {:ok, %{"meta" => %{"cursor" => "more"}}} =
               Client.list_observations(
                 trace_id: "t",
                 fields: "core, io",
                 parse_io_as_json: false,
                 cursor: "+abc=",
                 from_start_time: "from",
                 to_start_time: "to",
                 filter: []
               )

      assert {:error, :unsupported_page} = Client.list_observations(page: 2)
    end

    test "unsupported writes fail locally without deleting traces" do
      for {name, args} <- [
            create_dataset_run: [[name: "run", dataset_name: "ds"]],
            create_dataset_run_item: [
              [run_name: "run", dataset_item_id: "item", trace_id: "trace"]
            ],
            delete_dataset_run: ["ds", "run"],
            delete_dataset: ["ds"]
          ] do
        assert {{^name, _}, _} =
                 List.keyfind(Client.__info__(:deprecated), {name, length(args)}, 0)

        assert {:error, :unsupported_operation} = apply(Client, name, args)
      end
    end

    test "delete_dataset_item/1 deletes item", %{bypass: bypass} do
      Bypass.expect_once(bypass, "DELETE", "/api/public/dataset-items/item-123", fn conn ->
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = Client.delete_dataset_item("item-123")
    end

    test "get_model/1 fetches model", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/models/model-123", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "model-123", name: "gpt-4"}))
      end)

      assert {:ok, model} = Client.get_model("model-123")
      assert model["name"] == "gpt-4"
    end

    test "list_models/1 returns models", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/models", fn conn ->
        assert URI.decode_query(conn.query_string) == %{"scope" => "PROJECT"}

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: [%{name: "gpt-4"}, %{name: "claude-3"}]}))
      end)

      assert {:ok, result} = Client.list_models(scope: "PROJECT")
      assert result["data"] |> length() == 2
    end

    test "raw get/2 makes GET request", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/custom", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{custom: true}))
      end)

      assert {:ok, result} = Client.get("/api/public/custom")
      assert result["custom"] == true
    end

    test "raw post/2 makes POST request", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/custom", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["data"] == "test"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{success: true}))
      end)

      assert {:ok, result} = Client.post("/api/public/custom", %{data: "test"})
      assert result["success"] == true
    end

    test "list_prompts/1 returns prompts", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v3/prompts", fn conn ->
        assert URI.decode_query(conn.query_string) == %{
                 "cursor" => "next+",
                 "fromUpdatedAt" => "time",
                 "version" => "2"
               }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: [%{name: "prompt-1"}, %{name: "prompt-2"}]}))
      end)

      assert {:ok, result} =
               Client.list_prompts(cursor: "next+", version: 2, from_updated_at: "time")

      assert length(result["data"]) == 2
    end

    test "create_prompt/1 creates a prompt", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/v2/prompts", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["name"] == "test-prompt"
        assert payload["prompt"] == "Hello {{name}}"
        assert payload["type"] == "text"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{name: "test-prompt", version: 1}))
      end)

      assert {:ok, result} = Client.create_prompt(name: "test-prompt", prompt: "Hello {{name}}")
      assert result["name"] == "test-prompt"
    end

    test "update_prompt_labels/3 updates labels", %{bypass: bypass} do
      Bypass.expect_once(
        bypass,
        "PATCH",
        "/api/public/v2/prompts/my-prompt/versions/2",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          payload = Jason.decode!(body)

          assert payload == %{"newLabels" => ["production", "latest"], "removeLabels" => ["old"]}

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(200, Jason.encode!(%{name: "my-prompt", version: 2}))
        end
      )

      assert {:ok, result} =
               Client.update_prompt_labels("my-prompt", 2,
                 labels: ["production", "latest"],
                 remove_labels: ["old"]
               )

      assert result["version"] == 2
    end

    test "get_prompt/2 fetches prompt by name", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/my-prompt", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            name: "my-prompt",
            version: 1,
            type: "text",
            prompt: "Hello {{name}}",
            labels: ["production"],
            tags: []
          })
        )
      end)

      assert {:ok, result} = Client.get_prompt("my-prompt")
      assert result["name"] == "my-prompt"
      assert result["prompt"] == "Hello {{name}}"
    end

    test "get_prompt/2 fetches specific version", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/my-prompt", fn conn ->
        assert conn.query_string =~ "version=2"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{name: "my-prompt", version: 2}))
      end)

      assert {:ok, result} = Client.get_prompt("my-prompt", version: 2)
      assert result["version"] == 2
    end

    test "get_prompt/2 fetches by label", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/prompts/my-prompt", fn conn ->
        assert conn.query_string =~ "label=staging"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{name: "my-prompt", version: 3, labels: ["staging"]})
        )
      end)

      assert {:ok, result} = Client.get_prompt("my-prompt", label: "staging")
      assert result["labels"] == ["staging"]
    end

    test "run lookup returns the experiment and all of its items", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/datasets/set", fn conn ->
        json(conn, %{id: "ds"})
      end)

      Bypass.expect_once(bypass, "GET", "/api/public/experiments", fn conn ->
        assert %{"datasetId" => "ds", "name" => "run", "fromStartTime" => from} =
                 URI.decode_query(conn.query_string)

        assert from != ""
        json(conn, %{data: [%{id: "e", name: "run"}]})
      end)

      Bypass.expect(bypass, "GET", "/api/public/experiment-items", fn conn ->
        assert %{"experimentId" => "e", "fromStartTime" => _} =
                 params = URI.decode_query(conn.query_string)

        case params["cursor"] do
          nil -> json(conn, %{data: [%{id: "1"}], meta: %{cursor: "more"}})
          "more" -> json(conn, %{data: [%{id: "2"}]})
        end
      end)

      assert {:ok, %{"id" => "e", "datasetRunItems" => [%{"id" => "1"}, %{"id" => "2"}]}} =
               Client.get_dataset_run("set", "run")
    end

    test "dataset runs resolve the dataset ID before querying experiments", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/v2/datasets/set", fn conn ->
        json(conn, %{id: "ds"})
      end)

      Bypass.expect_once(bypass, "GET", "/api/public/experiments", fn conn ->
        assert %{
                 "datasetId" => "ds",
                 "fromStartTime" => "from",
                 "fields" => "core,scores",
                 "cursor" => "c"
               } == URI.decode_query(conn.query_string)

        json(conn, %{data: [%{name: "run"}]})
      end)

      assert {:ok, %{"data" => [%{"name" => "run"}]}} =
               Client.list_dataset_runs("set",
                 from_start_time: "from",
                 cursor: "c",
                 fields: [:core, :scores]
               )
    end

    test "list_dataset_items/1 returns items", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/dataset-items", fn conn ->
        assert URI.decode_query(conn.query_string) == %{
                 "sourceTraceId" => "t",
                 "version" => "v",
                 "sourceObservationId" => "o"
               }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{data: [%{id: "item-1"}, %{id: "item-2"}]}))
      end)

      assert {:ok, result} =
               Client.list_dataset_items(
                 source_trace_id: "t",
                 version: "v",
                 source_observation_id: "o"
               )

      assert length(result["data"]) == 2
    end

    test "run item options map to experiment item filters", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/api/public/experiment-items", fn conn ->
        assert %{
                 "experimentName" => "run",
                 "experimentItemId" => "item",
                 "fromStartTime" => "from",
                 "scoreLimit" => "5"
               } == URI.decode_query(conn.query_string)

        json(conn, %{data: []})
      end)

      assert {:ok, _} =
               Client.list_dataset_run_items(
                 run_name: "run",
                 dataset_item_id: "item",
                 from_start_time: "from",
                 score_limit: 5
               )

      assert {:error, :missing_from_start_time} = Client.list_experiments()
      assert {:error, :missing_from_start_time} = Client.list_experiment_items()
    end

    test "create_model/1 creates a custom model", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/api/public/models", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert payload["modelName"] == "custom-model"
        assert payload["matchPattern"] == "custom-.*"
        assert payload["inputPrice"] == 0.001
        assert payload["outputPrice"] == 0.002

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(%{id: "model-123", modelName: "custom-model"}))
      end)

      assert {:ok, result} =
               Client.create_model(
                 model_name: "custom-model",
                 match_pattern: "custom-.*",
                 input_price: 0.001,
                 output_price: 0.002
               )

      assert result["modelName"] == "custom-model"
    end

    test "delete_model/1 deletes model", %{bypass: bypass} do
      Bypass.expect_once(bypass, "DELETE", "/api/public/models/model-123", fn conn ->
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = Client.delete_model("model-123")
    end
  end

  describe "prompt operations" do
    test "create_prompt/1 requires name and prompt" do
      assert_raise KeyError, fn ->
        Client.create_prompt(prompt: "Hello")
      end

      assert_raise KeyError, fn ->
        Client.create_prompt(name: "test")
      end
    end

    test "update_prompt_labels/3 requires labels" do
      assert_raise KeyError, fn ->
        Client.update_prompt_labels("test", 1, [])
      end
    end
  end

  describe "model operations" do
    test "create_model/1 requires model_name and match_pattern" do
      assert_raise KeyError, fn ->
        Client.create_model(match_pattern: ".*", input_price: 0.001, output_price: 0.002)
      end

      assert_raise KeyError, fn ->
        Client.create_model(model_name: "test", input_price: 0.001, output_price: 0.002)
      end
    end
  end

  describe "not configured" do
    setup do
      original_public_key = Application.get_env(:langfuse, :public_key)
      original_secret_key = Application.get_env(:langfuse, :secret_key)

      Application.delete_env(:langfuse, :public_key)
      Application.delete_env(:langfuse, :secret_key)

      Langfuse.Config.reload()

      on_exit(fn ->
        if original_public_key do
          Application.put_env(:langfuse, :public_key, original_public_key)
        end

        if original_secret_key do
          Application.put_env(:langfuse, :secret_key, original_secret_key)
        end

        Langfuse.Config.reload()
      end)

      :ok
    end

    test "returns error when credentials not configured" do
      assert {:error, :not_configured} = Client.get_dataset("test")
      assert {:error, :not_configured} = Client.list_traces()
      assert {:error, :not_configured} = Client.delete_score("test")
    end
  end
end
