# Langfuse

[![Hex.pm](https://img.shields.io/hexpm/v/langfuse.svg)](https://hex.pm/packages/langfuse)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/langfuse)

Langfuse is a community Elixir client for [Langfuse](https://langfuse.com).
Use it to see what went into a model call, what came back, and how long each
step took. This SDK is not affiliated with Langfuse GmbH.

Version 0.3 targets Langfuse Cloud and self-hosted v4. If you're on 0.2,
read the [migration guide](docs/upgrading-to-0.3.md) before upgrading.

## Send your first trace

Add `{:langfuse, "~> 0.3.0"}` to `deps/0` in `mix.exs` and run `mix deps.get`.
Set `LANGFUSE_PROJECT_ID` and `LANGFUSE_SECRET_KEY` in your environment.
If your project uses a public key instead of a project ID, set
`LANGFUSE_PUBLIC_KEY` and leave `LANGFUSE_PROJECT_ID` unset.

The default host is `https://cloud.langfuse.com`. Set `LANGFUSE_HOST` to
your instance URL if you use a different region or host Langfuse yourself.

Use one project per running application. Call `Langfuse.flush()` before changing
hosts or credentials. The SDK keeps prompt caches separate and drops queued
events for the old destination with `:destination_changed` rather than sending
them to the new one.

Start `iex -S mix` and try this with a sample question and answer:

```elixir
true = Langfuse.auth_check()

question = "What is the capital of Japan?"
answer = "Tokyo"
trace = Langfuse.trace(name: "geography", session_id: "quiz-1")
span = Langfuse.span(trace, name: "answer-question", input: question)

generation =
  span
  |> Langfuse.generation(name: "answer", model: "gpt-4", input: question)
  |> Langfuse.update(output: answer, usage: %{input: 7, output: 1})
  |> Langfuse.end_observation()

span |> Langfuse.update(output: answer) |> Langfuse.end_observation()
Langfuse.score(generation, name: "correct", data_type: :boolean, value: true)
:ok = Langfuse.flush()
```

Look for `geography` in Langfuse. You should see `answer` nested under
`answer-question`. The example records a response you supply. It doesn't
call a model. In your app, start the generation before the call and pass
the actual response and token counts to `update/2`.

`trace/1` only creates local context. Ending a span or generation queues it
for export. For a single point in time, use `Langfuse.event/2` instead.
Events go straight into the queue.

## Trace a function

Use `@observe` when you want the SDK to time a function and finish the span
for you. Calls to other observed functions in the same process appear as
children. This example records the result but keeps the raw text out of the trace.

```elixir
defmodule Quiz do
  use Langfuse.Instrumentation

  @observe name: "check-answer", capture_input: false
  def correct?(answer), do: String.trim(answer) == "Tokyo"
end
```

By default `@observe` captures arguments and return values, including tuples
as JSON arrays. Use `capture_output: false` to omit the result. Keep secrets
out of names, IDs and error messages. To redact sensitive fields in maps,
set `config :langfuse, masking: [enabled: true]` in `config/runtime.exs`.
See [Masking](https://hexdocs.pm/langfuse/Langfuse.Masking.html) for custom rules.

## Use a saved prompt

For a text prompt named `quiz` with a `{{country}}` variable:

```elixir
alias Langfuse.Prompt

{:ok, prompt} = Prompt.get("quiz", label: "production")
question = Prompt.compile(prompt, %{country: "Japan"})
```

Pass `input: question`, `prompt_name: prompt.name` and
`prompt_version: prompt.version` to `Langfuse.generation/2` to link the
call to the exact version you used. You can also pin `version: 2` instead
of a label, or supply `fallback: "What is the capital of {{country}}?"`
if the fetch fails. `Prompt.invalidate("quiz")` clears all cached versions
of that prompt.

## Read data back

`Langfuse.Client` makes synchronous API calls. Once Langfuse has indexed
the example above, you can fetch the trace or just the model calls:

```elixir
alias Langfuse.Client

{:ok, summary} = Client.get_trace(trace.id)
{:ok, page} = Client.list_observations(trace_id: trace.id, type: "GENERATION", fields: [:core, :io])
```

For datasets, experiments, model pricing, scores and prompt versions, see the
[Client reference](https://hexdocs.pm/langfuse/Langfuse.Client.html).
For endpoints without a wrapper, `Client.get/2`, `post/2`, `patch/2` and
`delete/1` take a path starting with `/api/public/`.

## Batching and shutdown

In a long-running app you rarely need `flush/1`. The worker exports up to
100 events at a time and flushes every five seconds. When the queue reaches
2,048 events, it drops new arrivals and emits `[:langfuse, :ingestion, :drop]`.
Watch that event if you're tuning the queue in `config/runtime.exs`.

```elixir
config :langfuse,
  environment: "production",
  batch_size: 100,
  flush_interval: 5_000,
  max_queue_size: 2_048
```

Use one project per running SDK instance. Don't switch projects while events
are queued or prompts are cached. See [Config](https://hexdocs.pm/langfuse/Langfuse.Config.html)
for TLS and retry options, and [Telemetry](https://hexdocs.pm/langfuse/Langfuse.Telemetry.html)
for events and measurements.

At the end of a script, call `Langfuse.flush(timeout: 10_000)` and check
for `:ok` or `{:error, reason}`. This waits for export, not indexing.
The application also drains the queue on shutdown. `Langfuse.shutdown/1`
stops the worker, so don't call it between requests.

## If you already use OpenTelemetry

Native tracing needs no OpenTelemetry dependencies. To forward existing
spans, add `{:opentelemetry_api, "~> 1.4"}` and `{:opentelemetry, "~> 1.5"}`
to your dependencies. Configure the processor in `config/runtime.exs` before OpenTelemetry starts:

```elixir
config :opentelemetry,
  processors: [Langfuse.OpenTelemetry.Setup.processor_config()]
```

The processor respects sampling and applies SDK masking. If you already have
processors, append this one to the list. Exclude the SDK's own HTTP requests
if your application instruments the HTTP client. The alternative
[direct exporter](https://hexdocs.pm/langfuse/Langfuse.OpenTelemetry.Setup.html)
bypasses SDK masking. Use only one export path per span.

## Run the tests

Run `devenv test` to install locked dependencies, check formatting, run Credo,
build the docs and run the local suite. For day-to-day work, enter `devenv shell`,
run `setup` once, then use `mix test`.

The live tests write records and leave them
in the project. Use a disposable v4 project on a loopback `LANGFUSE_HOST`,
set its credentials as above, then run `test-live` in the shell or use Mix directly:

```sh
mix test test/langfuse/v4_integration_test.exs --include langfuse_live
```

## License

[MIT](LICENSE)
