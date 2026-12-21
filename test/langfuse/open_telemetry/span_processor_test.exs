defmodule Langfuse.OpenTelemetry.SpanProcessorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  alias Langfuse.OpenTelemetry.SpanProcessor

  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  setup do
    owner = self()
    put_config(:event_handler, fn event -> send(owner, {:export, event}) end)
  end

  defp put_config(key, value) do
    previous = Application.fetch_env(:langfuse, key)
    Application.put_env(:langfuse, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:langfuse, key, previous)
        :error -> Application.delete_env(:langfuse, key)
      end
    end)
  end

  defp attributes(span) do
    Map.new(span.attributes, fn %{key: key, value: value} -> {key, value} end)
  end

  test "native SDK record uses monotonic times and propagates only selected baggage" do
    ctx =
      :otel_baggage.set(%{}, %{
        "langfuse.user.id" => "parent",
        "langfuse.trace.metadata.region" => "eu",
        "langfuse.trace.name" => "request",
        "langfuse.experiment.id" => "exp",
        "langfuse.experiment.item.metadata.team" => "team",
        "langfuse.experiment.unknown" => "private",
        "unrelated" => "private"
      })

    start = :opentelemetry.timestamp()

    attrs =
      :otel_attributes.new(
        %{"langfuse.user.id" => "child", "langfuse.observation.type" => "tool"},
        128,
        :infinity
      )

    child =
      span(
        trace_id: 5,
        span_id: 6,
        parent_span_id: 4,
        kind: :client,
        name: :search,
        start_time: start,
        attributes: attrs
      )

    started = SpanProcessor.on_start(ctx, child, %{})
    stop = :opentelemetry.timestamp()
    assert SpanProcessor.on_end(span(started, end_time: stop), %{}) == true
    assert_received {:export, %{type: "otlp", body: body}}
    assert body.startTimeUnixNano == to_string(:opentelemetry.timestamp_to_nano(start))
    assert body.endTimeUnixNano == to_string(:opentelemetry.timestamp_to_nano(stop))
    assert body.kind == 3
    assert body.name == "search"
    attrs = attributes(body)
    assert attrs["langfuse.experiment.id"].stringValue == "exp"
    assert attrs["langfuse.experiment.item.metadata.team"].stringValue == "team"

    refute Map.has_key?(
             :otel_attributes.map(span(started, :attributes)),
             "langfuse.experiment.unknown"
           )

    assert attrs["langfuse.trace.metadata.region"].stringValue == "eu"
    assert attrs["langfuse.trace.name"].stringValue == "request"
    assert attrs["langfuse.user.id"].stringValue == "child"
    assert attrs["langfuse.observation.type"].stringValue == "tool"
    refute Map.has_key?(:otel_attributes.map(span(started, :attributes)), "unrelated")
  end

  describe "on_start/3" do
    test "atom-keyed span attributes take precedence over string baggage" do
      ctx = :otel_baggage.set(%{}, %{"langfuse.user.id" => "parent"})
      attrs = :otel_attributes.new(%{:"langfuse.user.id" => "child"}, 128, :infinity)
      started = SpanProcessor.on_start(ctx, span(attributes: attrs), %{})

      assert :otel_attributes.map(span(started, :attributes)) == %{:"langfuse.user.id" => "child"}
    end

    test "preserves records with malformed native attributes" do
      record = span(attributes: :invalid)

      assert capture_log(fn -> assert SpanProcessor.on_start(%{}, record, %{}) == record end) =~
               "on_start"
    end

    test "returns span unchanged when enabled" do
      span = create_mock_span()
      assert SpanProcessor.on_start(nil, span, %{enabled: true}) == span
    end

    test "returns span unchanged when disabled" do
      span = create_mock_span()
      assert SpanProcessor.on_start(nil, span, %{enabled: false}) == span
    end
  end

  describe "on_end/2" do
    test "allows subsequent processors without exporting when disabled" do
      span = create_mock_span()
      assert SpanProcessor.on_end(span, %{enabled: false}) == true
      refute_received {:export, _}
    end

    test "allows subsequent processors without exporting when filter_fn returns false" do
      span = create_mock_span()

      config = %{
        enabled: true,
        filter_fn: fn _span -> false end
      }

      assert SpanProcessor.on_end(span, config) == true
      refute_received {:export, _}
    end

    test "only exports records with the sampled bit, without stopping subsequent processors" do
      now = :opentelemetry.timestamp()

      record =
        span(
          trace_id: 1,
          span_id: 2,
          name: "test",
          start_time: now,
          end_time: now,
          attributes: :otel_attributes.new(%{}, 128, :infinity)
        )

      for flags <- [0, 2] do
        assert true == SpanProcessor.on_end(span(record, trace_flags: flags), %{})
        assert true == SpanProcessor.on_end(create_13_element_span(trace_flags: flags), %{})
        refute_received {:export, _}
      end

      assert true == SpanProcessor.on_end(span(record, trace_flags: 3), %{})
      assert_received {:export, _}
    end

    test "processes span when filter_fn returns true" do
      span = create_mock_span()

      config = %{
        enabled: true,
        filter_fn: fn _span -> true end
      }

      assert SpanProcessor.on_end(span, config) == true
    end

    test "exports one complete root observation with masked legacy I/O and metadata" do
      put_config(:masking, enabled: true, mask_keys: [:password])

      root =
        create_mock_span(
          trace_id: 10,
          span_id: 11,
          parent_span_id: 0,
          start_time: 123,
          end_time: 456,
          attributes: %{
            "langfuse.trace.input" => ~s({"password":"secret"}),
            "langfuse.trace.output" => "legacy",
            "langfuse.observation.input" => "null",
            "langfuse.observation.output" => "actual",
            "langfuse.trace.metadata.team" => "team",
            "langfuse.observation.metadata.password" => "secret"
          }
        )

      assert SpanProcessor.on_end(root, %{})
      assert_received {:export, %{type: "otlp", body: body}}
      refute_received {:export, _}
      assert body.traceId == "0000000000000000000000000000000a"
      assert body.spanId == "000000000000000b"
      refute Map.has_key?(body, :parentSpanId)
      assert body.startTimeUnixNano == "123"
      assert body.endTimeUnixNano == "456"
      attrs = attributes(body)
      assert attrs["langfuse.observation.type"].stringValue == "span"
      assert attrs["langfuse.observation.input"].stringValue == ~s({"password":"[MASKED]"})
      assert attrs["langfuse.observation.output"].stringValue == "actual"
      assert attrs["langfuse.trace.metadata.team"].stringValue == "team"
      refute Map.has_key?(attrs, "langfuse.trace.input")
      refute Jason.encode!(body) =~ "secret"
    end

    test "masks both error messages exactly once" do
      put_config(:masking, enabled: true, mask_fn: fn value -> "masked:" <> value end)
      assert true == SpanProcessor.on_end(create_mock_span(status: {:status, :error, "raw"}), %{})
      assert_received {:export, %{body: body}}
      assert body.status == %{code: 2, message: "masked:raw"}
      assert attributes(body)["langfuse.observation.status_message"].stringValue == "masked:raw"
    end

    test "uses the observation message when the SDK error has no description" do
      record =
        create_mock_span(
          status: {:status, :error, :undefined},
          attributes: %{"langfuse.observation.status_message" => "failed"}
        )

      assert true == SpanProcessor.on_end(record, %{})
      assert_received {:export, %{body: body}}
      assert body.status == %{code: 2}
      assert attributes(body)["langfuse.observation.status_message"].stringValue == "failed"
    end

    test "maps child generation fields to typed v4 attributes" do
      child =
        create_mock_span(
          parent_span_id: 15,
          status: {:status, :error, "failure"},
          attributes: %{
            "gen_ai.request.model" => "gpt-4",
            "gen_ai.usage.input_tokens" => 100,
            "gen_ai.usage.cost" => 0.3,
            "gen_ai.request.temperature" => 0.4,
            "langfuse.observation.prompt.name" => "test",
            "langfuse.trace.input" => "root only"
          }
        )

      assert SpanProcessor.on_end(child, %{})
      assert_received {:export, %{type: "otlp", body: body}}
      assert body.parentSpanId == "000000000000000f"
      assert body.status == %{code: 2, message: "failure"}
      attrs = attributes(body)
      assert attrs["langfuse.observation.type"].stringValue == "generation"
      assert attrs["langfuse.observation.level"].stringValue == "ERROR"
      assert attrs["langfuse.observation.model.name"].stringValue == "gpt-4"
      assert attrs["langfuse.observation.prompt.name"].stringValue == "test"
      assert attrs["langfuse.observation.usage_details"].stringValue == ~s({"input":100})
      assert attrs["langfuse.observation.cost_details"].stringValue == ~s({"total":0.3})
      assert attrs["langfuse.observation.model.parameters"].stringValue == ~s({"temperature":0.4})
      refute Map.has_key?(attrs, "langfuse.observation.input")
    end

    test "exports experiment expected output as JSON text for non-string values" do
      key = "langfuse.experiment.item.expected_output"

      for value <- [false, 42, [1, 2]] do
        assert SpanProcessor.on_end(create_mock_span(attributes: %{key => value}), %{})
        assert_received {:export, %{body: body}}
        assert attributes(body)[key] == %{stringValue: Jason.encode!(value)}
      end
    end

    test "exports only explicitly allowed unmapped attributes and masks experiment data" do
      put_config(:masking, enabled: true, mask_keys: ["password"])

      record =
        create_mock_span(
          attributes: %{
            "custom.count" => 42,
            "password" => "secret",
            "http.url" => "private",
            "langfuse.experiment.metadata.password" => "secret",
            "langfuse.experiment.item.metadata.password" => "secret",
            "langfuse.experiment.item.expected_output" => ~s({"password":"secret"}),
            "langfuse.prompt.version" => 3,
            "gen_ai.request.model" => "m"
          }
        )

      assert SpanProcessor.on_end(record, %{})
      assert_received {:export, %{body: default}}
      refute Map.has_key?(attributes(default), "custom.count")
      refute Map.has_key?(attributes(default), "password")

      {SpanProcessor, config} =
        Langfuse.OpenTelemetry.processor_config(
          unmapped_attribute_allowlist: ["custom.count", "password", "gen_ai.request.model"]
        )

      assert SpanProcessor.on_end(record, config)
      assert_received {:export, %{body: body}}
      attrs = attributes(body)
      assert attrs["custom.count"] == %{intValue: "42"}
      assert attrs["password"] == %{stringValue: "[MASKED]"}
      assert attrs["langfuse.experiment.metadata.password"].stringValue == "[MASKED]"
      assert attrs["langfuse.experiment.item.metadata.password"].stringValue == "[MASKED]"

      assert attrs["langfuse.experiment.item.expected_output"].stringValue ==
               ~s({"password":"[MASKED]"})

      assert attrs["langfuse.observation.prompt.version"] == %{intValue: "3"}
      refute Map.has_key?(attrs, "http.url")
      refute Map.has_key?(attrs, "gen_ai.request.model")
    end

    test "processes regular span without gen_ai attributes" do
      span =
        create_mock_span(
          attributes: %{
            "http.method" => "GET",
            "http.url" => "https://api.example.com"
          }
        )

      assert SpanProcessor.on_end(span, %{}) == true
    end
  end

  test "HTTP spans during flush and shutdown reach only the downstream processor" do
    bypass = Bypass.open()
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "{}") end)
    put_config(:host, "http://localhost:#{bypass.port}")
    put_config(:public_key, "pk-test")
    put_config(:secret_key, "sk-test")
    put_config(:enabled, true)
    put_config(:batch_size, 100)
    Application.delete_env(:langfuse, :event_handler)

    owner = self()

    filter = fn record ->
      send(owner, {:langfuse, span(record, :name)})
      true
    end

    {:ok, provider} =
      :otel_tracer_provider_sup.start(__MODULE__, %{
        id_generator: :otel_id_generator,
        sampler: :always_on,
        deny_list: [],
        processors: [{SpanProcessor, %{filter_fn: filter}}, {__MODULE__, owner}]
      })

    on_exit(fn ->
      :supervisor.terminate_child(:otel_tracer_provider_sup, provider)
      :opentelemetry.set_default_tracer(__MODULE__, {:otel_tracer_noop, []})

      if is_nil(Process.whereis(Langfuse.Ingestion)) do
        Supervisor.restart_child(Langfuse.Supervisor, Langfuse.Ingestion)
      end
    end)

    tracer = :otel_tracer_provider.get_tracer(__MODULE__, :test, :undefined, :undefined)

    :ok =
      :telemetry.attach(
        __MODULE__,
        [:langfuse, :http, :request, :start],
        &__MODULE__.trace_http/4,
        tracer
      )

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    for drain <- [&Langfuse.Ingestion.flush/0, &Langfuse.Ingestion.shutdown/0] do
      :otel_span.end_span(:otel_tracer.start_span(tracer, "application", %{}))
      assert_received {:langfuse, "application"}
      assert_received {:downstream, "application", _}
      assert :ok = drain.()
      assert_received {:downstream, "http", attrs}
      refute_received {:langfuse, "http"}
      refute Map.has_key?(attrs, "langfuse.user.id")
      assert Langfuse.Ingestion.queue_size() == 0
    end
  end

  def trace_http(_, _, _, tracer) do
    ctx = :otel_baggage.set(%{}, %{"langfuse.user.id" => "private"})
    :otel_span.end_span(:otel_tracer.start_span(ctx, tracer, "http", %{}))
  end

  def on_start(_, record, _), do: record

  def on_end(span(name: name, attributes: attrs), owner) do
    send(owner, {:downstream, name, :otel_attributes.map(attrs)})
    true
  end

  describe "force_flush/1" do
    test "reports a pending ingestion failure" do
      Application.delete_env(:langfuse, :event_handler)
      put_config(:enabled, true)

      capture_log(fn ->
        Langfuse.Ingestion.enqueue(%{type: "invalid", body: %{}})
        assert SpanProcessor.force_flush(%{}) == {:error, :invalid_event}
        assert SpanProcessor.force_flush(%{}) == :ok
      end)
    end

    test "calls Ingestion.flush" do
      capture_log(fn ->
        assert SpanProcessor.force_flush(%{}) == :ok
      end)
    end
  end

  describe "span format handling" do
    test "ignores non-string levels without dropping valid attributes" do
      record =
        create_mock_span(
          attributes: %{"langfuse.observation.level" => 42, "langfuse.user.id" => "user"}
        )

      assert true == SpanProcessor.on_end(record, %{})
      assert_received {:export, %{body: body}}
      refute Map.has_key?(attributes(body), "langfuse.observation.level")
      assert attributes(body)["langfuse.user.id"].stringValue == "user"
    end

    test "malformed attributes and failing filters do not crash the caller" do
      malformed = create_mock_span(attributes: %{{:bad, :key} => 42})

      log =
        capture_log(fn ->
          assert SpanProcessor.on_end(malformed, %{}) == true

          for filter <- [
                fn _ -> raise "bad filter" end,
                fn _ -> throw(:failed) end,
                fn _ -> exit(:failed) end
              ] do
            assert SpanProcessor.on_end(create_mock_span(), %{filter_fn: filter}) == true
          end
        end)

      assert log =~ "on_end"
      refute log =~ "bad filter"
      refute_received {:export, _}
    end

    test "rejects incomplete timings and invalid parents without queueing a span" do
      assert capture_log(fn ->
               for options <- [[end_time: nil], [parent_span_id: -2], [trace_id: 0], [span_id: 0]] do
                 assert SpanProcessor.on_end(create_mock_span(options), %{}) == true
               end
             end) =~ "invalid span"

      refute_received {:export, _}
    end

    test "handles 13-element span tuple" do
      span = create_13_element_span()
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with nil parent" do
      span = create_mock_span(parent_span_id: nil)
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with error status" do
      span = create_mock_span(status: {:status, :error, "Something went wrong"})
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with unset status" do
      span = create_mock_span(status: {:status, :unset, ""})
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with undefined status" do
      span = create_mock_span(status: :undefined)
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with nil status" do
      span = create_mock_span(status: nil)
      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with llm.* attributes as generation" do
      span =
        create_mock_span(
          attributes: %{
            "llm.model_name" => "claude-3",
            "llm.token_count.prompt" => 50
          }
        )

      assert SpanProcessor.on_end(span, %{}) == true
    end

    test "handles span with model attribute as generation" do
      span =
        create_mock_span(
          attributes: %{
            "model" => "gpt-4"
          }
        )

      assert SpanProcessor.on_end(span, %{}) == true
    end
  end

  describe "filter_fn handling" do
    test "processes span when filter_fn is nil" do
      span = create_mock_span()

      config = %{
        enabled: true,
        filter_fn: nil
      }

      assert SpanProcessor.on_end(span, config) == true
    end

    test "processes span when filter_fn is not a function" do
      span = create_mock_span()

      config = %{
        enabled: true,
        filter_fn: "invalid"
      }

      assert SpanProcessor.on_end(span, config) == true
    end
  end

  defp create_mock_span(opts \\ []) do
    trace_id = Keyword.get(opts, :trace_id, :rand.uniform(1_000_000_000_000_000))
    span_id = Keyword.get(opts, :span_id, :rand.uniform(1_000_000_000))
    parent_span_id = Keyword.get(opts, :parent_span_id, :rand.uniform(1_000_000_000))
    name = Keyword.get(opts, :name, "test-span")
    kind = Keyword.get(opts, :kind, :internal)
    start_time = Keyword.get(opts, :start_time, System.system_time(:nanosecond))
    end_time = Keyword.get(opts, :end_time, System.system_time(:nanosecond) + 1_000_000)
    attributes = Keyword.get(opts, :attributes, %{})
    events = Keyword.get(opts, :events, [])
    links = Keyword.get(opts, :links, [])
    status = Keyword.get(opts, :status, {:status, :ok, ""})
    is_recording = Keyword.get(opts, :is_recording, true)

    {trace_id, span_id, parent_span_id, name, kind, start_time, end_time, attributes, events,
     links, status, is_recording}
  end

  defp create_13_element_span(opts \\ []) do
    trace_id = Keyword.get(opts, :trace_id, :rand.uniform(1_000_000_000_000_000))
    span_id = Keyword.get(opts, :span_id, :rand.uniform(1_000_000_000))
    trace_flags = Keyword.get(opts, :trace_flags, 1)
    trace_state = Keyword.get(opts, :trace_state, [])
    parent_span_id = Keyword.get(opts, :parent_span_id, :rand.uniform(1_000_000_000))
    name = Keyword.get(opts, :name, "test-span-13")
    kind = Keyword.get(opts, :kind, :internal)
    start_time = Keyword.get(opts, :start_time, System.system_time(:nanosecond))
    end_time = Keyword.get(opts, :end_time, System.system_time(:nanosecond) + 1_000_000)
    attributes = Keyword.get(opts, :attributes, %{})
    events = Keyword.get(opts, :events, [])
    links = Keyword.get(opts, :links, [])
    status = Keyword.get(opts, :status, {:status, :ok, ""})

    {trace_id, span_id, trace_flags, trace_state, parent_span_id, name, kind, start_time,
     end_time, attributes, events, links, status}
  end
end
