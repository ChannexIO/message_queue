defmodule MessageQueue.PromEx.PluginTest do
  use ExUnit.Case, async: true

  alias MessageQueue.PromEx.Plugin
  alias MessageQueue.Telemetry, as: MQTelemetry
  alias PromEx.MetricTypes.Event
  alias Telemetry.Metrics.Counter
  alias Telemetry.Metrics.Distribution

  @prefix [:keeper, :prom_ex, :message_queue]

  defp metrics(opts) do
    opts
    |> Plugin.event_metrics()
    |> Enum.flat_map(fn %Event{metrics: metrics} -> metrics end)
    |> Map.new(&{&1.name -- @prefix, &1})
  end

  test "builds every metric under the per-app prefix on a library event" do
    metrics = metrics(otp_app: :keeper)

    assert metrics |> Map.keys() |> Enum.sort() == [
             [:connect, :error, :total],
             [:connection, :blocked, :total],
             [:connection, :down, :total],
             [:connection, :unblocked, :total],
             [:consume, :duration, :milliseconds],
             [:consume, :exception, :total],
             [:publish, :duration, :milliseconds],
             [:retry, :total]
           ]

    assert Enum.all?(Map.values(metrics), &(&1.event_name in MQTelemetry.events()))
  end

  test "builds the publish distribution in milliseconds with the default buckets" do
    %{[:publish, :duration, :milliseconds] => distribution} = metrics(otp_app: :keeper)

    assert %Distribution{event_name: [:message_queue, :publish, :stop], unit: :millisecond} = distribution
    assert distribution.tags == [:operation, :queue, :outcome]
    assert distribution.reporter_options[:buckets] == [5, 10, 25, 50, 100, 250, 500, 1_000, 5_000, 15_000, 60_000]
  end

  test "accepts custom buckets and rejects unsorted ones" do
    %{[:consume, :duration, :milliseconds] => distribution} = metrics(otp_app: :keeper, consume_buckets: [100, 1_000])
    assert distribution.reporter_options[:buckets] == [100, 1_000]

    assert_raise NimbleOptions.ValidationError, fn ->
      Plugin.event_metrics(otp_app: :keeper, publish_buckets: [10, 5])
    end
  end

  test "queue_tag false drops the queue tag from the publish and consume metrics" do
    metrics = metrics(otp_app: :keeper, queue_tag: false)

    assert metrics[[:publish, :duration, :milliseconds]].tags == [:operation, :outcome]
    assert metrics[[:consume, :duration, :milliseconds]].tags == [:consumer, :outcome]
    assert metrics[[:consume, :exception, :total]].tags == [:consumer]
  end

  test "renders the publish tags from the stop metadata of the span" do
    single = MQTelemetry.stop_metadata(MQTelemetry.publish_metadata(:publish, "tasks", 1, nil), :ok)
    fanout = MQTelemetry.stop_metadata(MQTelemetry.publish_metadata(:publish, ["a", "b"], 1, nil), {:error, :nack})
    batch = MQTelemetry.stop_metadata(MQTelemetry.publish_metadata(:publish_all, nil, 3, nil), :ok)

    assert Plugin.publish_tag_values(single) == %{operation: "publish", queue: "tasks", outcome: "ok"}
    assert Plugin.publish_tag_values(fanout) == %{operation: "publish", queue: "a,b", outcome: "error"}
    assert Plugin.publish_tag_values(batch) == %{operation: "publish_all", queue: "", outcome: "ok"}
  end

  test "renders a queue that is not a string and does not raise" do
    odd = MQTelemetry.stop_metadata(MQTelemetry.publish_metadata(:publish, :tasks, 1, nil), :ok)
    mixed = MQTelemetry.stop_metadata(MQTelemetry.publish_metadata(:publish, ["a", :b], 1, nil), :ok)

    assert Plugin.publish_tag_values(odd).queue == ":tasks"
    assert Plugin.publish_tag_values(mixed).queue == "a,:b"
  end

  test "renders the consume tags for a stop and for an exception" do
    start = MQTelemetry.consume_metadata(MyApp.Consumer, "tasks", %{routing_key: "tasks", redelivered: false})

    assert Plugin.consume_tag_values(MQTelemetry.stop_metadata(start, :ok)) ==
             %{consumer: "MyApp.Consumer", queue: "tasks", outcome: "ok"}

    assert Plugin.consume_tag_values(Map.put(start, :kind, :error)).outcome == "exception"
  end

  test "counts retries by operation and connection events without tags" do
    metrics = metrics(otp_app: :keeper)

    assert %Counter{event_name: [:message_queue, :retry], tags: [:operation]} = metrics[[:retry, :total]]
    assert Plugin.retry_tag_values(%{operation: :delete_queue, error: :any}) == %{operation: "delete_queue"}
    assert %Counter{tags: []} = metrics[[:connection, :blocked, :total]]
    assert %Counter{tags: [:component]} = metrics[[:connect, :error, :total]]

    assert Plugin.connect_tag_values(%{component: MyApp.Consumer, reason: :econnrefused}) == %{
             component: "MyApp.Consumer"
           }
  end
end
