defmodule Wardmast.CrashReporting.Schema do
  @moduledoc """
  Compile-time loader and runtime validator for the published crash reporting
  schema (`docs/crash-reporting-schema.md`).

  Embedding the doc at compile time ensures releases work without `docs/` on
  disk while keeping `docs/crash-reporting-schema.md` as the single source of
  truth.
  """

  @schema_doc_path Path.expand("../../../../../docs/crash-reporting-schema.md", __DIR__)
  @external_resource @schema_doc_path

  @doc_markdown File.read!(@schema_doc_path)

  @schema_json (case Regex.run(
                       ~r/<!-- schema:v1:begin -->\s*```json\s*(.*?)\s*```\s*<!-- schema:v1:end -->/s,
                       @doc_markdown
                     ) do
                  [_, json] -> Jason.decode!(json)
                  _ -> raise "missing schema:v1 JSON block in #{@schema_doc_path}"
                end)

  @doc "The published schema version string."
  @spec version() :: String.t()
  def version, do: Map.fetch!(@schema_json, "version")

  @doc "The parsed machine-readable schema specification."
  @spec spec() :: map()
  def spec, do: @schema_json

  @doc "The full published Markdown schema document."
  @spec markdown() :: String.t()
  def markdown, do: @doc_markdown

  @doc """
  Validate that a payload map matches the published schema v1 fields, types,
  and maximum byte size.
  """
  @spec validate_payload(map()) :: :ok | {:error, term()}
  def validate_payload(payload) when is_map(payload) do
    with :ok <- check_keys(payload, @schema_json["top_level"], :top_level),
         :ok <- check_timestamp(payload["timestamp"]),
         :ok <- check_enum(payload["namespace"], @schema_json["namespaces"], :namespace),
         :ok <- check_non_empty_string(payload["revision"], :revision),
         :ok <- check_error(payload["error"]),
         :ok <- check_tags(payload["tags"]) do
      check_size(payload)
    end
  end

  def validate_payload(_), do: {:error, :invalid_payload}

  defp check_error(err) when is_map(err) do
    with :ok <- check_keys(err, @schema_json["error"], :error),
         :ok <- check_non_empty_string(err["name"], :error_name),
         :ok <- check_optional_string(err["message"], :error_message) do
      check_backtrace(err["backtrace"])
    end
  end

  defp check_error(_), do: {:error, :invalid_error}

  defp check_tags(tags) when is_map(tags) do
    with :ok <- check_keys(tags, @schema_json["tags"], :tags),
         :ok <- check_enum(tags["component"], @schema_json["components"], :component) do
      if tags["schema_version"] == version() and
           Enum.all?(tags, fn {k, v} -> is_binary(k) and is_binary(v) end) do
        :ok
      else
        {:error, :invalid_tag_values}
      end
    end
  end

  defp check_tags(_), do: {:error, :invalid_tags}

  defp check_keys(map, %{"required" => required, "optional" => optional}, section) do
    keys = MapSet.new(Map.keys(map))
    req = MapSet.new(required)
    allowed = MapSet.new(required ++ optional)

    cond do
      not MapSet.subset?(req, keys) ->
        {:error, {:missing_keys, section, MapSet.to_list(MapSet.difference(req, keys))}}

      not MapSet.subset?(keys, allowed) ->
        {:error, {:unexpected_keys, section, MapSet.to_list(MapSet.difference(keys, allowed))}}

      true ->
        :ok
    end
  end

  defp check_timestamp(ts) when is_integer(ts) and ts > 0, do: :ok
  defp check_timestamp(_), do: {:error, :invalid_timestamp}

  defp check_enum(val, allowed, field) do
    if is_binary(val) and val in allowed, do: :ok, else: {:error, {:invalid_enum, field, val}}
  end

  defp check_non_empty_string(val, _field) when is_binary(val) and byte_size(val) > 0, do: :ok
  defp check_non_empty_string(_, field), do: {:error, {:invalid_string, field}}

  defp check_optional_string(nil, _field), do: :ok
  defp check_optional_string(val, field), do: check_non_empty_string(val, field)

  defp check_backtrace(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: :ok, else: {:error, :invalid_backtrace}
  end

  defp check_backtrace(_), do: {:error, :invalid_backtrace}

  defp check_size(payload) do
    max_bytes = @schema_json["max_body_bytes"]

    case Jason.encode(payload) do
      {:ok, json} when byte_size(json) <= max_bytes -> :ok
      {:ok, _} -> {:error, :payload_too_large}
      {:error, reason} -> {:error, reason}
    end
  end
end
