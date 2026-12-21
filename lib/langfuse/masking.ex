defmodule Langfuse.Masking do
  @moduledoc """
  Data masking for sensitive information in Langfuse traces.

  This module provides utilities to mask sensitive data (like API keys,
  passwords, credit card numbers) before sending to Langfuse. Masking
  helps comply with data privacy requirements while still enabling
  observability.

  ## Configuration

  Configure masking patterns in your application config:

      config :langfuse,
        masking: [
          enabled: true,
          patterns: [
            {~r/sk-[a-zA-Z0-9]{32,}/, "[MASKED_API_KEY]"},
            {~r/\\b\\d{4}[- ]?\\d{4}[- ]?\\d{4}[- ]?\\d{4}\\b/, "[MASKED_CARD]"},
            {~r/password[\"']?\\s*[:=]\\s*[\"']?[^\"'\\s]+/, "password: [MASKED]"}
          ],
          mask_keys: [:password, :secret, :api_key, :token, :authorization]
        ]

  ## Usage

  Masking is automatically applied when configured. You can also
  apply it manually:

      masked = Langfuse.Masking.mask("My API key is sk-abc123...")
      # => "My API key is [MASKED_API_KEY]"

      masked = Langfuse.Masking.mask_value(%{password: "secret123", name: "test"})
      # => %{password: "[MASKED]", name: "test"}

  ## Custom Masking Function

  For complex masking logic, provide a custom function:

      config :langfuse,
        masking: [
          enabled: true,
          mask_fn: &MyApp.Masking.custom_mask/1
        ]

  """

  @default_patterns [
    {~r/sk-[a-zA-Z0-9]{20,}/, "[MASKED_API_KEY]"},
    {~r/pk-[a-zA-Z0-9]{20,}/, "[MASKED_PUBLIC_KEY]"},
    {~r/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Z|a-z]{2,}\b/, "[MASKED_EMAIL]"}
  ]

  @default_mask_keys [
    :password,
    :secret,
    :api_key,
    :token,
    :authorization,
    :secret_key,
    :private_key
  ]

  @typedoc "Masking configuration options."
  @type config :: [
          enabled: boolean(),
          patterns: [{Regex.t(), String.t()}],
          mask_keys: [atom()],
          mask_fn: (term() -> term()) | nil
        ]

  @doc """
  Masks sensitive data in the given value.

  Applies configured patterns and key-based masking to strings and maps.
  Returns the original value unchanged if masking is disabled.

  ## Examples

      iex> Langfuse.Masking.mask("API key: sk-test1234567890abcdefghij")
      "API key: [MASKED_API_KEY]"

      iex> Langfuse.Masking.mask(%{user: "alice", password: "secret"})
      %{user: "alice", password: "[MASKED]"}

  """
  @spec mask(term()) :: term()
  def mask(value) do
    config = get_config()

    if config[:enabled] do
      case config[:mask_fn] do
        nil -> do_mask(value, config)
        fun when is_function(fun, 1) -> fun.(value)
      end
    else
      value
    end
  end

  @doc """
  Masks a string using configured patterns.

  ## Examples

      iex> Langfuse.Masking.mask_string("Contact: test@example.com")
      "Contact: [MASKED_EMAIL]"

  """
  @spec mask_string(String.t()) :: String.t()
  def mask_string(string) when is_binary(string), do: mask_patterns(string, get_config())
  def mask_string(value), do: value

  @doc """
  Masks sensitive keys in a map.

  Keys matching configured `mask_keys` have their values replaced
  with "[MASKED]".

  ## Examples

      iex> Langfuse.Masking.mask_map(%{username: "alice", password: "secret123"})
      %{username: "alice", password: "[MASKED]"}

  """
  @spec mask_map(map()) :: term()
  def mask_map(map) when is_map(map), do: do_mask(map, get_config())
  def mask_map(value), do: value

  @doc """
  Returns whether masking is enabled.

  ## Examples

      iex> Langfuse.Masking.enabled?()
      false

  """
  @spec enabled?() :: boolean()
  def enabled? do
    config = get_config()
    config[:enabled] == true
  end

  defp do_mask(%_{} = value, config) do
    with {:ok, json} <- Jason.encode(value),
         {:ok, decoded} <- Jason.decode(json) do
      do_mask(decoded, config)
    else
      _ -> "[MASKED]"
    end
  end

  defp do_mask(value, config) when is_binary(value) do
    case String.trim_leading(value) do
      <<head, _::binary>> when head in [?{, ?[] ->
        case Jason.decode(value) do
          {:ok, data} -> data |> do_mask(config) |> Jason.encode!()
          {:error, _} -> mask_patterns(value, config)
        end

      _ ->
        mask_patterns(value, config)
    end
  end

  defp do_mask(value, config) when is_map(value) do
    Map.new(value, fn {key, val} -> {key, mask_field(key, val, config)} end)
  end

  defp do_mask({key, val}, config) do
    [do_mask(key, config), mask_field(key, val, config)]
  end

  defp do_mask(value, config) when is_tuple(value), do: do_mask(Tuple.to_list(value), config)

  defp do_mask(value, config) when is_list(value) do
    Enum.map(value, &do_mask(&1, config))
  end

  defp do_mask(value, _config), do: value

  defp mask_field(key, value, config) do
    if should_mask_key?(key, config[:mask_keys] || @default_mask_keys),
      do: "[MASKED]",
      else: do_mask(value, config)
  end

  defp should_mask_key?(key, mask_keys) when is_atom(key) or is_binary(key) do
    normalized = key |> to_string() |> String.downcase()
    Enum.any?(mask_keys, &(String.downcase(to_string(&1)) == normalized))
  end

  defp should_mask_key?(_key, _mask_keys), do: false

  defp get_config do
    Application.get_env(:langfuse, :masking, [])
  end

  defp mask_patterns(value, config) do
    Enum.reduce(config[:patterns] || @default_patterns, value, fn {pattern, replacement}, acc ->
      Regex.replace(pattern, acc, replacement)
    end)
  end
end
