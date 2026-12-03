defmodule Robotis do
  @moduledoc """
  Driver for interfacing with Robotis Dynamixel servos.

  The functions that wait for a reply (`ping/3`, `read/4`, `read_raw/4`,
  `fast_sync_read/4`, and `write/6` and `write_raw/6` when `await_status` is
  `true`) take an optional `timeout` in milliseconds, which defaults to 5000.
  As with `GenServer.call/3`, the caller exits if there's no reply in time.
  """
  use GenServer

  alias Robotis.{Comm, ControlTable, Ping}

  @default_timeout 5_000
  @options ~w(uart_port baud control_table)a

  @type connect() :: %{uart: pid()}
  @type param() :: atom()
  @type servo_id() :: byte()
  @type server() :: atom() | pid()

  @typedoc """
  Result of a ping operation.

  On success, returns a map with the servo's ID, model number, model name, and firmware version.
  On failure, returns an error tuple.
  """
  @type ping_result() ::
          {:ok,
           %{
             id: byte(),
             model_number: non_neg_integer(),
             model: atom(),
             firmware: byte()
           }}
          | {:error, any()}

  @spec ping(server()) :: [ping_result()]
  def ping(pid), do: GenServer.call(pid, :ping)

  @spec ping(server(), servo_id(), timeout()) :: ping_result()
  def ping(pid, servo, timeout \\ @default_timeout),
    do: GenServer.call(pid, {:ping, servo}, timeout)

  @spec read(server(), servo_id(), param(), timeout()) :: {:ok, any()} | {:error, any()}
  def read(pid, servo, param, timeout \\ @default_timeout),
    do: GenServer.call(pid, {:read, servo, param}, timeout)

  @doc """
  Read a parameter from a servo without applying unit conversion.

  Returns the raw integer value from the servo's control table.
  """
  @spec read_raw(server(), servo_id(), param(), timeout()) :: {:ok, integer()} | {:error, any()}
  def read_raw(pid, servo, param, timeout \\ @default_timeout),
    do: GenServer.call(pid, {:read_raw, servo, param}, timeout)

  @spec write(server(), servo_id(), param(), any(), boolean(), timeout()) ::
          :ok | {:error, any()}
  def write(pid, servo, param, value, await_status \\ false, timeout \\ @default_timeout)

  def write(pid, servo, param, value, false, _timeout),
    do: GenServer.cast(pid, {:write, servo, param, value})

  def write(pid, servo, param, value, true, timeout),
    do: GenServer.call(pid, {:write, servo, param, value}, timeout)

  @doc """
  Write a raw integer value to a servo parameter without applying unit conversion.

  The value is written directly to the control table register.
  """
  @spec write_raw(server(), servo_id(), param(), integer(), boolean(), timeout()) ::
          :ok | {:error, any()}
  def write_raw(pid, servo, param, value, await_status \\ false, timeout \\ @default_timeout)

  def write_raw(pid, servo, param, value, false, _timeout),
    do: GenServer.cast(pid, {:write_raw, servo, param, value})

  def write_raw(pid, servo, param, value, true, timeout),
    do: GenServer.call(pid, {:write_raw, servo, param, value}, timeout)

  @spec factory_reset(server(), servo_id()) :: :ok | {:error, any()}
  def factory_reset(pid, servo), do: GenServer.cast(pid, {:factory_reset, servo})

  @spec reboot(server(), servo_id()) :: :ok | {:error, any()}
  def reboot(pid, servo), do: GenServer.cast(pid, {:reboot, servo})

  @spec clear(server(), servo_id()) :: :ok | {:error, any()}
  def clear(pid, servo), do: GenServer.cast(pid, {:clear, servo})

  @spec sync_write(server(), param(), [{servo_id(), any()}]) :: :ok | {:error, any()}
  def sync_write(pid, param, servos_and_values),
    do: GenServer.cast(pid, {:sync_write, param, servos_and_values})

  @spec fast_sync_read(server(), [servo_id()], param(), timeout()) ::
          list({servo_id(), {:ok, any()} | {:error, any()}})
  def fast_sync_read(pid, servos, param, timeout \\ @default_timeout),
    do: GenServer.call(pid, {:fast_sync_read, servos, param}, timeout)

  @doc """
  Start a `Robotis` process without linking it to the caller.

  Takes the same options as `start_link/1`.
  """
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts \\ []) do
    GenServer.start(
      __MODULE__,
      Keyword.take(opts, @options),
      Keyword.drop(opts, @options)
    )
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(
      __MODULE__,
      Keyword.take(opts, @options),
      Keyword.drop(opts, @options)
    )
  end

  @impl true
  def init(opts) do
    port = Keyword.fetch!(opts, :uart_port)
    baud = Keyword.get(opts, :baud, 57_600)
    control_table = Keyword.fetch!(opts, :control_table)

    case Comm.open(port, baud) do
      {:ok, connect} -> {:ok, %{connect: connect, control_table: control_table}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:ping, _, state) do
    {:reply, Comm.ping(state.connect) |> Enum.map(&Ping.decode/1), state}
  end

  def handle_call({:ping, servo_id}, _, state) do
    {:reply, Comm.ping(state.connect, servo_id) |> Ping.decode(), state}
  end

  def handle_call({:read, servo_id, param}, _, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)

    Comm.read(state.connect, servo_id, address, length)
    |> case do
      {:ok, "", _} ->
        {:reply, {:error, :empty_response}, state}

      {:ok, resp, _} ->
        ControlTable.decode_param(state.control_table, param, resp)
        |> case do
          {:ok, value} -> {:reply, {:ok, value}, state}
          err -> {:reply, err, state}
        end

      e ->
        e
    end
  end

  def handle_call({:read_raw, servo_id, param}, _, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)

    case Comm.read(state.connect, servo_id, address, length) do
      {:ok, "", _} -> {:reply, {:error, :empty_response}, state}
      {:ok, resp, _} -> {:reply, {:ok, Robotis.Utils.decode_int(resp)}, state}
      e -> {:reply, e, state}
    end
  end

  def handle_call({:write, servo_id, param, value}, _, state) do
    ControlTable.encode_param(state.control_table, param, value)
    |> case do
      {:ok, address, bytes} ->
        Comm.write_and_await_status(state.connect, servo_id, address, bytes)

      e ->
        e
    end
    |> case do
      {:ok, "", _} -> {:reply, :ok, state}
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call({:write_raw, servo_id, param, value}, _, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)
    bytes = Robotis.Utils.encode_int(value, length)

    case Comm.write_and_await_status(state.connect, servo_id, address, bytes) do
      {:ok, "", _} -> {:reply, :ok, state}
      {:error, error} -> {:reply, {:error, error}, state}
    end
  end

  def handle_call({:fast_sync_read, servos, param}, _, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)

    resp =
      Comm.fast_sync_read(state.connect, servos, address, length)
      |> Enum.map(fn
        {:ok, id, params} -> {id, ControlTable.decode_param(state.control_table, param, params)}
        {error, id, _} -> {id, {:error, error}}
        e -> e
      end)

    {:reply, resp, state}
  end

  @impl true
  def handle_cast({:write, servo_id, param, value}, state) do
    {:ok, address, bytes} = ControlTable.encode_param(state.control_table, param, value)
    :ok = Comm.write(state.connect, servo_id, address, bytes)
    {:noreply, state}
  end

  def handle_cast({:write_raw, servo_id, param, value}, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)
    bytes = Robotis.Utils.encode_int(value, length)
    :ok = Comm.write(state.connect, servo_id, address, bytes)
    {:noreply, state}
  end

  def handle_cast({:factory_reset, servo_id}, state) do
    :ok = Comm.factory_reset(state.connect, servo_id)
    {:noreply, state}
  end

  def handle_cast({:reboot, servo_id}, state) do
    :ok = Comm.reboot(state.connect, servo_id)
    {:noreply, state}
  end

  def handle_cast({:clear, servo_id}, state) do
    :ok = Comm.clear(state.connect, servo_id)
    {:noreply, state}
  end

  def handle_cast({:sync_write, param, values}, state) do
    {address, length} = ControlTable.address_and_length_for_param(state.control_table, param)

    params =
      values
      |> Enum.map(fn {servo_id, value} ->
        {:ok, _, bytes} = ControlTable.encode_param(state.control_table, param, value)
        {servo_id, bytes}
      end)

    :ok = Comm.sync_write(state.connect, address, length, params)
    {:noreply, state}
  end

  # Circuits.UART doesn't trap exits, so a `:normal` stop wouldn't reach it
  # through the link and it would keep the serial port open.
  @impl true
  def terminate(_reason, state), do: Comm.close(state.connect)
end
