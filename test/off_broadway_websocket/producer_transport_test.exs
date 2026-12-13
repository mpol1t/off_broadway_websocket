defmodule OffBroadwayWebSocket.ProducerTransportTest do
  use ExUnit.Case, async: false

  alias OffBroadwayWebSocket.{Client, Producer}

  @timeout 3_000

  defmodule Pipeline do
    use Broadway

    @impl true
    def handle_message(_processor, message, _context), do: message
  end

  defmodule Consumer do
    use GenStage

    def start_link({producer, test_pid}) do
      GenStage.start_link(__MODULE__, {producer, test_pid})
    end

    @impl true
    def init({producer, test_pid}), do: {:consumer, test_pid, subscribe_to: [producer]}

    @impl true
    def handle_subscribe(:producer, _opts, subscription, test_pid) do
      GenStage.ask(subscription, 2)
      {:manual, test_pid}
    end

    @impl true
    def handle_events(events, _from, test_pid) do
      send(test_pid, {:events, events})
      {:noreply, [], test_pid}
    end
  end

  setup do
    previous_client = Application.fetch_env(:off_broadway_websocket, :client)
    Application.delete_env(:off_broadway_websocket, :client)

    on_exit(fn ->
      case previous_client do
        {:ok, client} -> Application.put_env(:off_broadway_websocket, :client, client)
        :error -> Application.delete_env(:off_broadway_websocket, :client)
      end
    end)
  end

  test "Broadway startup rejects finite flow before calling Gun" do
    # Broadway links the topology to the caller, including when initialization fails.
    Process.flag(:trap_exit, true)

    :meck.new(:gun, [:non_strict, :no_link])
    on_exit(fn -> :meck.unload(:gun) end)
    :meck.expect(:gun, :open, fn _, _, _ -> {:error, :unexpected_connection_attempt} end)

    for flow <- [1, 2] do
      opts = [
        url: "ws://127.0.0.1",
        path: "/socket",
        gun_opts: %{ws_opts: %{flow: flow}}
      ]

      assert {:error, reason} =
               Broadway.start_link(Pipeline,
                 name: Pipeline,
                 producer: [module: {Producer, opts}, concurrency: 1],
                 processors: [default: [concurrency: 1]]
               )

      assert inspect(reason) =~ "gun_opts[:ws_opts][:flow]"
      assert inspect(reason) =~ "omit"
      assert :meck.num_calls(:gun, :open, 3) == 0

      Application.put_env(:off_broadway_websocket, :client, Client)
    end
  end

  test "the default Gun window delivers separate frames on outstanding demand" do
    assert_separate_frames([], false)
  end

  test "explicit WebSocket options reach Gun and preserve frame delivery" do
    assert_separate_frames([gun_opts: %{ws_opts: %{compress: true}}], true)
  end

  defp assert_separate_frames(opts, compression_requested?) do
    assert {:ok, listener} =
             :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])

    assert {:ok, port} = :inet.port(listener)
    producer_opts = [url: "ws://127.0.0.1:#{port}", path: "/socket"] ++ opts
    producer = start_supervised!({Producer, producer_opts})
    assert {:ok, socket} = :gen_tcp.accept(listener, @timeout)
    :ok = :gen_tcp.close(listener)

    assert {:ok, "GET /socket HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, @timeout)
    headers = read_headers(socket, %{})
    extensions = Map.get(headers, "sec-websocket-extensions", "")
    assert String.contains?(extensions, "permessage-deflate") == compression_requested?

    key = Map.fetch!(headers, "sec-websocket-key")
    accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

    assert :ok =
             :gen_tcp.send(socket, [
               "HTTP/1.1 101 Switching Protocols\r\n",
               "connection: upgrade\r\n",
               "upgrade: websocket\r\n",
               "sec-websocket-accept: ",
               accept,
               "\r\n\r\n"
             ])

    start_supervised!({Consumer, {producer, self()}})

    assert :ok = :gen_tcp.send(socket, <<0x81, 5, "first">>)
    assert_receive {:events, ["first"]}, @timeout
    assert :ok = :gen_tcp.send(socket, <<0x81, 6, "second">>)
    assert_receive {:events, ["second"]}, @timeout
  end

  defp read_headers(socket, headers) do
    assert {:ok, line} = :gen_tcp.recv(socket, 0, @timeout)

    case line do
      "\r\n" ->
        headers

      _ ->
        [name, value] = String.split(line, ":", parts: 2)
        read_headers(socket, Map.put(headers, String.downcase(name), String.trim(value)))
    end
  end
end
