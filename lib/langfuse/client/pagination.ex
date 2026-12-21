defmodule Langfuse.Client.Pagination do
  @moduledoc false

  def validate_pages(n) when is_integer(n) and n > 0, do: :ok
  def validate_pages(_), do: {:error, :invalid_max_pages}

  def all(opts, fetch), do: all(opts, fetch, Keyword.get(opts, :max_pages, 100))

  def all(opts, fetch, max_pages) do
    start(opts, fetch, max_pages, [], &collect/3)
  end

  defp collect(rows, acc, true), do: {:ok, Enum.reverse(acc, rows)}
  defp collect(rows, acc, false), do: {:more, Enum.reverse(rows, acc)}

  def first(opts, fetch, match \\ fn _ -> true end) do
    max_pages = Keyword.get(opts, :max_pages, 100)

    start(opts, fetch, max_pages, nil, fn rows, _, last? ->
      case Enum.find(rows, match) do
        nil when last? -> {:error, :not_found}
        nil -> {:more, nil}
        row -> {:ok, row}
      end
    end)
  end

  defp validate_page({:ok, %{"data" => rows} = page}) when is_list(rows) do
    with meta when is_map(meta) <- Map.get(page, "meta", %{}),
         cursor when is_nil(cursor) or is_binary(cursor) <- meta["cursor"] do
      {:ok, rows, cursor}
    else
      _ -> {:error, {:unexpected_response, page}}
    end
  end

  defp validate_page({:ok, page}), do: {:error, {:unexpected_response, page}}
  defp validate_page(error), do: error

  defp start(opts, fetch, max_pages, acc, reduce) do
    with :ok <- validate_pages(max_pages) do
      walk(opts, fetch, max_pages, MapSet.new(), acc, reduce)
    end
  end

  defp walk(opts, fetch, max_pages, seen, acc, reduce) do
    cursor = opts[:cursor]

    cond do
      MapSet.member?(seen, cursor) ->
        {:error, :repeated_cursor}

      MapSet.size(seen) == max_pages ->
        {:error, :max_pages_exceeded}

      true ->
        with {:ok, rows, next} <- validate_page(fetch.(opts)),
             {:more, acc} <- reduce.(rows, acc, next in [nil, ""]) do
          walk(
            Keyword.put(opts, :cursor, next),
            fetch,
            max_pages,
            MapSet.put(seen, cursor),
            acc,
            reduce
          )
        end
    end
  end
end
