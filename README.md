# MessageQueue

## Usage

### Configuration

```elixir
# in config/config.exs

config :message_queue,
  app_name: my_app,
  adapter: :rabbitmq,
  rpc_modules: [SampleModule]
```

* `app_name` - name of your application
* `adapter` - kind of adapter. Possible values: `:rabbitmq`, `:sandbox`
* `rpc_modules` - modules are available for remote call

### Using Adapters

An adapter is a set of instructions for how to communicate with a specific service.

MessageQueue provides adapters for use RabbitMQ and for testing. To use these adapters, declare them in the environment configuration.

You can create new adapters for any environment by implementing the `MessageQueue.Adapters.Producer`, `MessageQueue.Adapters.Consumer`, `MessageQueue.Adapters.RPCServer`, `MessageQueue.Adapters.RPCCclient` or `MessageQueue.Adapters.Connection` behaviour.

```elixir
config :message_queue,
  adapter: MessageQueue.CustomLocalAdapter
```

In that case you must define module(s) for specific logic. 

**Follow the naming convention!**

For example:

```
MessageQueue.CustomLocalAdapter.Producer
MessageQueue.CustomLocalAdapter.Consumer
MessageQueue.CustomLocalAdapter.RPCServer
MessageQueue.CustomLocalAdapter.RPCClient
MessageQueue.CustomLocalAdapter.Connection
```

### Consumer

```elixir
use MessageQueue.Consumer

def start_link(_opts) do
  GenServer.start_link(__MODULE__, %{queue: "queue", prefetch_count: 1}, name: __MODULE__)
end

def handle_message(payload, meta, state) do
  ...
end
```

### Telemetry

The RabbitMQ adapter emits `:telemetry` events: a span around each publish,
each queue delete and each consumed message, a retry event, and the connection `down`, `blocked` and
`unblocked` events. `MessageQueue.Telemetry` lists every event with its
measurements and metadata, and `MessageQueue.Telemetry.events/0` returns them.

For Prometheus metrics, add `MessageQueue.PromEx.Plugin` to the PromEx plugins of
the app. The app must depend on `prom_ex`, because the library declares it optional.

The library writes no log line itself. At start, the application attaches
`MessageQueue.Telemetry.Logger`, which logs retries, failed publishes, connect
results and connection changes. To log in the app instead, turn it off:

```elixir
config :message_queue, default_logger: false
```

## Development

### Running tests

The test suite mocks all AMQP modules, so no running RabbitMQ is required:

```sh
mix test --no-start
```

### Running the benchmark

Requires a RabbitMQ instance (default on `localhost:5672`):

```sh
mix run --no-start bench/publish_vs_publish_all.exs
```

Override connection details or batch sizes via env vars:

```sh
RABBITMQ_HOST=my-host BATCH_SIZES=10,100,1000 mix run --no-start bench/publish_vs_publish_all.exs
```

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `message_queue` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:message_queue, github: "ChannexIO/message_queue"}
  ]
end
```
