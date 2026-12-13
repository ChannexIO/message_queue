defmodule MessageQueue.TelemetryTest do
  use ExUnit.Case, async: false

  alias MessageQueue.Adapters.RabbitMQ.Connection
  alias MessageQueue.Adapters.RabbitMQ.ProcessRegistry
  alias MessageQueue.Adapters.RabbitMQ.Producer
  alias MessageQueue.Telemetry
  alias MessageQueue.Utils

  defmodule TestBasic do
    @moduledoc false
    def return(_channel, _pid), do: :ok
    def publish(_channel, _exchange, _routing_key, _payload, _options), do: :ok
  end

  defmodule TestConfirm do
    @moduledoc false
    def select(_channel), do: :ok
    def wait_for_confirms(_channel), do: true
  end

  defmodule TestConsumer do
    @moduledoc false
    use MessageQueue.Adapters.RabbitMQ.Consumer

    def handle_message("fail", _meta, _state), do: {:error, :bad_payload}
    def handle_message("raise", _meta, _state), do: raise("boom")
    def handle_message(_payload, _meta, _state), do: :ok
  end

  @workers_index_counter Module.concat(Producer, WorkersIndexCounter)

  setup do
    previous_modules = Application.get_env(:message_queue, :amqp_modules)
    previous_retry_params = Application.fetch_env(:message_queue, :producer_retry_params)

    Application.put_env(:message_queue, :amqp_modules, %{basic: TestBasic, confirm: TestConfirm})
    {:ok, _} = Utils.update_producer_retry_params(max_total_time: 50, buffer_time: 10, max_delay: 10)
    ref = :telemetry_test.attach_event_handlers(self(), Telemetry.events())

    on_exit(fn ->
      :telemetry.detach(ref)
      restore_env(:amqp_modules, previous_modules)
      restore_retry_params(previous_retry_params)
    end)

    %{ref: ref}
  end

  describe "stop_metadata/2" do
    test "marks an error tuple with its reason" do
      assert %{outcome: :error, reason: :nack, queue: "q"} = Telemetry.stop_metadata(%{queue: "q"}, {:error, :nack})
    end

    test "marks any other result as ok" do
      assert Telemetry.stop_metadata(%{queue: "q"}, :ok) == %{queue: "q", outcome: :ok}
    end
  end

  describe "publish span" do
    setup :start_producer_registry

    test "a confirmed publish emits start and stop with outcome ok", %{ref: ref} do
      register_worker()

      assert :ok = Producer.publish(%{id: 1}, "known.queue", message_type: :json, message_id: "m1")

      start_metadata = %{operation: :publish, queue: "known.queue", message_count: 1, message_id: "m1"}
      assert_received {[:message_queue, :publish, :start], ^ref, %{system_time: _}, metadata}
      assert Map.take(metadata, Map.keys(start_metadata)) == start_metadata
      assert_received {[:message_queue, :publish, :stop], ^ref, %{duration: _}, %{outcome: :ok, retries: 0}}
      refute_received {[:message_queue, :retry], ^ref, _, _}
    end

    test "a batch publish reports the message count and no queue", %{ref: ref} do
      register_worker()
      messages = [{%{id: 1}, "a", [message_type: :json]}, {%{id: 2}, "b", [message_type: :json]}]

      assert :ok = Producer.publish_all(messages, [])

      assert_received {[:message_queue, :publish, :stop], ^ref, _,
                       %{operation: :publish_all, queue: nil, message_count: 2, outcome: :ok}}
    end

    test "a publish with no worker emits a retry and stops with outcome error", %{ref: ref} do
      assert {:error, "MessageQueue service unavailable"} = Producer.publish(%{id: 1}, "known.queue", [])

      assert_received {[:message_queue, :retry], ^ref, %{attempt: 1, delay: delay, remaining: remaining},
                       %{operation: :publish, message_id: "msg_" <> _, error: "MessageQueue service unavailable"}}

      assert delay <= remaining and remaining <= 50

      assert_received {[:message_queue, :publish, :stop], ^ref, _,
                       %{outcome: :error, reason: "MessageQueue service unavailable", retries: retries}}

      assert retries >= 1
    end

    test "a failed publish with no message id reports the created id on the retry and the stop", %{ref: ref} do
      assert {:error, _} = Producer.publish(%{id: 1}, "known.queue", [])

      assert_received {[:message_queue, :publish, :start], ^ref, _, %{message_id: nil}}
      assert_received {[:message_queue, :retry], ^ref, _, %{message_id: "msg_" <> _ = retry_id}}
      assert_received {[:message_queue, :publish, :stop], ^ref, _, %{message_id: ^retry_id}}
    end

    test "a first-try publish keeps the message id of the caller", %{ref: ref} do
      register_worker()

      assert :ok = Producer.publish(%{id: 1}, "known.queue", message_type: :json)

      assert_received {[:message_queue, :publish, :stop], ^ref, _, %{message_id: nil, retries: 0}}
    end

    test "a failed delete_queue returns the bare result and stops its span with outcome error", %{ref: ref} do
      assert {:error, "MessageQueue service unavailable"} = Producer.delete_queue("known.queue", message_id: "d1")

      assert_received {[:message_queue, :delete_queue, :start], ^ref, _,
                       %{operation: :delete_queue, queue: "known.queue", message_id: "d1"}}

      assert_received {[:message_queue, :retry], ^ref, _, %{operation: :delete_queue, message_id: "d1"}}

      assert_received {[:message_queue, :delete_queue, :stop], ^ref, _,
                       %{outcome: :error, reason: "MessageQueue service unavailable", retries: retries}}

      assert retries >= 1
    end
  end

  describe "consume span" do
    @meta %{routing_key: "known.queue", redelivered: false, delivery_tag: 1}
    @state %{channel: nil, options: %{queue: "known.queue"}}

    test "a handled message emits start and stop with the delivery metadata", %{ref: ref} do
      assert {:noreply, @state, :hibernate} = TestConsumer.handle_info({:basic_deliver, "ok", @meta}, @state)

      assert_received {[:message_queue, :consume, :start], ^ref, _,
                       %{consumer: TestConsumer, queue: "known.queue", routing_key: "known.queue", redelivered: false}}

      assert_received {[:message_queue, :consume, :stop], ^ref, %{duration: _}, %{outcome: :ok}}
    end

    test "an error tuple from handle_message stops with outcome error", %{ref: ref} do
      TestConsumer.handle_info({:basic_deliver, "fail", @meta}, @state)

      assert_received {[:message_queue, :consume, :stop], ^ref, _, %{outcome: :error, reason: :bad_payload}}
    end

    test "a raise in handle_message emits exception and raises again", %{ref: ref} do
      assert_raise RuntimeError, "boom", fn -> TestConsumer.handle_info({:basic_deliver, "raise", @meta}, @state) end

      assert_received {[:message_queue, :consume, :exception], ^ref, _, %{kind: :error, reason: %RuntimeError{}}}
    end
  end

  describe "connection events" do
    test "a blocked and an unblocked notice emit their events", %{ref: ref} do
      assert {:noreply, []} = Connection.handle_info({:"connection.blocked", "low on memory"}, [])
      assert {:noreply, []} = Connection.handle_info({:"connection.unblocked"}, [])

      assert_received {[:message_queue, :connection, :blocked], ^ref, %{system_time: _}, %{reason: "low on memory"}}
      assert_received {[:message_queue, :connection, :unblocked], ^ref, %{system_time: _}, %{}}
    end

    test "a lost connection reports the count of connections that remain", %{ref: ref} do
      lost = self()
      kept = spawn(fn -> :ok end)
      connections = [%{connection: %{pid: lost}, call_count: 0}, %{connection: %{pid: kept}, call_count: 0}]

      assert {:noreply, [%{connection: %{pid: ^kept}}]} =
               Connection.handle_info({:DOWN, make_ref(), :process, lost, :killed}, connections)

      assert_received {[:message_queue, :connection, :down], ^ref, %{remaining: 1}, %{reason: :killed}}

      assert {:stop, {:connection_lost, :killed}, nil} =
               Connection.handle_info({:DOWN, make_ref(), :process, kept, :killed}, [hd(tl(connections))])

      assert_received {[:message_queue, :connection, :down], ^ref, %{remaining: 0}, %{reason: :killed}}
    end
  end

  defp start_producer_registry(_context) do
    start_supervised!({Registry, name: ProcessRegistry, keys: :duplicate})
    :ets.new(@workers_index_counter, [:public, :named_table])
    :ok
  end

  defp register_worker, do: ProcessRegistry.register(:producer_workers, :test_channel)

  defp restore_env(key, nil), do: Application.delete_env(:message_queue, key)
  defp restore_env(key, value), do: Application.put_env(:message_queue, key, value)

  defp restore_retry_params({:ok, params}), do: Utils.update_producer_retry_params(params)

  defp restore_retry_params(:error) do
    Application.delete_env(:message_queue, :producer_retry_params)
    :persistent_term.erase({Utils, :producer_retry_params})
  end
end
