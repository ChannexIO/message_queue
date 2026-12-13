defmodule MessageQueue.Adapters.RabbitMQ.Connection do
  @moduledoc false

  @behaviour MessageQueue.Adapters.Connection

  use GenServer

  alias AMQP.Connection
  alias MessageQueue.Telemetry

  @reconnect_interval to_timeout(second: 10)
  @call_limit to_timeout(second: 2)

  def start_link(_) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @impl true
  def get do
    GenServer.call(__MODULE__, :get)
  end

  # Callbacks

  @impl true
  def init(_) do
    {:ok, [], {:continue, :add_connect}}
  end

  @impl true
  def handle_call(:get, _from, [%{connection: conn, call_count: call_count} | tail_connections])
      when call_count + 1 >= @call_limit do
    {:reply, {:ok, conn}, [%{connection: conn, call_count: call_count + 1} | tail_connections], {:continue, :add_connect}}
  end

  @impl true
  def handle_call(:get, _from, [%{connection: conn, call_count: call_count} | tail_connections]) do
    {:reply, {:ok, conn}, [%{connection: conn, call_count: call_count + 1} | tail_connections]}
  end

  @impl true
  def handle_call(:get, _from, []) do
    {:reply, {:ok, nil}, [], {:continue, :add_connect}}
  end

  @impl true
  def handle_continue(:add_connect, state) do
    case MessageQueue.connection_details() do
      nil -> {:noreply, state}
      connection_details -> connect(connection_details, state)
    end
  end

  @impl true
  def handle_info({:DOWN, _, :process, pid, reason}, connections) do
    remaining = Enum.reject(connections, &(&1.connection.pid == pid))
    Telemetry.connection_down(reason, length(remaining))

    case remaining do
      [] -> {:stop, {:connection_lost, reason}, nil}
      connections -> {:noreply, connections}
    end
  end

  # The broker blocks every publishing connection on one alarm, so the pool
  # reports the state once and does not track it per connection.
  @impl true
  def handle_info({:"connection.blocked", reason}, connections) do
    Telemetry.connection_blocked(reason)
    {:noreply, connections}
  end

  @impl true
  def handle_info({:"connection.unblocked"}, connections) do
    Telemetry.connection_unblocked()
    {:noreply, connections}
  end

  defp connect(connection_details, connections) do
    case Connection.open(connection_details) do
      {:ok, conn} ->
        Process.monitor(conn.pid)
        # This process lives as long as the pool. A replaced or dead handler
        # can close the connection (amqp 4.3.0 `register_blocked_handler/2`).
        :ok = Connection.register_blocked_handler(conn, self())
        Telemetry.connect_ok(__MODULE__, %{connection: conn.pid})
        {:noreply, [%{connection: conn, call_count: 0} | connections]}

      error ->
        Telemetry.connect_error(__MODULE__, error)
        Process.sleep(@reconnect_interval)
        {:noreply, connections, {:continue, :add_connect}}
    end
  catch
    :exit, error ->
      Telemetry.connect_error(__MODULE__, {:exit, error})
      Process.sleep(@reconnect_interval)
      {:noreply, connections, {:continue, :add_connect}}
  end
end
