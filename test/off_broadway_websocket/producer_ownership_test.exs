defmodule OffBroadwayWebSocket.ProducerOwnershipTest do
  use ExUnit.Case, async: true

  alias OffBroadwayWebSocket.Producer
  alias OffBroadwayWebSocket.State

  @moduletag capture_log: true

  def reject_frame(_payload, state), do: {:error, :bad_frame, state}

  setup do
    state =
      State.new(
        url: "ws://127.0.0.1",
        path: "/socket",
        ws_timeout: 1_000,
        ws_retry_opts: %{delay: 0, retries_left: 1, max_retries: 1}
      )

    %{disconnected: state, connected: %{state | conn_pid: self(), stream_ref: make_ref()}}
  end

  test "a duplicate connect leaves the current attempt in place", %{connected: state} do
    assert {:noreply, [], ^state} = Producer.handle_info(:connect, state)
  end

  test "a rejection for a retired stream cannot stop the current attempt", %{connected: state} do
    rejection = {:gun_response, state.conn_pid, make_ref(), :fin, 401, []}
    assert {:noreply, [], ^state} = Producer.handle_info(rejection, state)
  end

  test "a normal exit from a linked callback leaves the current attempt in place", %{
    connected: state
  } do
    callback = spawn(fn -> :ok end)
    assert {:noreply, [], ^state} = Producer.handle_info({:EXIT, callback, :normal}, state)
  end

  test "an idle check while disconnected cannot schedule another attempt", %{disconnected: state} do
    assert {:noreply, [], ^state} = Producer.handle_info(:check_timeout, state)
    refute_receive :connect, 30
  end

  test "a queued frame from a retired connection cannot schedule another attempt", %{
    disconnected: state
  } do
    state = %{state | frame_handler: {__MODULE__, :reject_frame, []}}
    frame = {:gun_ws, self(), make_ref(), {:text, "retired"}}

    assert {:noreply, [], %State{conn_pid: nil, stream_ref: nil, queue_size: 0}} =
             Producer.handle_info(frame, state)

    refute_receive :connect, 30
  end
end
