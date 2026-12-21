defmodule Langfuse.ContractPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Langfuse.Client.{Aggregation, Pagination}
  alias Langfuse.{Generation, Masking, OTLP, Score}
  alias Langfuse.OpenTelemetry.TraceContext
  alias Langfuse.Test.Helpers

  property "provider usage keeps custom pricing keys for atom and JSON input" do
    check all(
            input <- non_negative_integer(),
            cached <- non_negative_integer(),
            key <- string(:alphanumeric, min_length: 1)
          ) do
      usage = %{prompt_tokens: input, cache_read_input_tokens: cached}
      decoded = usage |> Jason.encode!() |> Jason.decode!()
      assert Generation.format_usage(usage) == Generation.format_usage(decoded)

      assert Generation.format_usage(usage) == %{
               :input => input,
               "cache_read_input_tokens" => cached
             }

      assert Generation.format_usage(%{("custom_" <> key) => cached}) == %{
               ("custom_" <> key) => cached
             }
    end
  end

  property "valid W3C identifiers and sampling survive a round trip" do
    check all(
            t <- integer(1..0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF),
            s <- integer(1..0xFFFFFFFFFFFFFFFF),
            sampled <- boolean()
          ) do
      trace = Base.encode16(<<t::128>>, case: :lower)
      span = Base.encode16(<<s::64>>, case: :lower)
      headers = TraceContext.inject(trace, span, sampled: sampled)

      assert {:ok, %{trace_id: ^trace, parent_id: ^span, sampled: ^sampled}} =
               TraceContext.extract(headers)
    end
  end

  property "malformed trace IDs cannot be propagated" do
    check all(
            id <-
              one_of([constant(String.duplicate("0", 32)), string(:alphanumeric, max_length: 31)])
          ) do
      assert {:error, :invalid_traceparent} =
               TraceContext.extract(%{"traceparent" => "00-#{id}-0123456789abcdef-01"})
    end
  end

  property "cursor pages, including empty ones, preserve order and multiplicity" do
    check all(pages <- list_of(list_of(integer(), max_length: 8), min_length: 1, max_length: 10)) do
      fetch = fn opts ->
        i = String.to_integer(opts[:cursor] || "0")
        next = if i + 1 < length(pages), do: to_string(i + 1)
        {:ok, %{"data" => Enum.fetch!(pages, i), "meta" => %{"cursor" => next}}}
      end

      assert Pagination.all([], fetch, length(pages)) == {:ok, List.flatten(pages)}
    end
  end

  property "trace totals and root IO are independent of child order" do
    check all(costs <- list_of(non_negative_integer(), max_length: 20)) do
      root = %{"id" => "root", "input" => false, "startTime" => "2026-01-01T00:00:00Z"}

      children =
        for cost <- costs,
            do: %{
              "parentObservationId" => "root",
              "totalCost" => cost,
              "startTime" => "2026-01-01T00:00:01Z"
            }

      for rows <- [[root | children], Enum.reverse([root | children])] do
        trace = Aggregation.trace("trace", rows)
        assert trace["input"] == false
        assert trace["totalCost"] == Enum.sum(costs)
      end
    end
  end

  property "non-boolean strings cannot become false scores" do
    check all(value <- string(:printable)) do
      assert {{:error, :invalid_score}, []} =
               Helpers.capture_events(fn ->
                 Score.create("trace", name: "pass", data_type: :boolean, value: value)
               end)
    end
  end

  property "mixed span and generation chains export each handle once with its immediate parent" do
    check all(kinds <- list_of(member_of([:span, :generation]), min_length: 1, max_length: 8)) do
      trace = Langfuse.trace(name: "chain")

      {handles, events} =
        Helpers.capture_events(fn ->
          handles =
            Enum.scan(kinds, trace, fn
              :span, parent -> Langfuse.span(parent, name: "work")
              :generation, parent -> Langfuse.generation(parent, name: "model")
            end)

          Enum.each(Enum.reverse(handles), &Langfuse.end_observation/1)
          Enum.each(handles, &Langfuse.end_observation/1)
          handles
        end)

      ids = Enum.map(handles, & &1.id)
      bodies = Enum.reverse(Enum.map(events, & &1.body))
      assert Enum.map(bodies, & &1.spanId) == ids
      assert Enum.map(bodies, & &1[:parentSpanId]) == [nil | Enum.drop(ids, -1)]
      assert Enum.all?(bodies, &(&1.traceId == trace.id))
    end
  end

  property "text scores enforce the UTF-16 boundary with mixed character widths" do
    check all(pairs <- integer(0..250)) do
      text = String.duplicate("\u{1F600}", pairs) <> String.duplicate("a", 500 - 2 * pairs)

      {_, [event]} =
        Helpers.capture_events(fn ->
          assert :ok = Score.create("trace", name: "note", data_type: :text, value: text)

          assert {:error, :invalid_score} =
                   Score.create("trace", name: "note", data_type: :text, value: text <> "x")
        end)

      assert event.body.value == text
    end
  end

  test "a field that fails masking does not discard sibling attributes" do
    set_masking(true)
    attrs = OTLP.observation_attributes(%{input: [1 | :invalid], output: "ok"})
    assert Helpers.attr(%{attributes: attrs}, "langfuse.observation.input") == "[unencodable]"
    assert Helpers.attr(%{attributes: attrs}, "langfuse.observation.output") == "ok"
  end

  test "disabled manual spans skip masking and serialization" do
    set_masking(true)

    Application.put_env(:langfuse, :masking,
      enabled: true,
      mask_fn: fn value ->
        send(self(), :masked)
        value
      end
    )

    Langfuse.trace(name: "disabled")
    |> Langfuse.span(name: "manual", output: "private")
    |> Langfuse.end_observation()

    refute_received :masked
  end

  property "invalid UTF-8 output leaves the whole batch JSON encodable" do
    check all(prefix <- binary()) do
      output = prefix <> <<255>>

      {^output, [good, bad]} =
        Helpers.capture_events(fn ->
          Langfuse.Instrumentation.observe("good", [], nil, fn -> "ok" end)
          Langfuse.Instrumentation.observe("bad", [], nil, fn -> output end)
        end)

      assert {:ok, _} = Jason.encode([good.body, bad.body])
      assert Helpers.attr(good.body, "langfuse.observation.output") == "ok"
      assert Helpers.attr(bad.body, "langfuse.observation.output") == "[unencodable]"
    end
  end

  property "unmasked tuple results preserve nested data and safely reject opaque values" do
    set_masking(false)

    check all(numbers <- list_of(integer()), opaque <- member_of([self(), make_ref()])) do
      assert ["ok", %{"result" => ["items", ^numbers]}] =
               {:ok, %{result: {:items, numbers}}} |> encoded_output() |> Jason.decode!()

      assert encoded_output({:error, [numbers, opaque]}) == "[unencodable]"
    end
  end

  property "nested tuple outputs remain JSON-encodable and mask sensitive values" do
    set_masking(true)

    check all(layers <- list_of(member_of([:map, :list, :json]), max_length: 4), n <- integer()) do
      nested =
        Enum.reduce(layers, %{password: "hidden-sentinel", id: n}, fn
          :map, acc -> %{child: acc}
          :list, acc -> [acc]
          :json, acc -> Jason.encode!(%{inner: acc})
        end)

      output = {:ok, nested}
      refute inspect(Masking.mask(output)) =~ "hidden-sentinel"
      encoded = encoded_output(output)
      assert ["ok", _] = Jason.decode!(encoded)
      assert encoded =~ "[MASKED]"
      refute encoded =~ "hidden-sentinel"
    end
  end

  defp set_masking(enabled) do
    previous = Application.fetch_env(:langfuse, :masking)

    on_exit(fn ->
      case previous do
        {:ok, opts} -> Application.put_env(:langfuse, :masking, opts)
        :error -> Application.delete_env(:langfuse, :masking)
      end
    end)

    Application.put_env(:langfuse, :masking, enabled: enabled)
  end

  defp encoded_output(output) do
    attrs = OTLP.observation_attributes(%{output: output})
    Helpers.attr(%{attributes: attrs}, "langfuse.observation.output")
  end
end
