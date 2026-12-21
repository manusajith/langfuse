defmodule Langfuse.Instrumentation do
  @moduledoc """
  Macros for automatic function tracing in Langfuse.

  This module provides declarative instrumentation for tracing function
  calls without modifying function bodies. Use these macros to automatically
  capture inputs, outputs, timing, and errors.

  ## Using `@observe`

  The `@observe` attribute marks functions for automatic tracing:

      defmodule MyApp.Pipeline do
        use Langfuse.Instrumentation

        @observe name: "fetch-data"
        def fetch_data(query) do
          # Function body - automatically traced
          {:ok, results}
        end

        @observe as_type: :generation, model: "gpt-4"
        def call_llm(messages) do
          # LLM call - traced as generation
          {:ok, response}
        end
      end

  ## Using `with_trace/2`

  For ad-hoc tracing of code blocks:

      with_trace "process-request", user_id: user.id do
        # Code block is traced
        process(request)
      end

  ## Options

    * `:name` - Custom name for the observation (defaults to function name)
    * `:as_type` - Observation type: `:span` (default) or `:generation`
    * `:capture_input` - Whether to capture function arguments (default: true)
    * `:capture_output` - Whether to capture return value (default: true)
    * `:model` - Model name (for generations)
    * `:metadata` - Static observation metadata

  """

  @doc """
  Enables instrumentation macros in the using module.

  ## Example

      defmodule MyApp.Service do
        use Langfuse.Instrumentation

        @observe name: "my-operation"
        def my_function(arg), do: process(arg)
      end

  """
  defmacro __using__(_opts) do
    quote do
      import Langfuse.Instrumentation, only: [with_trace: 2, with_trace: 3]
      Module.register_attribute(__MODULE__, :observe, accumulate: false)
      @on_definition Langfuse.Instrumentation
      @before_compile Langfuse.Instrumentation
    end
  end

  @doc false
  def __on_definition__(env, kind, name, args, _guards, _body) when kind in [:def, :defp] do
    case Module.get_attribute(env.module, :observe) do
      nil ->
        :ok

      opts ->
        observed = Module.get_attribute(env.module, :langfuse_observed) || []
        arity = length(args)
        entry = {kind, name, arity, opts}
        Module.put_attribute(env.module, :langfuse_observed, [entry | observed])
        Module.delete_attribute(env.module, :observe)
    end
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  @doc false
  defmacro __before_compile__(env) do
    observed = Module.get_attribute(env.module, :langfuse_observed) || []

    overrides =
      for {kind, name, arity, opts} <- observed do
        generate_wrapper(kind, name, arity, opts)
      end

    quote do
      (unquote_splicing(overrides))
    end
  end

  defp generate_wrapper(kind, name, arity, opts) do
    args = Macro.generate_arguments(arity, __MODULE__)
    obs_name = Keyword.get(opts, :name, Atom.to_string(name))

    quote do
      defoverridable [{unquote(name), unquote(arity)}]

      unquote(kind)(unquote(name)(unquote_splicing(args))) do
        Langfuse.Instrumentation.observe(
          unquote(obs_name),
          unquote(Macro.escape(opts)),
          unquote(args),
          fn ->
            super(unquote_splicing(args))
          end
        )
      end
    end
  end

  @current {__MODULE__, :current_observation}

  @doc false
  def observe(name, opts, args, fun) do
    if Langfuse.OTLP.capture_enabled?() do
      do_observe(name, opts, args, fun)
    else
      fun.()
    end
  end

  defp do_observe(name, opts, args, fun) do
    previous = Process.get(@current)

    parent =
      previous ||
        Langfuse.trace(opts |> Keyword.delete(:metadata) |> Keyword.put_new(:name, name))

    input =
      if args && Keyword.get(opts, :capture_input, true) do
        args |> Enum.with_index() |> Map.new(fn {value, index} -> {"arg#{index}", value} end)
      end

    attrs = [name: name, input: input, metadata: opts[:metadata]]

    observation =
      case opts[:as_type] do
        :generation -> Langfuse.generation(parent, Keyword.put(attrs, :model, opts[:model]))
        _ -> Langfuse.span(parent, attrs)
      end

    Process.put(@current, observation)

    try do
      fun.()
    rescue
      error ->
        finish(observation, level: :error, status_message: Exception.message(error))
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        finish(observation, level: :error, status_message: Exception.format_banner(kind, reason))
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        output = if Keyword.get(opts, :capture_output, true), do: result
        finish(observation, output: output)
        result
    after
      if previous, do: Process.put(@current, previous), else: Process.delete(@current)
    end
  end

  defp finish(observation, attrs) do
    observation |> Langfuse.update(attrs) |> Langfuse.end_observation()
  end

  @doc """
  Traces a code block within a span.

  Starts a trace unless an `@observe` function or `with_trace` block is already
  active in this process. Nested calls create child observations on that trace.
  The span automatically captures the block's return value and timing.

  ## Options

    * `:user_id` - User identifier for the trace
    * `:session_id` - Session identifier for the trace
    * `:metadata` - Additional observation metadata
    * `:tags` - Tags for categorization

  ## Examples

      result = with_trace "process-request" do
        fetch_and_process(data)
      end

      result = with_trace "user-action", user_id: current_user.id do
        perform_action(params)
      end

  """
  defmacro with_trace(name, opts \\ [], do: block) do
    quote do
      Langfuse.Instrumentation.observe(unquote(name), unquote(opts), nil, fn -> unquote(block) end)
    end
  end
end
