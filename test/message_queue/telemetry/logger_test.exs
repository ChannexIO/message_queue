defmodule MessageQueue.Telemetry.LoggerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MessageQueue.Telemetry
  alias MessageQueue.Telemetry.Logger, as: TelemetryLogger

  @handler_id "message-queue-logger-test"

  setup do
    :ok = Telemetry.attach_default_logger(handler_id: @handler_id)
    on_exit(fn -> Telemetry.detach_default_logger(handler_id: @handler_id) end)
  end

  describe "level/2" do
    test "logs a failed or a retried publish and skips a first-try success" do
      assert TelemetryLogger.level([:publish, :stop], %{outcome: :error, retries: 3}) == :error
      assert TelemetryLogger.level([:publish, :stop], %{outcome: :ok, retries: 1}) == :info
      assert TelemetryLogger.level([:publish, :stop], %{outcome: :ok, retries: 0}) == :skip
    end

    test "gives a queue delete the levels of a publish" do
      assert TelemetryLogger.level([:delete_queue, :stop], %{outcome: :error, retries: 3}) == :error
      assert TelemetryLogger.level([:delete_queue, :stop], %{outcome: :ok, retries: 1}) == :info
      assert TelemetryLogger.level([:delete_queue, :stop], %{outcome: :ok, retries: 0}) == :skip
      assert TelemetryLogger.level([:delete_queue, :exception], %{}) == :error
    end

    test "skips a handled message and logs every exception at error" do
      assert TelemetryLogger.level([:consume, :stop], %{outcome: :error}) == :skip
      assert TelemetryLogger.level([:consume, :exception], %{}) == :error
      assert TelemetryLogger.level([:publish, :exception], %{}) == :error
    end

    test "gives the connect and connection events their levels" do
      assert TelemetryLogger.level([:retry], %{}) == :warning
      assert TelemetryLogger.level([:connect, :ok], %{}) == :info
      assert TelemetryLogger.level([:connect, :error], %{}) == :error
      assert TelemetryLogger.level([:connection, :down], %{}) == :warning
      assert TelemetryLogger.level([:connection, :blocked], %{}) == :warning
      assert TelemetryLogger.level([:connection, :unblocked], %{}) == :info
    end
  end

  describe "the attached handler" do
    test "writes one sorted key=value line for a retry" do
      log =
        capture_log(fn ->
          Telemetry.retry(%{
            attempt: 2,
            delay: 1987,
            remaining: 40_000,
            operation: :publish,
            message_id: "msg_1",
            error: "MessageQueue service unavailable",
            final: false,
            fun: &Function.identity/1
          })
        end)

      assert log =~
               ~s([MessageQueue] retry attempt=2 delay=1987 error="MessageQueue service unavailable" ) <>
                 ~s(final=false message_id="msg_1" operation=:publish remaining=40000)
    end

    test "logs a connect error with the component and the reason" do
      log = capture_log(fn -> Telemetry.connect_error(MyApp.Consumer, {:error, :econnrefused}) end)

      assert log =~ "[error]"
      assert log =~ "[MessageQueue] connect.error component=MyApp.Consumer reason={:error, :econnrefused}"
    end

    test "logs a retried publish with duration_ms and drops the span internals" do
      metadata = Telemetry.publish_metadata(:publish, "tasks", 1, "m1")
      log = capture_log(fn -> Telemetry.span_publish(metadata, fn -> {:ok, %{retries: 2, message_id: "m1"}} end) end)

      assert log =~ ~r/\[MessageQueue\] publish\.stop duration_ms=\d+ message_count=1 message_id="m1" /
      assert log =~ ~s(outcome=:ok queue="tasks" retries=2)
      refute log =~ "telemetry_span_context"
      refute log =~ "monotonic_time"
    end

    test "stays silent for a first-try publish and a handled message" do
      publish = Telemetry.publish_metadata(:publish, "tasks", 1, nil)
      consume = Telemetry.consume_metadata(MyApp.Consumer, "tasks", %{})

      assert capture_log(fn ->
               Telemetry.span_publish(publish, fn -> {:ok, %{retries: 0, message_id: nil}} end)
               Telemetry.span_consume(consume, fn -> :ok end)
             end) == ""
    end

    test "logs its own failure and does not raise, so it stays attached" do
      log =
        capture_log(fn ->
          assert TelemetryLogger.handle_event([:message_queue, :unknown, :event], %{}, %{}, nil) == :ok
        end)

      assert log =~ "[MessageQueue] telemetry logger failed on [:message_queue, :unknown, :event]"
    end

    test "bounds a large reason" do
      log = capture_log(fn -> Telemetry.connection_down(Enum.to_list(1..1_000), 0) end)

      assert log =~ "..."
      assert byte_size(log) < 1_000
    end
  end

  describe "attach_default_logger/1" do
    test "answers ok on a second attach and detaches once" do
      assert Telemetry.attach_default_logger(handler_id: @handler_id) == :ok
      assert Telemetry.detach_default_logger(handler_id: @handler_id) == :ok
      assert Telemetry.detach_default_logger(handler_id: @handler_id) == {:error, :not_found}
    end

    test "skips the span start events" do
      assert handler_ids([:message_queue, :connect, :ok]) == [@handler_id]
      assert handler_ids([:message_queue, :publish, :start]) == []
    end
  end

  describe "default_logger?/0" do
    setup do
      previous = Application.fetch_env(:message_queue, :default_logger)
      on_exit(fn -> restore_default_logger(previous) end)
    end

    test "is true unless the app sets default_logger to false" do
      Application.delete_env(:message_queue, :default_logger)
      assert Telemetry.default_logger?()

      Application.put_env(:message_queue, :default_logger, true)
      assert Telemetry.default_logger?()

      Application.put_env(:message_queue, :default_logger, false)
      refute Telemetry.default_logger?()
    end
  end

  defp handler_ids(event) do
    event
    |> :telemetry.list_handlers()
    |> Enum.map(& &1.id)
    |> Enum.filter(&(&1 == @handler_id))
  end

  defp restore_default_logger({:ok, value}), do: Application.put_env(:message_queue, :default_logger, value)
  defp restore_default_logger(:error), do: Application.delete_env(:message_queue, :default_logger)
end
