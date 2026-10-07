defmodule MessageQueue.Telemetry do
  @moduledoc """
  The telemetry events of the RabbitMQ adapter: a span around each publish,
  each queue delete and each consumed message, a retry event, the connect
  results, and the connection state changes. The library writes its logs through
  `MessageQueue.Telemetry.Logger`, which the application attaches at start.

  | Event | Measurements | Metadata |
  | --- | --- | --- |
  | `[:message_queue, :publish, :start]` | `system_time`, `monotonic_time` | `operation`, `queue`, `message_count`, `message_id` |
  | `[:message_queue, :publish, :stop]` | `duration`, `monotonic_time` | the start metadata plus `retries`, `outcome`, and `reason` on an error |
  | `[:message_queue, :publish, :exception]` | `duration`, `monotonic_time` | the start metadata plus `kind`, `reason`, `stacktrace` |
  | `[:message_queue, :delete_queue, :start]` | `system_time`, `monotonic_time` | `operation`, `queue`, `message_id` |
  | `[:message_queue, :delete_queue, :stop]` | `duration`, `monotonic_time` | the start metadata plus `retries`, `outcome`, and `reason` on an error |
  | `[:message_queue, :delete_queue, :exception]` | `duration`, `monotonic_time` | the start metadata plus `kind`, `reason`, `stacktrace` |
  | `[:message_queue, :retry]` | `attempt`, `delay`, `remaining` | `operation`, `message_id`, `error`, `final` |
  | `[:message_queue, :consume, :start]` | `system_time`, `monotonic_time` | `consumer`, `queue`, `routing_key`, `redelivered` |
  | `[:message_queue, :consume, :stop]` | `duration`, `monotonic_time` | the start metadata plus `outcome`, and `reason` on an error |
  | `[:message_queue, :consume, :exception]` | `duration`, `monotonic_time` | the start metadata plus `kind`, `reason`, `stacktrace` |
  | `[:message_queue, :connect, :ok]` | `system_time` | `component`, plus the details of the component |
  | `[:message_queue, :connect, :error]` | `system_time` | `component`, `reason` |
  | `[:message_queue, :connection, :down]` | `remaining` | `reason` |
  | `[:message_queue, :connection, :blocked]` | `system_time` | `reason` |
  | `[:message_queue, :connection, :unblocked]` | `system_time` | none |

  ## Publish

  The publish span covers every retry, so `duration` is the time the caller
  waits, broker confirms included. `operation` is `:publish` or `:publish_all`.
  `queue` is the queue, or the queue list of a fanout, and `nil` for a batch.
  `retries` is the count of retries before the result. A retry emits
  `[:message_queue, :retry]` before its delay. `operation` there is
  `:publish`, `:publish_all` or `:delete_queue`, `remaining` is the retry
  budget left in milliseconds, and `final` marks the last retry of the budget.

  `message_id` is the id from the caller. When the caller gives none, the
  start event carries `nil`. The first retry then creates an id, and the retry
  events and the stop event carry it.

  The delete span has the same shape for `MessageQueue.delete_queue/2`. Its
  `operation` is `:delete_queue`.

  ## Outcome

  | Result | `outcome` | `reason` |
  | --- | --- | --- |
  | `{:error, reason}` | `:error` | `reason` |
  | anything else | `:ok` | absent |

  ## Connect and connection

  `component` is the module that opens the connection or the channel: the
  connection pool, a producer worker, a consumer, or an RPC process. A failed
  connect retries after ten seconds. `:down` fires when a pooled connection
  exits, and `remaining` is the count of connections still open. RabbitMQ
  sends `:blocked` when a memory or disk alarm stops publishes on the
  connection, and `:unblocked` when it clears. The payload never enters the
  metadata: it can be large.

  ## Logs

  `MessageQueue.Application` attaches `attach_default_logger/1` at start.
  Set `config :message_queue, default_logger: false` to log in the app
  instead. `MessageQueue.Telemetry.Logger` lists the level of each event.
  """

  @events [
    [:message_queue, :publish, :start],
    [:message_queue, :publish, :stop],
    [:message_queue, :publish, :exception],
    [:message_queue, :delete_queue, :start],
    [:message_queue, :delete_queue, :stop],
    [:message_queue, :delete_queue, :exception],
    [:message_queue, :retry],
    [:message_queue, :consume, :start],
    [:message_queue, :consume, :stop],
    [:message_queue, :consume, :exception],
    [:message_queue, :connect, :ok],
    [:message_queue, :connect, :error],
    [:message_queue, :connection, :down],
    [:message_queue, :connection, :blocked],
    [:message_queue, :connection, :unblocked]
  ]

  # A span start carries nothing that its stop or exception does not repeat.
  @logged_events Enum.reject(@events, &(List.last(&1) == :start))

  @logger_schema [
    handler_id: [
      type: :string,
      default: "message-queue-logger",
      doc: "The telemetry handler id."
    ]
  ]

  @logger_schema_wrapped NimbleOptions.new!(@logger_schema)

  @type outcome :: :ok | :error
  @type retry_info :: %{retries: non_neg_integer(), message_id: term()}

  @doc "Every event that the library emits."
  @spec events() :: [[atom()]]
  def events, do: @events

  @doc """
  Runs `fun` inside the publish span. `metadata` comes from `publish_metadata/4`.
  `fun` returns `{result, retry_info}`, and the span returns `result`. The
  stop metadata takes `retries` and `message_id` from `retry_info`.
  """
  @spec span_publish(map(), (-> {result, retry_info()})) :: result when result: term()
  def span_publish(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    span_retried([:message_queue, :publish], metadata, fun)
  end

  @doc "Runs `fun` inside the delete span. Same contract as `span_publish/2`, with `delete_queue_metadata/2`."
  @spec span_delete_queue(map(), (-> {result, retry_info()})) :: result when result: term()
  def span_delete_queue(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    span_retried([:message_queue, :delete_queue], metadata, fun)
  end

  defp span_retried(event_prefix, metadata, fun) do
    :telemetry.span(event_prefix, metadata, fn ->
      {result, retry_info} = fun.()

      stop_metadata =
        metadata
        |> Map.merge(retry_info)
        |> stop_metadata(result)

      {result, stop_metadata}
    end)
  end

  @doc "Runs `fun` inside the consume span. `metadata` comes from `consume_metadata/3`."
  @spec span_consume(map(), (-> result)) :: result when result: term()
  def span_consume(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    :telemetry.span([:message_queue, :consume], metadata, fn ->
      result = fun.()
      {result, stop_metadata(metadata, result)}
    end)
  end

  @doc "The start metadata of a publish span."
  @spec publish_metadata(:publish | :publish_all, String.t() | [String.t()] | nil, pos_integer(), term()) :: map()
  def publish_metadata(operation, queue, message_count, message_id) do
    %{operation: operation, queue: queue, message_count: message_count, message_id: message_id}
  end

  @doc "The start metadata of a delete span."
  @spec delete_queue_metadata(String.t(), term()) :: map()
  def delete_queue_metadata(queue, message_id) do
    %{operation: :delete_queue, queue: queue, message_id: message_id}
  end

  @doc "The start metadata of a consume span. `meta` is the AMQP delivery metadata."
  @spec consume_metadata(module(), String.t() | nil, map()) :: map()
  def consume_metadata(consumer, queue, meta) do
    %{
      consumer: consumer,
      queue: queue,
      routing_key: Map.get(meta, :routing_key),
      redelivered: Map.get(meta, :redelivered)
    }
  end

  @doc "The start metadata plus `outcome`, and `reason` on an error."
  @spec stop_metadata(map(), term()) :: map()
  def stop_metadata(metadata, {:error, reason}), do: Map.merge(metadata, %{outcome: :error, reason: reason})
  def stop_metadata(metadata, _result), do: Map.put(metadata, :outcome, :ok)

  @doc "Emits `[:message_queue, :retry]` from the retry state, before the producer waits `delay` milliseconds."
  @spec retry(map()) :: :ok
  def retry(%{attempt: attempt, delay: delay, remaining: remaining} = params) do
    :telemetry.execute(
      [:message_queue, :retry],
      %{attempt: attempt, delay: delay, remaining: remaining},
      Map.take(params, [:operation, :message_id, :error, :final])
    )
  end

  @doc "Emits `[:message_queue, :connect, :ok]`. `details` names the opened resources."
  @spec connect_ok(module(), map()) :: :ok
  def connect_ok(component, details \\ %{}) do
    :telemetry.execute(
      [:message_queue, :connect, :ok],
      %{system_time: System.system_time()},
      Map.put(details, :component, component)
    )
  end

  @doc "Emits `[:message_queue, :connect, :error]`."
  @spec connect_error(module(), term()) :: :ok
  def connect_error(component, reason) do
    :telemetry.execute(
      [:message_queue, :connect, :error],
      %{system_time: System.system_time()},
      %{component: component, reason: reason}
    )
  end

  @doc "Emits `[:message_queue, :connection, :down]`."
  @spec connection_down(term(), non_neg_integer()) :: :ok
  def connection_down(reason, remaining) do
    :telemetry.execute([:message_queue, :connection, :down], %{remaining: remaining}, %{reason: reason})
  end

  @doc "Emits `[:message_queue, :connection, :blocked]`."
  @spec connection_blocked(term()) :: :ok
  def connection_blocked(reason) do
    :telemetry.execute([:message_queue, :connection, :blocked], %{system_time: System.system_time()}, %{reason: reason})
  end

  @doc "Emits `[:message_queue, :connection, :unblocked]`."
  @spec connection_unblocked() :: :ok
  def connection_unblocked do
    :telemetry.execute([:message_queue, :connection, :unblocked], %{system_time: System.system_time()}, %{})
  end

  @doc """
  Attaches `MessageQueue.Telemetry.Logger` to every event but the span
  starts. A second attach answers `:ok`, so a release upgrade is safe.

  #{NimbleOptions.docs(@logger_schema)}
  """
  @spec attach_default_logger(keyword()) :: :ok
  def attach_default_logger(opts \\ []) when is_list(opts) do
    handler_id = handler_id!(opts)

    case :telemetry.attach_many(handler_id, @logged_events, &__MODULE__.Logger.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc """
  Detaches the logger.

  #{NimbleOptions.docs(@logger_schema)}
  """
  @spec detach_default_logger(keyword()) :: :ok | {:error, :not_found}
  def detach_default_logger(opts \\ []) when is_list(opts) do
    opts
    |> handler_id!()
    |> :telemetry.detach()
  end

  @doc false
  @spec default_logger?() :: boolean()
  def default_logger? do
    case Application.fetch_env(:message_queue, :default_logger) do
      {:ok, false} -> false
      _unset_or_true -> true
    end
  end

  defp handler_id!(opts) do
    opts
    |> NimbleOptions.validate!(@logger_schema_wrapped)
    |> Keyword.fetch!(:handler_id)
  end
end
