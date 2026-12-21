defmodule Langfuse.IngestionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Langfuse.Ingestion

  setup :verify_on_exit!

  setup do
    original_config = %{
      enabled: Application.get_env(:langfuse, :enabled),
      max_queue_size: Application.get_env(:langfuse, :max_queue_size),
      batch_size: Application.get_env(:langfuse, :batch_size),
      flush_interval: Application.get_env(:langfuse, :flush_interval),
      event_handler: Application.get_env(:langfuse, :event_handler),
      host: Application.get_env(:langfuse, :host),
      public_key: Application.get_env(:langfuse, :public_key),
      secret_key: Application.get_env(:langfuse, :secret_key)
    }

    Application.put_env(:langfuse, :enabled, true)
    Application.delete_env(:langfuse, :event_handler)

    Langfuse.Config.reload()
    capture_log(fn -> Ingestion.flush() end)

    on_exit(fn ->
      Enum.each(original_config, fn {key, value} ->
        if is_nil(value) do
          Application.delete_env(:langfuse, key)
        else
          Application.put_env(:langfuse, key, value)
        end
      end)

      Langfuse.Config.reload()
      capture_log(fn -> Ingestion.flush() end)
    end)

    :ok
  end

  defp setup_bypass do
    bypass = Bypass.open()
    Application.put_env(:langfuse, :host, "http://localhost:#{bypass.port}")
    Application.put_env(:langfuse, :public_key, "pk-test")
    Application.put_env(:langfuse, :secret_key, "sk-test")
    bypass
  end

  describe "enqueue/1" do
    @tag capture_log: true
    test "only exports events queued for the current destination" do
      bypass = setup_bypass()
      parent = self()

      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        [%{"scopeSpans" => [%{"spans" => spans}]}] = Jason.decode!(body)["resourceSpans"]
        send(parent, {:exported, Enum.map(spans, & &1["name"])})
        Plug.Conn.resp(conn, 200, "{}")
      end)

      Langfuse.event(Langfuse.trace(name: "A"), name: "A")
      Application.put_env(:langfuse, :public_key, "pk-b")
      Langfuse.event(Langfuse.trace(name: "B"), name: "B")
      result = Ingestion.flush()
      assert_received {:exported, ["B"]}
      assert result == {:error, :destination_changed}
    end

    test "invalid queue limits raise instead of reporting a stopped worker" do
      for limit <- [0, "abc"] do
        Application.put_env(:langfuse, :max_queue_size, limit)
        assert_raise ArgumentError, ~r/:max_queue_size/, fn -> Ingestion.enqueue(%{}) end
      end
    end

    @tag capture_log: true
    test "bounds admission before the mailbox even with concurrent producers" do
      Application.put_env(:langfuse, :max_queue_size, 3)
      Application.put_env(:langfuse, :batch_size, 100)
      parent = self()

      :telemetry.attach(
        "test-drop",
        [:langfuse, :ingestion, :drop],
        fn _, counts, meta, _ ->
          send(parent, {:drop, counts.count, meta.reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("test-drop") end)
      pid = Process.whereis(Ingestion)
      :sys.suspend(pid)

      try do
        1..50
        |> Task.async_stream(fn _ -> Ingestion.enqueue(%{type: "test", body: %{}}) end)
        |> Stream.run()

        assert {:message_queue_len, n} = Process.info(pid, :message_queue_len)
        assert n <= 3
        for _ <- 1..47, do: assert_received({:drop, 1, :queue_full})
      after
        :sys.resume(pid)
      end

      assert Ingestion.queue_size() == 3
      capture_log(fn -> Ingestion.flush() end)
      Ingestion.enqueue(%{type: "test", body: %{}})
      assert Ingestion.queue_size() == 1
    end

    test "accepts map events" do
      event = %{type: "trace-create", body: %{id: "test-1"}}
      assert :ok = Ingestion.enqueue(event)
    end

    test "calls event_handler when configured" do
      test_pid = self()

      Application.put_env(:langfuse, :event_handler, fn event ->
        send(test_pid, {:event, event})
      end)

      event = %{type: "trace-create", body: %{id: "test-2"}}
      Ingestion.enqueue(event)

      assert_receive {:event, ^event}
    end

    test "no-op when disabled" do
      Application.put_env(:langfuse, :enabled, false)
      Langfuse.Config.reload()

      initial_size = Ingestion.queue_size()
      event = %{type: "trace-create", body: %{id: "test-3"}}
      Ingestion.enqueue(event)

      assert Ingestion.queue_size() == initial_size
    end
  end

  describe "queue_size/0" do
    test "returns current queue size" do
      capture_log(fn ->
        Ingestion.flush()
        initial_size = Ingestion.queue_size()

        Application.put_env(:langfuse, :event_handler, nil)
        Application.delete_env(:langfuse, :event_handler)

        Ingestion.enqueue(%{type: "test", body: %{}})

        assert Ingestion.queue_size() == initial_size + 1
      end)
    end
  end

  describe "flush/1" do
    @tag capture_log: true
    test "a slow automatic export does not block admission or swallow failures after a timeout" do
      bypass = setup_bypass()
      Application.put_env(:langfuse, :batch_size, 1)
      Application.put_env(:langfuse, :max_queue_size, 2)
      parent = self()

      Bypass.expect(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:export, self(), body})

        receive do
          {:reply, status} -> Plug.Conn.resp(conn, status, "{}")
        after
          2000 -> Plug.Conn.resp(conn, 400, "expired")
        end
      end)

      Ingestion.enqueue(%{type: "otlp", body: %{name: "first"}})
      assert_receive {:export, first, _}, 1000
      assert {:error, :timeout} = Ingestion.flush(timeout: 10)
      assert :sys.get_state(Ingestion).waiters == []
      Ingestion.enqueue(%{type: "otlp", body: %{name: "second"}})
      Ingestion.enqueue(%{type: "otlp", body: %{name: "overflow"}})
      assert Task.await(Task.async(&Ingestion.queue_size/0), 500) == 1
      refute_received {:export, _, _}
      send(first, {:reply, 400})
      assert_receive {:export, second, body}, 1000
      assert body =~ "second"
      refute body =~ "overflow"
      waiter = Task.async(fn -> Ingestion.flush() end)
      refute Task.yield(waiter, 50)
      send(second, {:reply, 200})
      assert {:error, %{status: 400}} = Task.await(waiter)
      assert :ok = Ingestion.flush()
    end

    test "returns :ok" do
      capture_log(fn ->
        assert :ok = Ingestion.flush()
      end)
    end

    @tag capture_log: true
    test "a later batch failure does not overwrite an unacknowledged one" do
      bypass = setup_bypass()
      Application.put_env(:langfuse, :batch_size, 1)

      Bypass.expect_once(
        bypass,
        "POST",
        "/api/public/scores",
        &Plug.Conn.resp(&1, 400, "bad score")
      )

      Ingestion.enqueue(%{type: "test", body: %{}})
      Ingestion.enqueue(%{type: "score-create", body: %{}})
      assert {:error, {:ingestion_errors, [:invalid_event, %{status: 400}]}} = Ingestion.flush()
      assert :ok = Ingestion.flush()
    end

    test "clears the queue" do
      capture_log(fn ->
        Ingestion.flush()
        Ingestion.enqueue(%{type: "test", body: %{}})

        assert Ingestion.queue_size() >= 1

        Ingestion.flush()

        assert Ingestion.queue_size() == 0
      end)
    end

    test "returns timeout error when timeout is too short" do
      capture_log(fn ->
        Application.put_env(:langfuse, :batch_size, 1000)
        Langfuse.Config.reload()

        for i <- 1..100 do
          Ingestion.enqueue(%{type: "test-#{i}", body: %{}})
        end

        result = Ingestion.flush(timeout: 0)

        assert result == {:error, :timeout} or result == :ok
      end)
    end
  end

  describe "shutdown/1" do
    setup do
      on_exit(fn ->
        if is_nil(Process.whereis(Ingestion)) do
          assert {:ok, _} = Supervisor.restart_child(Langfuse.Supervisor, Ingestion)
        end
      end)
    end

    test "timing out does not cancel shutdown" do
      pid = Process.whereis(Ingestion)
      ref = Process.monitor(pid)
      :sys.suspend(pid)

      try do
        assert {:error, :timeout} = Ingestion.shutdown(timeout: 10)
      after
        :sys.resume(pid)
      end

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    end

    test "stays stopped until explicitly restarted" do
      assert :ok = Ingestion.shutdown()
      refute Process.whereis(Ingestion)
      assert {:error, :noproc} = Ingestion.flush()
      assert {:error, :noproc} = Ingestion.shutdown()
      assert :ok = Ingestion.enqueue(%{type: "otlp", body: %{}})
      assert Ingestion.queue_size() == 0
      assert Process.whereis(Langfuse.Prompt.Cache)
    end

    test "supervisor termination drains pending events" do
      bypass = setup_bypass()

      Bypass.expect_once(bypass, "POST", "/api/public/otel/v1/traces", fn conn ->
        Plug.Conn.resp(conn, 200, "{}")
      end)

      Ingestion.enqueue(%{type: "otlp", body: %{name: "last"}})
      assert :ok = Supervisor.terminate_child(Langfuse.Supervisor, Ingestion)
      refute Process.whereis(Ingestion)
    end

    test "drains the queue and reports export failures before stopping" do
      capture_log(fn ->
        Ingestion.enqueue(%{type: "test", body: %{}})
        assert {:error, :invalid_event} = Ingestion.shutdown()
        refute Process.whereis(Ingestion)
      end)
    end
  end

  describe "batching behavior" do
    test "flushes when batch size reached" do
      capture_log(fn ->
        test_pid = self()
        flush_count = :counters.new(1, [:atomics])

        Application.put_env(:langfuse, :batch_size, 3)
        Langfuse.Config.reload()

        Ingestion.flush()

        :telemetry.attach(
          "test-batch-flush",
          [:langfuse, :ingestion, :flush, :start],
          fn _event, measurements, _metadata, _config ->
            :counters.add(flush_count, 1, 1)
            send(test_pid, {:flushed, measurements.batch_size})
          end,
          nil
        )

        Ingestion.enqueue(%{type: "event-1", body: %{}})
        Ingestion.enqueue(%{type: "event-2", body: %{}})

        refute_receive {:flushed, _}, 50

        Ingestion.enqueue(%{type: "event-3", body: %{}})

        assert_receive {:flushed, 3}, 500

        :telemetry.detach("test-batch-flush")
      end)
    end
  end

  describe "telemetry events" do
    test "emits flush start event" do
      capture_log(fn ->
        test_pid = self()

        :telemetry.attach(
          "test-flush-start",
          [:langfuse, :ingestion, :flush, :start],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry, event, measurements, metadata})
          end,
          nil
        )

        Ingestion.enqueue(%{type: "test", body: %{}})
        Ingestion.flush()

        assert_receive {:telemetry, [:langfuse, :ingestion, :flush, :start], %{batch_size: _},
                        %{}},
                       500

        :telemetry.detach("test-flush-start")
      end)
    end

    test "emits flush error event when HTTP fails" do
      capture_log(fn ->
        test_pid = self()

        :telemetry.attach(
          "test-flush-error",
          [:langfuse, :ingestion, :flush, :error],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry, event, measurements, metadata})
          end,
          nil
        )

        Ingestion.enqueue(%{type: "test", body: %{}})
        Ingestion.flush()

        assert_receive {:telemetry, [:langfuse, :ingestion, :flush, :error], measurements,
                        metadata},
                       500

        assert Map.has_key?(measurements, :batch_size)
        assert Map.has_key?(metadata, :reason)

        :telemetry.detach("test-flush-error")
      end)
    end
  end

  describe "GenServer behavior" do
    test "rejects custom names because the ingestion queue is a singleton" do
      assert_raise ArgumentError, ~r/:name/, fn -> Ingestion.start_link(name: OtherWorker) end
    end

    test "handles unknown messages gracefully" do
      send(Langfuse.Ingestion, :unknown_message)
      Process.sleep(10)
      assert Ingestion.queue_size() >= 0
    end
  end

  describe "flush with empty queue" do
    test "does not emit telemetry when queue is empty" do
      capture_log(fn ->
        test_pid = self()

        :telemetry.attach(
          "test-empty-flush",
          [:langfuse, :ingestion, :flush, :start],
          fn _event, _measurements, _metadata, _config ->
            send(test_pid, :flush_called)
          end,
          nil
        )

        Ingestion.flush()
        Ingestion.flush()

        refute_receive :flush_called, 100

        :telemetry.detach("test-empty-flush")
      end)
    end
  end
end
