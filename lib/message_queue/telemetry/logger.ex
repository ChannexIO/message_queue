defmodule MessageQueue.Telemetry.Logger do
  @moduledoc """
  The log policy and the handler of `MessageQueue.Telemetry.attach_default_logger/1`.

  `level/2` applies the rows below in order. The first match wins. A fast,
  first-try publish and a handled message stay silent.

  | Event | Level |
  | --- | --- |
  | `[:publish, :stop]` or `[:delete_queue, :stop]` with `outcome: :error` | `:error` |
  | `[:publish, :stop]` or `[:delete_queue, :stop]` with `retries` over 0 | `:info` |
  | `[:publish, :stop]` or `[:delete_queue, :stop]` | `:skip` |
  | `[:retry]` | `:warning` |
  | `[:consume, :stop]` | `:skip` |
  | any `[_, :exception]` | `:error` |
  | `[:connect, :ok]` | `:info` |
  | `[:connect, :error]` | `:error` |
  | `[:connection, :down]` | `:warning` |
  | `[:connection, :blocked]` | `:warning` |
  | `[:connection, :unblocked]` | `:info` |

  A line, for example:

      [MessageQueue] retry attempt=2 delay=1987 error="MessageQueue service unavailable" message_id="msg_1" operation=:publish

  `:telemetry` detaches a handler that raises, and the adapter writes no log
  line itself. Thus `handle_event/4` rescues, logs the failure, and stays attached.
  """

  require Logger

  # Span internals that carry nothing for a reader of the log line.
  @hidden_measurements [:system_time, :monotonic_time, :duration]
  @hidden_metadata [:telemetry_span_context, :stacktrace]

  # A value this long inspects to a line no one reads. Bounds a runaway
  # `reason` instead of a multi-megabyte log line.
  @inspect_limit 50
  @printable_limit 1024

  defguardp is_retried_span(span) when span in [:publish, :delete_queue]

  @doc "The level for `suffix`, the event name after `:message_queue`, and its metadata."
  @spec level([atom()], map()) :: Logger.level() | :skip
  def level([span, :stop], %{outcome: :error}) when is_retried_span(span), do: :error
  def level([span, :stop], %{retries: retries}) when is_retried_span(span) and retries > 0, do: :info
  def level([span, :stop], _metadata) when is_retried_span(span), do: :skip
  def level([:retry], _metadata), do: :warning
  def level([:consume, :stop], _metadata), do: :skip
  def level([_span, :exception], _metadata), do: :error
  def level([:connect, :ok], _metadata), do: :info
  def level([:connect, :error], _metadata), do: :error
  def level([:connection, :down], _metadata), do: :warning
  def level([:connection, :blocked], _metadata), do: :warning
  def level([:connection, :unblocked], _metadata), do: :info

  @doc "The telemetry handler."
  @spec handle_event([atom()], map(), map(), term()) :: :ok
  def handle_event([:message_queue | suffix] = event, measurements, metadata, _config) do
    case level(suffix, metadata) do
      :skip -> :ok
      level -> Logger.log(level, fn -> ["[MessageQueue] ", event_name(suffix), line(measurements, metadata)] end)
    end
  rescue
    error ->
      Logger.error("[MessageQueue] telemetry logger failed on #{inspect(event)}: #{Exception.message(error)}")
  end

  @doc """
  One `key=value` token per field, sorted by key for a stable line. Drops the
  span internals and converts a native `:duration` to `duration_ms`.
  """
  @spec describe(map(), map()) :: String.t()
  def describe(measurements, metadata) do
    metadata
    |> Map.drop(@hidden_metadata)
    |> Map.merge(Map.drop(measurements, @hidden_measurements))
    |> put_duration(measurements)
    |> Enum.sort()
    |> Enum.map_join(" ", &format_pair/1)
  end

  defp line(measurements, metadata) do
    case describe(measurements, metadata) do
      "" -> ""
      description -> [" ", description]
    end
  end

  defp put_duration(fields, %{duration: duration}) when is_integer(duration) do
    Map.put(fields, :duration_ms, System.convert_time_unit(duration, :native, :millisecond))
  end

  defp put_duration(fields, _measurements), do: fields

  defp event_name(suffix), do: Enum.map_join(suffix, ".", &Atom.to_string/1)

  # Bounds a collection (`limit`) and a binary (`printable_limit`), so one
  # runaway value cannot grow the log line without limit.
  defp format_pair({key, value}), do: "#{key}=#{inspect(value, limit: @inspect_limit, printable_limit: @printable_limit)}"
end
