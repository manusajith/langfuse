defmodule Langfuse.Client.Aggregation do
  @moduledoc false

  def one(rows, key, id, group) do
    case Enum.filter(rows, &(&1[key] == id)) do
      [] -> {:error, :not_found}
      matching -> {:ok, group.(id, matching)}
    end
  end

  def traces(rows) do
    for {id, items} <- groups(rows, "traceId"), do: trace(id, items)
  end

  def trace(id, items) do
    root =
      Enum.find(items, &(&1["isRootObservation"] == true)) ||
        Enum.find(items, %{}, &is_nil(&1["parentObservationId"]))

    name = first_value(items, "traceName")

    context =
      for key <- ~w(userId sessionId tags release),
          value = first_value([root | items], key),
          into: %{},
          do: {key, value}

    root
    |> Map.take(~w(input output))
    |> Map.merge(context)
    |> Map.merge(%{
      "id" => id,
      "name" => name || root["name"],
      "observations" => items,
      "timestamp" => items |> Enum.map(& &1["startTime"]) |> Enum.min_by(&time_key/1),
      "totalCost" => Enum.reduce(items, 0, fn row, sum -> sum + (row["totalCost"] || 0) end)
    })
  end

  def sessions(rows) do
    for {id, items} <- groups(rows, "sessionId"), do: session(id, items)
  end

  def session(id, items), do: %{"id" => id, "traces" => traces(items)}

  defp groups(rows, key) do
    grouped = Enum.group_by(rows, & &1[key])
    ordered_ids = for row <- rows, not is_nil(row[key]), uniq: true, do: row[key]
    for id <- ordered_ids, do: {id, grouped[id]}
  end

  defp first_value(items, key) do
    Enum.find_value(items, fn item ->
      value = item[key]
      if value not in [nil, "", []], do: value
    end)
  end

  defp time_key(time) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, instant, _offset} -> {0, DateTime.to_unix(instant, :microsecond)}
      {:error, _} -> {1, time}
    end
  end

  defp time_key(_), do: {2, nil}
end
