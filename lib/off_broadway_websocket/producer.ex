defmodule OffBroadwayWebSocket.Producer do
  @moduledoc """
  A `GenStage` producer that streams data from a WebSocket connection.

  Under the hood it relies on the **gun** library to establish and manage the
  connection. Incoming frames are buffered and dispatched based on the demand
  from Broadway consumers. Idle connections are supervised with ping/pong logic
  and automatic reconnection using a user supplied backoff strategy.
  """

  use GenStage
  require Logger

  alias OffBroadwayWebSocket.{Client, State, Utils, Handlers, Telemetry}

  @me __MODULE__

  @type outbound_frame :: {:text | :binary, iodata()}
  @type on_upgrade_result :: {:ok, [outbound_frame()]} | {:error, term()}
  @type frame_handler_result ::
          {:emit, [term()], term()}
          | {:skip, term()}
          | {:error, term(), term()}

  @doc "Starts the WebSocket producer under a GenStage supervisor."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenStage.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = State.new(opts)
    init_producer(Client.adapter(), state)
  end

  defp init_producer(_adapter, %State{upgrade_timeout: timeout})
       when not is_integer(timeout) or timeout <= 0 do
    {:stop, {:invalid_upgrade_timeout, timeout}}
  end

  defp init_producer(Client, %State{gun_opts: %{ws_opts: %{flow: flow}}})
       when is_integer(flow) and flow > 0 do
    {:stop,
     {:invalid_gun_options,
      "Please omit gun_opts[:ws_opts][:flow] for normal producer operation. " <>
        "A positive integer sets a finite WebSocket receive window."}}
  end

  defp init_producer(Client, %State{gun_opts: %{retry: retry}}) when retry !== 0 do
    {:stop, {:invalid_gun_options, "Set gun_opts[:retry] to 0 or omit it. The producer manages retries."}}
  end

  defp init_producer(Client, %State{gun_opts: %{retry_fun: _retry_fun}}) do
    {:stop, {:invalid_gun_options, "Omit gun_opts[:retry_fun]. Configure ws_retry_fun on the producer."}}
  end

  defp init_producer(_adapter, state) do
    send(self(), :connect)
    {:producer, %{state | pid: self()}}
  end

  @impl true
  def handle_info(:connect, %State{conn_pid: pid} = state) when not is_nil(pid),
    do: {:noreply, [], state}

  def handle_info(:connect, state) do
    case do_connect(state) do
      {:ok, new_state} ->
        {:noreply, [], new_state}

      {:retry, delay, new_state} ->
        Logger.debug(fn -> "[#{@me}] reconnecting in #{delay / 1_000}s" end)
        Process.send_after(self(), :connect, delay)
        {:noreply, [], new_state}

      {:error, reason} ->
        Logger.error("[#{@me}] giving up: #{inspect(reason)}")
        {:stop, {:connection_failure, reason}, state}
    end
  end

  @impl true
  def handle_info({:gun_up, _pid, _protocol}, state), do: {:noreply, [], state}

  @impl true
  def handle_info(
        {:gun_upgrade, conn_pid, stream_ref, ["websocket"], _headers},
        %State{conn_pid: conn_pid, stream_ref: stream_ref, upgrade_timer: timer} = state
      )
      when is_pid(conn_pid) and is_reference(timer) do
    Logger.debug(fn -> "[#{@me}] WebSocket upgraded" end)

    case run_on_upgrade(state) do
      {:ok, ready_state} ->
        ready_state
        |> mark_connection_ready()
        |> then(&{:noreply, [], &1})

      {:error, reason, failed_state} ->
        bootstrap_failed(reason, failed_state)
    end
  end

  def handle_info({:gun_upgrade, _pid, _ref, _protocols, _headers}, state),
    do: {:noreply, [], state}

  @impl true
  def handle_info(
        {:gun_response, conn_pid, stream_ref, fin, status, headers},
        %State{conn_pid: conn_pid, stream_ref: stream_ref, upgrade_timer: timer} = state
      )
      when is_pid(conn_pid) and is_reference(timer) and fin in [:fin, :nofin] and
             is_integer(status) and status >= 200 do
    Logger.error(
      "[#{@me}] WebSocket handshake failed with status #{status}, headers: #{inspect(headers)}"
    )

    {:stop, {:handshake_failure, {status, headers}}, state}
  end

  def handle_info({:gun_response, _pid, _ref, _fin, _status, _headers}, state),
    do: {:noreply, [], state}

  def handle_info({:gun_inform, _pid, _ref, _status, _headers}, state),
    do: {:noreply, [], state}

  # A retired HTTP attempt can still send body messages during graceful shutdown.
  def handle_info({:gun_data, _pid, _ref, _fin, _data}, state), do: {:noreply, [], state}
  def handle_info({:gun_trailers, _pid, _ref, _trailers}, state), do: {:noreply, [], state}

  @impl true
  def handle_info(
        {:gun_ws, pid, ref, msg},
        %State{conn_pid: pid, stream_ref: ref, upgrade_timer: nil} = state
      )
      when is_pid(pid) and is_reference(ref) do
    case Handlers.normalize(msg) do
      {:data, payload}  -> handle_data_frame(payload, state)
      :pong             -> State.update_last_msg_dt(state) |> cont(:pong)
      :ping             -> cont(state, :ping)
      {:close, payload} -> handle_close_frame(state, payload)
    end
  end

  def handle_info({:gun_ws, _pid, _ref, _msg}, state), do: {:noreply, [], state}

  @impl true
  def handle_info(
        {:gun_error, pid, ref, reason},
        %State{conn_pid: pid, stream_ref: ref} = state
      )
      when is_pid(pid),
      do: handle_gun_error(reason, state)

  def handle_info({:gun_error, pid, reason}, %State{conn_pid: pid} = state) when is_pid(pid),
    do: handle_gun_error(reason, state)

  def handle_info({:gun_error, _pid, _ref, _reason}, state), do: {:noreply, [], state}
  def handle_info({:gun_error, _pid, _reason}, state), do: {:noreply, [], state}

  @impl true
  def handle_info({:gun_down,  pid, _, reason, _},    state), do: handle_gun_down(pid, reason, state)
  @impl true
  def handle_info({:gun_down,  pid, _, reason, _, _}, state), do: handle_gun_down(pid, reason, state)

  @impl true
  def handle_info(
        {:DOWN, monitor, :process, pid, reason},
        %State{conn_monitor: monitor, conn_pid: pid} = state
      )
      when is_reference(monitor) do
    connection_lost(reason, state)
  end

  def handle_info({:DOWN, _monitor, :process, _pid, _reason}, state), do: {:noreply, [], state}

  # A callback's linked child may have exited while Gun was being opened.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, [], state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info({:timeout, timer, :upgrade_timeout}, %State{upgrade_timer: timer} = state)
      when is_reference(timer) do
    Logger.error("[#{@me}] WebSocket upgrade timed out")
    Telemetry.fail(state, :upgrade_timeout)
    retry_failed_attempt(state)
  end

  def handle_info({:timeout, _timer, :upgrade_timeout}, state), do: {:noreply, [], state}

  def handle_info(
        {:timeout, timer, :check_timeout},
        %State{idle_timer: timer, conn_pid: pid, stream_ref: ref, upgrade_timer: nil} = state
      )
      when is_reference(timer) and is_pid(pid) and is_reference(ref) do
    if stale_connection?(state.last_msg_dt, state.ws_timeout) do
      Logger.error("[#{@me}] timeout, closing")

      Telemetry.timeout(state)
      retire_and_reconnect(state)
    else
      {:noreply, [], schedule_idle_check(state)}
    end
  end

  def handle_info({:timeout, _timer, :check_timeout}, state), do: {:noreply, [], state}
  def handle_info(:check_timeout, state), do: {:noreply, [], state}

  defp stale_connection?(nil, _),       do: true
  defp stale_connection?(dt,  timeout), do: DateTime.diff(DateTime.utc_now(), dt, :second) > div(timeout, 1000)

  @impl true
  def handle_demand(incoming, state), do: dispatch_events(%State{state | total_demand: state.total_demand + incoming})

  @spec do_connect(State.t()) ::
          {:ok, State.t()}
          | {:retry, non_neg_integer(), State.t()}
          | {:error, :max_retries_exhausted | term()}
  defp do_connect(%State{ws_retry_opts: %{retries_left: 0}}) do
    Logger.warning("[#{@me}] retries exhausted")
    {:error, :max_retries_exhausted}
  end

  defp do_connect(state) do
    case Client.connect_once(state) do
      {:ok, conn_state} ->
        Logger.debug(fn -> "[#{@me}] connected to #{state.url}#{state.path}" end)
        new_state =
          state
          |> State.reset_frame_handler_state()
          |> Map.merge(conn_state)
          |> start_attempt()
        {:ok, new_state}

      {:error, reason} ->
        Logger.error("[#{@me}] connect failed: #{inspect(reason)}")

        Telemetry.fail(state, reason)

        updated_ws_retry_opts = state.ws_retry_fun.(state.ws_retry_opts)
        {:retry, updated_ws_retry_opts.delay, %{state | ws_retry_opts: updated_ws_retry_opts}}
    end
  end

  defp start_attempt(%State{conn_pid: pid} = state) when is_pid(pid) do
    %{
      state
      | conn_monitor: Process.monitor(pid),
        upgrade_timer: :erlang.start_timer(state.upgrade_timeout, self(), :upgrade_timeout)
    }
  end

  defp start_attempt(state), do: state

  @spec dispatch_events(State.t()) :: {:noreply, list(any()), State.t()}
  defp dispatch_events(%State{total_demand: d, queue_size: q} = state) when d > 0 and q > 0 do
    {count, events, queue} = Utils.pop_items(state.message_queue, q, d)
    new_state = %State{state | message_queue: queue, queue_size: q - count, total_demand: d - count}
    {:noreply, events, new_state}
  end

  defp dispatch_events(state), do: {:noreply, [], state}

  defp handle_data_frame(payload, %State{frame_handler: nil} = state) do
    state
    |> State.update_on_msg(payload)
    |> dispatch_events()
  end

  defp handle_data_frame(payload, %State{frame_handler: {module, function, args}} = state) do
    case apply(module, function, [payload, state.frame_handler_state | args]) do
      {:emit, payloads, new_handler_state} when is_list(payloads) ->
        state
        |> with_frame_handler_state(new_handler_state)
        |> State.update_on_msgs(payloads)
        |> dispatch_events()

      {:skip, new_handler_state} ->
        state
        |> with_frame_handler_state(new_handler_state)
        |> State.update_last_msg_dt()
        |> dispatch_events()

      {:error, reason, new_handler_state} ->
        frame_handler_failed(reason, with_frame_handler_state(state, new_handler_state))

      other ->
        frame_handler_failed({:invalid_frame_handler_result, other}, state)
    end
  rescue
    error ->
      frame_handler_failed({:frame_handler_exception, error}, state)
  end

  defp run_on_upgrade(%State{on_upgrade: nil} = state), do: {:ok, state}

  defp run_on_upgrade(%State{on_upgrade: {module, function, args}} = state) do
    with {:ok, frames} <- validate_on_upgrade_result(apply(module, function, args)),
         {:ok, _sent} <- send_outbound_frames(state.conn_pid, state.stream_ref, frames) do
      {:ok, state}
    else
      {:error, reason} -> {:error, reason, state}
    end
  rescue
    error -> {:error, {:on_upgrade_exception, error}, state}
  end

  defp validate_on_upgrade_result({:ok, frames} = result) do
    if valid_outbound_frames?(frames), do: result, else: {:error, {:invalid_on_upgrade_result, result}}
  end

  defp validate_on_upgrade_result({:error, _reason} = error), do: error
  defp validate_on_upgrade_result(other), do: {:error, {:invalid_on_upgrade_result, other}}

  defp valid_outbound_frames?([]), do: true

  defp valid_outbound_frames?([{kind, payload} | rest]) when kind in [:text, :binary] do
    valid_iodata?(payload) and valid_outbound_frames?(rest)
  end

  defp valid_outbound_frames?(_), do: false

  defp valid_iodata?(payload) do
    _size = :erlang.iolist_size(payload)
    true
  rescue
    ArgumentError -> false
  end

  defp send_outbound_frames(_conn_pid, _stream_ref, []), do: {:ok, :empty}

  defp send_outbound_frames(conn_pid, stream_ref, frames) do
    Enum.reduce_while(frames, {:ok, 0}, fn frame, {:ok, sent_count} ->
      case send_outbound_frame(conn_pid, stream_ref, frame) do
        :ok ->
          {:cont, {:ok, sent_count + 1}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp send_outbound_frame(conn_pid, stream_ref, frame) do
    try do
      :ok = :gun.ws_send(conn_pid, stream_ref, frame)
      :ok
    rescue
      error ->
        {:error, {:ws_send_exception, frame, error}}
    catch
      :exit, reason ->
        {:error, {:ws_send_failed, frame, reason}}

      kind, reason ->
        {:error, {:ws_send_throw, frame, {kind, reason}}}
    end
  end

  defp mark_connection_ready(%State{} = state) do
    Process.cancel_timer(state.upgrade_timer)

    ready_state = %State{
      state
      | upgrade_timer: nil,
        last_msg_dt: DateTime.utc_now(),
        ws_retry_opts: state.ws_init_retry_opts
    }

    Telemetry.success(ready_state)
    schedule_idle_check(ready_state)
  end

  defp schedule_idle_check(%State{ws_timeout: nil} = state), do: state

  defp schedule_idle_check(%State{ws_timeout: ws_timeout} = state) do
    timer = :erlang.start_timer(ws_timeout, self(), :check_timeout)
    Logger.debug(fn -> "[#{@me}] scheduled timeout check in #{ws_timeout / 1_000}s" end)
    %State{state | idle_timer: timer}
  end

  defp bootstrap_failed(reason, %State{} = state) do
    Logger.error("[#{@me}] websocket bootstrap failed: #{inspect(reason)}")
    Telemetry.fail(state, {:bootstrap_failure, reason})

    retry_failed_attempt(state)
  end

  defp frame_handler_failed(reason, %State{} = state) do
    Logger.error("[#{@me}] inbound frame handler failed: #{inspect(reason)}")
    Telemetry.fail(state, {:frame_handler_failure, reason})

    updated_ws_retry_opts = state.ws_retry_fun.(state.ws_retry_opts)

    state
    |> State.reset_frame_handler_state()
    |> Map.put(:ws_retry_opts, updated_ws_retry_opts)
    |> retire_and_reconnect()
  end

  @impl true
  def terminate(_reason, %State{} = state) do
    retire_attempt(state)
    Logger.debug(fn -> "[#{@me}] shutting down" end)

    Telemetry.status(state, 0)
    
    :ok
  end

  defp cont(state, msg) do
    Logger.debug(fn -> "[#{@me}] received #{Atom.to_string(msg)}" end)
    {:noreply, [], state}
  end

  defp handle_close_frame(state, data) do
    suffix =
      case data do
        nil            -> ""
        {code, reason} -> ": code=#{code} reason=#{inspect(reason)}"
        payload        -> ": #{inspect(payload)}"
      end

    Logger.error("[#{@me}] websocket closed" <> suffix)
    Telemetry.disconnected(state, {:ws_close, data})

    retire_and_reconnect(state)
  end

  defp handle_gun_down(pid, reason, %State{conn_pid: pid} = state) when is_pid(pid),
    do: connection_lost(reason, state)

  defp handle_gun_down(pid, reason, state) do
    Logger.debug(fn ->
      "[#{@me}] ignoring late gun_down for stale conn #{inspect(pid)} (reason=#{inspect(reason)})"
    end)

    {:noreply, [], state}
  end

  defp connection_lost(reason, state) do
    Logger.error("[#{@me}] connection lost: #{inspect(reason)}")
    Telemetry.disconnected(state, reason)
    retire_and_reconnect(state)
  end

  defp retire_and_reconnect(%State{conn_pid: nil} = state), do: {:noreply, [], state}

  defp retire_and_reconnect(state) do
    retired_state = retire_attempt(state)
    Process.send_after(self(), :connect, state.ws_retry_opts.delay)
    {:noreply, [], retired_state}
  end

  defp retire_attempt(state) do
    if state.upgrade_timer, do: Process.cancel_timer(state.upgrade_timer)
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)
    if state.conn_monitor, do: Process.demonitor(state.conn_monitor, [:flush])
    close_attempt(state)

    %{
      state
      | conn_pid: nil,
        conn_monitor: nil,
        stream_ref: nil,
        upgrade_timer: nil,
        idle_timer: nil
    }
  end

  defp close_attempt(%State{conn_pid: pid, upgrade_timer: timer}) when is_pid(pid) do
    if is_reference(timer) and Client.adapter() == Client do
      Client.abort_attempt(pid)
    else
      :gun.shutdown(pid)
    end
  end

  defp close_attempt(%State{}), do: :ok

  defp handle_gun_error(reason, state) do
    Logger.error("[#{@me}] gun connection error: #{inspect(reason)}")
    Telemetry.fail(state, reason)

    if state.upgrade_timer, do: retry_failed_attempt(state), else: {:noreply, [], state}
  end

  defp retry_failed_attempt(state) do
    updated_ws_retry_opts = state.ws_retry_fun.(state.ws_retry_opts)
    retire_and_reconnect(%{state | ws_retry_opts: updated_ws_retry_opts})
  end

  defp with_frame_handler_state(state, new_handler_state) do
    %State{state | frame_handler_state: new_handler_state}
  end
end
