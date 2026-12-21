# Upgrading to 0.3 (Langfuse v4)

Use 0.3 with Langfuse Cloud or a self-hosted v4 server that accepts batches
at `POST /api/public/scores`. If you still use v3 ingestion, stay on 0.2.x.

Change the dependency to `{:langfuse, "~> 0.3.0"}` and run `mix deps.update langfuse`.
Your public and secret keys still work. For Bearer authentication, set
`LANGFUSE_PROJECT_ID` alongside `LANGFUSE_SECRET_KEY`. The project ID takes
precedence over the public key. Run `Langfuse.auth_check()` in IEx to check
that the credentials can access the project.

## Find calls to `Langfuse.trace/1`

In 0.2, creating a trace sent a record. In 0.3, the trace holds context for
observations. If you only create a trace and call `flush/0`, nothing appears
in Langfuse.

For a request that previously put everything on the trace, give the work a
root span. Keep your own request ID in metadata:

```elixir
trace = Langfuse.trace(name: "search", metadata: %{request_id: "req-42"})
span = Langfuse.span(trace, name: "search", input: "Tokyo")

span
|> Langfuse.update(output: ["Tokyo Station"])
|> Langfuse.end_observation()
```

If you already create a span or generation for the request, use that one.
For a point-in-time record, `Langfuse.event(trace, name: "cache-hit")`
queues the event immediately.

Let the SDK generate IDs unless you need to join an existing trace. OTLP
requires nonzero hexadecimal IDs: 32 digits for a trace and 16 for an observation.

## Check where you finish each observation

`Langfuse.update/2` returns a new value. Pass that value to
`end_observation/1`, as in the example above. Setting `:end_time` also
finishes the observation. Only the first completion counts, even if two
processes hold copies. Keep open handles on the same BEAM node and don't
serialize them.

Set trace attributes before you create children. `Langfuse.Trace.update/2`
changes only the returned trace. It can't change a span you already opened.
Trace input, output and an explicit `:timestamp` supply defaults for root
observations. To record a response that arrives later, update the open span.

Native tracing sends OTLP/HTTP JSON with `x-langfuse-ingestion-version: 4`.
You don't need an OpenTelemetry dependency. If you already export spans via
OpenTelemetry, choose either the Langfuse processor or the direct exporter
for those spans. Only the processor applies SDK masking.

## Check export errors

`flush/1` waits for queued observations and scores. It doesn't finish open
spans. Scores travel in a separate request, so one export can succeed even
when the other fails.

Handle `{:error, reason}` as well as `:ok`. A failure can come from an
automatic batch since your last flush. The worker doesn't keep failed batches.
Check what the server accepted before retrying. To update a score, reuse
both its `:id` and its original `:timestamp` (a `DateTime`).

Use `flush/1` if you plan to keep tracing. `shutdown/1` drains batches in
sequence and stops the worker. The caller waits 30 seconds by default.
`Langfuse.shutdown(timeout: 60_000)` gives it a minute. If the call times
out, the worker keeps draining while the application runs.

## Replace page numbers with cursors

`list_observations/1`, `list_scores/1` and `list_prompts/1` return one page.
Pass the cursor back with the same filters. An empty page can still have a
next cursor:

```elixir
alias Langfuse.Client

opts = [fields: [:core, :io], limit: 50]
{:ok, page} = Client.list_observations(opts)

case get_in(page, ["meta", "cursor"]) do
  cursor when cursor in [nil, ""] -> :done
  cursor -> Client.list_observations(Keyword.put(opts, :cursor, cursor))
end
```

For observations, request `:model`, `:usage` or `:prompt` in `:fields` when
you need them. `:expand_metadata` takes a list of keys or a comma-separated
string, not a boolean. For scores, `:observation_id` needs a `:trace_id`.
The scores API no longer accepts `:user_id` or `:trace_tags`.

### Trace and session reads

The SDK groups observations to build traces and sessions. Filters apply
before grouping, so a filter that excludes the root can leave out its output.

| Calls | I/O | Default `:max_pages` |
| --- | --- | --- |
| `list_traces/1`, `list_sessions/1` | Pass `fields: [:io]` to include it | 10 |
| `get_trace/2`, `get_session/2` | Included | 100 |

`:limit` controls the number of observations per page, not the number of
traces. If the SDK would need another page, it returns
`{:error, :max_pages_exceeded}` rather than a partial total. Narrow the time
range or raise `:max_pages`.

## Replace dataset runs with experiments

Reuse the same experiment ID and name for the whole run. Create one root
observation per dataset item. Given a dataset, an item and your model's result:

```elixir
experiment = %{
  id: experiment_id,
  name: "baseline",
  dataset_id: dataset["id"],
  item_id: item["id"],
  expected_output: item["expectedOutput"]
}

Langfuse.trace(name: "evaluate", experiment: experiment)
|> Langfuse.span(name: "evaluate", input: item["input"], output: result)
|> Langfuse.end_observation()
```

Read results with `Langfuse.Client.list_experiments/1` and
`Langfuse.Client.list_experiment_items/1`. The old `create_dataset_run/1`,
`create_dataset_run_item/1`, `delete_dataset_run/2` and `delete_dataset/1`
return `{:error, :unsupported_operation}`.