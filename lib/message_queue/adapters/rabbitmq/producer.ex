defmodule MessageQueue.Adapters.RabbitMQ.Producer do
  @moduledoc false

  @behaviour MessageQueue.Adapters.Producer

  use Supervisor

  alias MessageQueue.Adapters.Producer
  alias MessageQueue.Adapters.RabbitMQ.ProcessRegistry
  alias MessageQueue.Adapters.RabbitMQ.ProducerWorker
  alias MessageQueue.Telemetry
  alias MessageQueue.Utils

  @default_workers_count 2
  @workers_index_counter Module.concat(__MODULE__, WorkersIndexCounter)

  defguardp pos_integer(term) when is_integer(term) and term > 0

  @impl Producer
  def publish(message, queue, options) do
    message_id = options[:message_id]

    :publish
    |> Telemetry.publish_metadata(queue, 1, message_id)
    |> Telemetry.span_publish(fn ->
      retry(:publish, message_id, fn -> request_worker({:publish, message, queue, options}) end)
    end)
  end

  @impl Producer
  def publish_all([], _options), do: :ok

  def publish_all(messages, options) do
    message_id = options[:message_id]

    :publish_all
    |> Telemetry.publish_metadata(nil, length(messages), message_id)
    |> Telemetry.span_publish(fn ->
      retry(:publish_all, message_id, fn -> request_worker({:publish_all, messages, options}) end)
    end)
  end

  @impl Producer
  def delete_queue(queue, options) do
    message_id = options[:message_id]

    queue
    |> Telemetry.delete_queue_metadata(message_id)
    |> Telemetry.span_delete_queue(fn ->
      retry(:delete_queue, message_id, fn -> request_worker({:delete_queue, queue, options}) end)
    end)
  end

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @doc false
  def start_link(init_args) do
    Supervisor.start_link(__MODULE__, init_args, name: __MODULE__)
  end

  @impl Supervisor
  def init(_init_arg) do
    :ets.new(@workers_index_counter, [:public, :named_table])

    children = [
      {Registry, name: ProcessRegistry, keys: :duplicate},
      set_workers_supervisor_specs()
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp set_workers_supervisor_specs do
    workers_supervisor_name = Module.concat(__MODULE__, WorkersSupervisor)
    workers_supervisor_options = [name: workers_supervisor_name, strategy: :one_for_one]

    %{
      id: workers_supervisor_name,
      type: :supervisor,
      start: {Supervisor, :start_link, [set_workers_specs(), workers_supervisor_options]}
    }
  end

  defp set_workers_specs do
    for index <- 1..get_workers_count() do
      Supervisor.child_spec(ProducerWorker, id: {ProducerWorker, index})
    end
  end

  defp get_workers_count do
    :message_queue
    |> Application.get_env(:producer_workers_count)
    |> format_workers_count()
  end

  defp format_workers_count(count) when is_binary(count) do
    case Integer.parse(count) do
      {count, ""} when count > 0 -> count
      _ -> @default_workers_count
    end
  end

  defp format_workers_count(nil), do: @default_workers_count
  defp format_workers_count(count) when pos_integer(count), do: count
  defp format_workers_count(_count), do: @default_workers_count

  defp request_worker(request) do
    case get_worker_channel() do
      {:ok, channel} -> ProducerWorker.request(channel, request)
      {:error, :no_workers} -> {:error, "MessageQueue service unavailable"}
    end
  catch
    :exit, error -> {:error, "MessageQueue service unavailable: #{inspect(error)}"}
  end

  defp get_worker_channel do
    workers = ProcessRegistry.lookup(:producer_workers)

    case Enum.count(workers) do
      0 ->
        {:error, :no_workers}

      workers_count ->
        next_index = get_and_increment_worker_index(workers_count)
        {_pid, channel} = Enum.at(workers, rem(next_index, workers_count))
        {:ok, channel}
    end
  end

  defp get_and_increment_worker_index(workers_count) do
    default = {_value_pos = 2, _default_value = -1}
    update_operation = {_value_pos = 2, _incr = 1, _threshold = workers_count, _set_value = 1}
    :ets.update_counter(@workers_index_counter, :worker_index, update_operation, default)
  end

  defp retry(operation, message_id, fun) do
    %{}
    |> Map.put(:operation, operation)
    |> Map.put(:message_id, message_id)
    |> Map.put(:attempt, 0)
    |> Map.put(:start_time, current_monotonic_time())
    |> Map.put(:fun, fun)
    |> retry(fun.())
  end

  # Returns `{result, retry_info}`: the span reports the retry count and the
  # message id, which the first retry creates when the caller gave none.
  defp retry(params, :ok), do: {:ok, retry_info(params)}

  defp retry(params, {:error, error}) when params.attempt == 0 do
    retry_params = Utils.producer_retry_params()

    params
    |> Map.update!(:message_id, &set_message_id/1)
    |> Map.put(:max_total_time, retry_params[:max_total_time])
    |> Map.put(:max_delay, retry_params[:max_delay])
    |> Map.put(:buffer_time, retry_params[:buffer_time])
    |> Map.put(:error, error)
    |> set_retry_delay()
    |> retry()
  end

  defp retry(params, {:error, error}) do
    params
    |> Map.put(:error, error)
    |> set_retry_delay()
    |> retry()
  end

  defp retry(params) when params.retry do
    Telemetry.retry(params)
    Process.sleep(params.delay)
    retry(params, params.fun.())
  end

  defp retry(params), do: {{:error, params.error}, retry_info(params)}

  defp retry_info(params), do: %{retries: params.attempt, message_id: params.message_id}

  defp set_retry_delay(params) do
    now = current_monotonic_time()
    delay = delay_for_error_request(params)
    elapsed = now - params.start_time
    remaining = params.max_total_time - elapsed

    cond do
      elapsed + delay <= params.max_total_time ->
        schedule_retry(params, delay, remaining, false)

      remaining > params.buffer_time ->
        schedule_retry(params, remaining - jitter(params.buffer_time), remaining, true)

      true ->
        Map.put(params, :retry, false)
    end
  end

  defp schedule_retry(params, delay, remaining, final) do
    params
    |> Map.update!(:attempt, &(&1 + 1))
    |> Map.merge(%{retry: true, delay: delay, remaining: remaining, final: final})
  end

  defp set_message_id(nil) do
    timestamp = System.os_time()
    suffix = Base.encode32(:crypto.strong_rand_bytes(4), padding: false)
    "msg_#{timestamp}_#{suffix}"
  end

  defp set_message_id(message_id), do: message_id

  defp current_monotonic_time, do: System.monotonic_time(:millisecond)

  defp delay_for_error_request(params) do
    2
    |> Integer.pow(params.attempt)
    |> :timer.seconds()
    |> min(params.max_delay)
    |> jitter()
  end

  # Add jitter: 80%–100% of delay to prevent multiple requests from trying
  # to execute at the same time
  defp jitter(delay) do
    min = trunc(delay * 0.8)
    Enum.random(min..delay)
  end
end
