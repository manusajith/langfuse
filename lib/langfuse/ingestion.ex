defmodule Langfuse.Ingestion do
  @moduledoc """
  Asynchronous event batching and ingestion to Langfuse.

  This GenServer manages the queue of tracing events and sends them
  to Langfuse in batches. Events are queued immediately and sent
  asynchronously to avoid blocking application code. `:max_queue_size`
  limits the combined mailbox, queue, and single in-flight export. New
  events beyond that limit are dropped and emit ingestion drop telemetry.

  ## Batching Behavior

  Events are sent in batches when any of these conditions occur:

    * Batch size threshold is reached (configured via `:batch_size`)
    * Flush interval timer fires (configured via `:flush_interval`)
    * `flush/1` is called explicitly
    * Application shutdown is initiated

  ## Graceful Shutdown

  The ingestion process traps exits and flushes all pending events
  during termination. Call `flush/1` explicitly to check for export errors.

  ## Telemetry

  Batch flushes emit telemetry events. See `Langfuse.Telemetry` for details.

  ## Usage

  This module is used internally by the SDK. Events are enqueued
  when ending spans and generations or creating events and scores.

      Langfuse.trace(name: "request") |> Langfuse.event(name: "done")

  For explicit control:

      Langfuse.flush()
      Langfuse.shutdown()

  """

  use GenServer
  require Logger

  alias Langfuse.{Config, HTTP}

  defstruct [
    :admission,
    :flush_timer,
    :task,
    :shutdown,
    failures: [],
    completed: 0,
    in_flight: 0,
    requested: 0,
    waiters: [],
    queue: :queue.new(),
    queue_size: 0
  ]

  @doc false
  def start_link(opts \\ []) do
    Keyword.validate!(opts, [])
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Enqueues an event for batched ingestion.

  Events are queued asynchronously and sent in batches. If tracing
  is disabled via configuration, this is a no-op.

  If an `:event_handler` function is configured, it will be called
  with the event instead of queueing. This is useful for testing.

  This function is called internally by trace, span, generation,
  event, and score modules.
  """
  @spec enqueue(map()) :: :ok
  def enqueue(event) when is_map(event) do
    case Application.get_env(:langfuse, :event_handler) do
      handler when is_function(handler, 1) ->
        handler.(event)
        :ok

      _ ->
        if Config.enabled?() do
          config = Config.get()
          admit(Map.put(event, :destination, Config.destination(config)), config.max_queue_size)
        else
          :ok
        end
    end
  end

  defp admit(event, limit) do
    table = :ets.whereis(__MODULE__)

    match = [{{:pending, :"$1"}, [{:<, :"$1", limit}], [{{:pending, {:+, :"$1", 1}}}]}]

    case :ets.select_replace(table, match) do
      1 ->
        send(:ets.info(table, :owner), {:enqueue, event})
        :ok

      0 ->
        drop(if :ets.member(table, :pending), do: :queue_full, else: :not_running)
    end
  rescue
    ArgumentError -> drop(:not_running)
  end

  defp drop(reason) do
    :telemetry.execute([:langfuse, :ingestion, :drop], %{count: 1}, %{reason: reason})
  end

  @doc """
  Flushes all pending events synchronously.

  Blocks until all queued events are sent or the timeout is reached.
  Timeouts do not cancel export or acknowledge failures. To bound memory,
  only the latest eight failed batches are retained for reporting.

  ## Options

    * `:timeout` - Maximum wait time in milliseconds. Defaults to 5,000.

  ## Examples

      Langfuse.Ingestion.flush()
      # => :ok

      Langfuse.Ingestion.flush(timeout: 10_000)
      # => :ok

  """
  @spec flush(keyword()) :: :ok | {:error, term()}
  def flush(opts \\ []) do
    case call(:flush, Keyword.get(opts, :timeout, 5_000)) do
      {:error, :timeout} ->
        GenServer.cast(__MODULE__, {:cancel_flush, self()})
        {:error, :timeout}

      {:failed, pid, ref, reason} ->
        GenServer.cast(pid, {:ack, ref})
        {:error, reason}

      result ->
        result
    end
  end

  @doc """
  Drains and stops ingestion. To resume, explicitly call
  `Supervisor.restart_child(Langfuse.Supervisor, Langfuse.Ingestion)`.

  Set `:timeout` to the number of milliseconds to wait for draining
  (default: 30,000). A timeout does not cancel shutdown.
  """
  @spec shutdown(keyword()) :: :ok | {:error, term()}
  def shutdown(opts \\ []) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :noproc}

      pid ->
        case call(:shutdown, Keyword.get(opts, :timeout, 30_000), pid) do
          {:stopped, result} -> await_stop(pid, result)
          error -> error
        end
    end
  end

  defp await_stop(pid, result) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> result
    after
      1000 ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  defp call(request, timeout, server \\ __MODULE__) do
    GenServer.call(server, request, timeout)
  catch
    :exit, {reason, _} -> {:error, reason}
    :exit, reason -> {:error, reason}
  end

  @doc """
  Returns the current number of queued events.

  Useful for monitoring and debugging.

  ## Examples

      Langfuse.Ingestion.queue_size()
      # => 5

  """
  @spec queue_size() :: non_neg_integer()
  def queue_size do
    case call(:queue_size, 5000) do
      {:error, _} -> 0
      size -> size
    end
  end

  @impl true
  def init([]) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:named_table, :public])
    :ets.insert(table, {:pending, 0})
    state = schedule_flush(%__MODULE__{admission: table})
    {:ok, state}
  end

  @impl true
  def handle_cast({:cancel_flush, pid}, state) do
    waiters = Enum.reject(state.waiters, fn {_, {caller, _}} -> caller == pid end)
    {:noreply, %{state | waiters: waiters}}
  end

  def handle_cast({:ack, through}, state) do
    failures = Enum.reject(state.failures, fn {index, _} -> index <= through end)
    {:noreply, %{state | failures: failures}}
  end

  defp push(state, event) do
    %{state | queue: :queue.in(event, state.queue), queue_size: state.queue_size + 1}
  end

  @impl true
  def handle_call(:queue_size, _from, state), do: {:reply, state.queue_size, state}

  def handle_call(:flush, from, state) do
    target = watermark(state)

    if target == state.completed do
      {:reply, reply(state.failures), state}
    else
      waiters = [{target, from} | state.waiters]
      {:noreply, dispatch(%{state | requested: target, waiters: waiters})}
    end
  end

  def handle_call(:shutdown, from, %{shutdown: nil} = state) do
    state = close(state)
    finish(%{state | shutdown: from, requested: watermark(state)})
  end

  def handle_call(:shutdown, _, state), do: {:reply, {:error, :shutting_down}, state}

  @impl true
  def handle_info({:enqueue, event}, state), do: {:noreply, dispatch(push(state, event))}

  def handle_info(:flush_timer, state) do
    {:noreply, dispatch(schedule_flush(%{state | requested: watermark(state)}))}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish(complete(state, result))
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{task: %Task{ref: ref}} = state) do
    finish(complete(state, {:error, {:export_exit, reason}}))
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp watermark(state), do: state.completed + state.in_flight + state.queue_size

  defp dispatch(%{task: task} = state) when not is_nil(task), do: state
  defp dispatch(%{queue_size: 0} = state), do: state

  defp dispatch(state) do
    batch_size = Config.get(:batch_size)

    if state.queue_size >= batch_size or state.requested > state.completed do
      size = min(batch_size, state.queue_size)
      {batch, queue} = :queue.split(size, state.queue)
      task = Task.async(fn -> export(batch, size) end)
      %{state | queue: queue, queue_size: state.queue_size - size, task: task, in_flight: size}
    else
      state
    end
  end

  defp export(batch, size) do
    Process.put({__MODULE__, :exporting}, true)
    :telemetry.execute([:langfuse, :ingestion, :flush, :start], %{batch_size: size}, %{})
    HTTP.ingest(:queue.to_list(batch))
  end

  defp complete(state, result) do
    size = state.in_flight
    if state.admission, do: :ets.update_counter(state.admission, :pending, -size)

    failures =
      case result do
        {:ok, _} ->
          :telemetry.execute(
            [:langfuse, :ingestion, :flush, :stop],
            %{batch_size: size, success_count: size, error_count: 0},
            %{}
          )

          state.failures

        {:error, reason} ->
          Logger.warning("[Langfuse] Failed to ingest #{size} events")

          :telemetry.execute([:langfuse, :ingestion, :flush, :error], %{batch_size: size}, %{
            reason: reason
          })

          record_failure(state, reason)
      end

    %{state | task: nil, in_flight: 0, completed: state.completed + size, failures: failures}
  end

  defp finish(state) do
    {ready, waiting} =
      Enum.split_with(state.waiters, fn {target, _} -> target <= state.completed end)

    for {_, from} <- ready, do: GenServer.reply(from, reply(state.failures))
    state = dispatch(%{state | waiters: waiting})

    if state.shutdown && is_nil(state.task) do
      result =
        case reply(state.failures) do
          :ok -> :ok
          {:failed, _, _, reason} -> {:error, reason}
        end

      GenServer.reply(state.shutdown, {:stopped, result})
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  defp record_failure(state, reason) do
    [{state.completed + state.in_flight, reason} | Enum.take(state.failures, 7)]
  end

  defp reply([]), do: :ok
  defp reply([{index, reason}]), do: {:failed, self(), index, reason}

  defp reply([{index, _} | _] = failures) do
    reasons = failures |> Enum.reverse() |> Enum.map(&elem(&1, 1))
    {:failed, self(), index, {:ingestion_errors, reasons}}
  end

  defp close(%{admission: nil} = state), do: state

  defp close(state) do
    [{:pending, pending}] = :ets.take(state.admission, :pending)
    collect(%{state | admission: nil}, pending - state.queue_size - state.in_flight)
  end

  defp collect(state, n) when n <= 0, do: state

  defp collect(state, n) do
    receive do
      {:enqueue, event} -> collect(push(state, event), n - 1)
    after
      1000 ->
        Logger.warning("[Langfuse] Timed out waiting for #{n} reserved events")
        %{state | failures: record_failure(state, :timeout)}
    end
  end

  @impl true
  def terminate(_reason, state) do
    state = close(state)
    drain(%{state | requested: watermark(state)})
  end

  defp drain(%{task: nil, queue_size: 0}), do: :ok

  defp drain(state) do
    state = dispatch(state)

    result =
      case Task.yield(state.task, :infinity) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:export_exit, reason}}
      end

    drain(complete(state, result))
  end

  defp schedule_flush(state) do
    if state.flush_timer do
      Process.cancel_timer(state.flush_timer)
    end

    timer = Process.send_after(self(), :flush_timer, Config.get(:flush_interval))
    %{state | flush_timer: timer}
  end
end
