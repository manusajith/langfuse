defmodule Langfuse.Prompt.Cache do
  @moduledoc false
  use GenServer

  @table :langfuse_prompt_cache

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    {:ok, schedule_purge()}
  end

  @impl true
  def handle_info(:purge, timer) do
    Process.cancel_timer(timer)
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    {:noreply, schedule_purge()}
  end

  defp schedule_purge, do: Process.send_after(self(), :purge, :timer.minutes(1))

  def get(key) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, prompt, expires_at}] when expires_at > now -> {:ok, prompt}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  def put(key, prompt, ttl) do
    expires_at = System.monotonic_time(:millisecond) + ttl
    :ets.insert(@table, {key, prompt, expires_at})
  rescue
    ArgumentError -> false
  end

  def invalidate(name, opts) do
    pattern = {name, opts[:version] || :_, opts[:label] || :_, :_}
    :ets.match_delete(@table, {pattern, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def invalidate_all do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
