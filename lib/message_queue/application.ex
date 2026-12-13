defmodule MessageQueue.Application do
  @moduledoc false

  use Application

  alias MessageQueue.Connection
  alias MessageQueue.Producer
  alias MessageQueue.RPCClient
  alias MessageQueue.RPCServer
  alias MessageQueue.Telemetry

  def start(_type, _args) do
    # Attach before the children start, so the first connect result logs.
    if Telemetry.default_logger?(), do: Telemetry.attach_default_logger()

    children = [
      Connection,
      Producer,
      RPCClient,
      RPCServer
    ]

    opts = [strategy: :one_for_one, name: __MODULE__, max_restarts: 100]
    Supervisor.start_link(children, opts)
  end
end
