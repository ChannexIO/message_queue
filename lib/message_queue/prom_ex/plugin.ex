# PromEx is an optional dependency (mix.exs). Compile only when a consuming
# app has it, the same guard PromEx itself uses for its optional plugins.
if Code.ensure_loaded?(PromEx.Plugin) do
  defmodule MessageQueue.PromEx.Plugin do
    # The @moduledoc below renders this list, so it must come first. Only
    # attributes read it. event_metrics/1 reads the wrapped schema.
    @options_schema [
      otp_app: [
        type: :atom,
        required: true,
        doc: "The PromEx metric prefix. PromEx passes the `otp_app` of `use PromEx`."
      ],
      publish_buckets: [
        type: {:custom, __MODULE__, :validate_buckets, []},
        default: [5, 10, 25, 50, 100, 250, 500, 1_000, 5_000, 15_000, 60_000],
        doc: """
        The publish duration buckets, in milliseconds, ascending. A broker confirm takes a few
        milliseconds, and the retry budget of the producer is one minute by default.
        """
      ],
      consume_buckets: [
        type: {:custom, __MODULE__, :validate_buckets, []},
        default: [10, 50, 100, 500, 1_000, 5_000, 30_000, 60_000, 300_000],
        doc: "The consume duration buckets, in milliseconds, ascending."
      ],
      queue_tag: [
        type: :boolean,
        default: true,
        doc: """
        Tag the publish and consume metrics with the queue. Set `false` in an app that
        builds queue names at runtime, for example one queue per webhook host.
        """
      ]
    ]

    @moduledoc """
    The PromEx plugin for the events of `MessageQueue.Telemetry`: the publish
    and consume durations, plus counters for retries, consumer exceptions and
    connection state changes. PromEx validates the options with `NimbleOptions`
    when it starts.

    ## Usage

        def plugins do
          [
            PromEx.Plugins.Application,
            PromEx.Plugins.Beam,
            MessageQueue.PromEx.Plugin
          ]
        end

    ## Options

    #{NimbleOptions.docs(@options_schema)}

    ## Metrics for `otp_app: :keeper`

    | Metric | Type | Tags |
    | --- | --- | --- |
    | `keeper_prom_ex_message_queue_publish_duration_milliseconds` | distribution | `operation`, `queue`, `outcome` |
    | `keeper_prom_ex_message_queue_retry_total` | counter | `operation` |
    | `keeper_prom_ex_message_queue_consume_duration_milliseconds` | distribution | `consumer`, `queue`, `outcome` |
    | `keeper_prom_ex_message_queue_consume_exception_total` | counter | `consumer`, `queue` |
    | `keeper_prom_ex_message_queue_connect_error_total` | counter | `component` |
    | `keeper_prom_ex_message_queue_connection_down_total` | counter | none |
    | `keeper_prom_ex_message_queue_connection_blocked_total` | counter | none |
    | `keeper_prom_ex_message_queue_connection_unblocked_total` | counter | none |

    A batch publish has no queue, so its `queue` tag is `""`. A fanout publish
    joins its queues with `,`. No tag carries an error reason, because a reason
    can hold any term. While the broker blocks publishes, the blocked counter
    is greater than the unblocked counter.
    """

    use PromEx.Plugin

    @options_schema_wrapped NimbleOptions.new!(@options_schema)

    defguardp is_non_empty_list(value) when is_list(value) and value != []

    @impl true
    def event_metrics(opts) do
      validated = NimbleOptions.validate!(opts, @options_schema_wrapped)
      prefix = PromEx.metric_prefix(Keyword.fetch!(validated, :otp_app), :message_queue)
      queue_tag = Keyword.fetch!(validated, :queue_tag)

      [
        publish_metrics(prefix, Keyword.fetch!(validated, :publish_buckets), queue_tag),
        consume_metrics(prefix, Keyword.fetch!(validated, :consume_buckets), queue_tag),
        connection_metrics(prefix)
      ]
    end

    defp publish_metrics(prefix, buckets, queue_tag) do
      Event.build(:message_queue_publish, [
        distribution(prefix ++ [:publish, :duration, :milliseconds],
          event_name: [:message_queue, :publish, :stop],
          measurement: :duration,
          description: "The time a caller waits for one publish, retries included, by queue and outcome.",
          unit: {:native, :millisecond},
          tags: with_queue_tag([:operation, :outcome], queue_tag),
          tag_values: &publish_tag_values/1,
          reporter_options: [buckets: buckets]
        ),
        counter(prefix ++ [:retry, :total],
          event_name: [:message_queue, :retry],
          description: "The producer retries, by operation.",
          tags: [:operation],
          tag_values: &retry_tag_values/1
        )
      ])
    end

    defp consume_metrics(prefix, buckets, queue_tag) do
      Event.build(:message_queue_consume, [
        distribution(prefix ++ [:consume, :duration, :milliseconds],
          event_name: [:message_queue, :consume, :stop],
          measurement: :duration,
          description: "The time one handle_message/3 call takes, by consumer, queue and outcome.",
          unit: {:native, :millisecond},
          tags: with_queue_tag([:consumer, :outcome], queue_tag),
          tag_values: &consume_tag_values/1,
          reporter_options: [buckets: buckets]
        ),
        counter(prefix ++ [:consume, :exception, :total],
          event_name: [:message_queue, :consume, :exception],
          description: "The handle_message/3 calls that raised or exited, by consumer and queue.",
          tags: with_queue_tag([:consumer], queue_tag),
          tag_values: &consume_tag_values/1
        )
      ])
    end

    defp connection_metrics(prefix) do
      Event.build(:message_queue_connection, [
        counter(prefix ++ [:connect, :error, :total],
          event_name: [:message_queue, :connect, :error],
          description: "The failed connects, by the component that retries them.",
          tags: [:component],
          tag_values: &connect_tag_values/1
        ),
        counter(prefix ++ [:connection, :down, :total],
          event_name: [:message_queue, :connection, :down],
          description: "The pooled broker connections that exited."
        ),
        counter(prefix ++ [:connection, :blocked, :total],
          event_name: [:message_queue, :connection, :blocked],
          description: "The broker notices that block publishes on a memory or disk alarm."
        ),
        counter(prefix ++ [:connection, :unblocked, :total],
          event_name: [:message_queue, :connection, :unblocked],
          description: "The broker notices that clear a block."
        )
      ])
    end

    defp with_queue_tag([first | rest], true), do: [first, :queue | rest]
    defp with_queue_tag(tags, false), do: tags

    @doc false
    @spec publish_tag_values(map()) :: %{operation: String.t(), queue: String.t(), outcome: String.t()}
    def publish_tag_values(%{operation: operation, queue: queue, outcome: outcome}) do
      %{operation: Atom.to_string(operation), queue: queue_name(queue), outcome: Atom.to_string(outcome)}
    end

    @doc false
    @spec retry_tag_values(map()) :: %{operation: String.t()}
    def retry_tag_values(%{operation: operation}), do: %{operation: Atom.to_string(operation)}

    @doc false
    @spec connect_tag_values(map()) :: %{component: String.t()}
    def connect_tag_values(%{component: component}), do: %{component: inspect(component)}

    @doc false
    @spec consume_tag_values(map()) :: %{consumer: String.t(), queue: String.t(), outcome: String.t()}
    def consume_tag_values(%{consumer: consumer, queue: queue} = metadata) do
      %{consumer: inspect(consumer), queue: queue_name(queue), outcome: outcome(metadata)}
    end

    defp queue_name(nil), do: ""
    defp queue_name(queue) when is_binary(queue), do: queue
    defp queue_name(queues) when is_list(queues), do: Enum.map_join(queues, ",", &queue_name/1)
    # A raise here makes `:telemetry` detach the handler, and the metrics stop.
    defp queue_name(queue), do: inspect(queue)

    # The exception event has no outcome. Its counter does not read the tag.
    defp outcome(%{outcome: outcome}), do: Atom.to_string(outcome)
    defp outcome(_metadata), do: "exception"

    @doc false
    @spec validate_buckets(term()) :: {:ok, [pos_integer()]} | {:error, String.t()}
    def validate_buckets(buckets) when is_non_empty_list(buckets) do
      cond do
        not Enum.all?(buckets, &positive_integer?/1) ->
          {:error, "expected a non-empty list of positive integers, got: #{inspect(buckets)}"}

        buckets != Enum.sort(buckets) ->
          {:error, "expected the buckets in ascending order, got: #{inspect(buckets)}"}

        true ->
          {:ok, buckets}
      end
    end

    def validate_buckets(other), do: {:error, "expected a non-empty list of positive integers, got: #{inspect(other)}"}

    defp positive_integer?(value), do: is_integer(value) and value > 0
  end
end
