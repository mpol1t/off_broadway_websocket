defmodule OffBroadwayWebSocket.ClientTransportTest do
  use ExUnit.Case, async: false

  alias OffBroadwayWebSocket.Client

  @timeout 3_000
  @stalled_tls_await_timeout 1_000

  test "wss initiates TLS on a nonstandard port" do
    # The TLS handshake record (22) starts with a ClientHello message (1).
    assert <<22, 3, _minor, _length::16, 1, _rest::binary>> = first_bytes("wss", %{})
  end

  test "ws sends a plaintext upgrade request" do
    assert <<"GET /socket HTTP/1.1\r\n", _rest::binary>> = first_bytes("ws", %{})
  end

  test "https initiates TLS on a nonstandard port" do
    assert <<22, 3, _minor, _length::16, 1, _rest::binary>> = first_bytes("https", %{})
  end

  test "http sends a plaintext upgrade request" do
    assert <<"GET /socket HTTP/1.1\r\n", _rest::binary>> = first_bytes("http", %{})
  end

  test "an explicit TCP transport overrides wss" do
    assert <<"GET /socket HTTP/1.1\r\n", _rest::binary>> =
             first_bytes("wss", %{transport: :tcp})
  end

  test "an explicit TLS transport overrides ws" do
    assert <<22, 3, _minor, _length::16, 1, _rest::binary>> =
             first_bytes("ws", %{transport: :tls})
  end

  for supervise <- [true, false] do
    test "await timeout releases a stalled TLS socket with supervise: #{supervise}" do
      {listener, port} = listen()

      peer =
        Task.async(fn ->
          assert {:ok, socket} = :gen_tcp.accept(listener, @timeout)
          assert {:ok, <<22, 3, _minor, length::16>>} = :gen_tcp.recv(socket, 5, @timeout)
          assert {:ok, <<1, _rest::binary>>} = :gen_tcp.recv(socket, length, @timeout)
          # OTP can send a complete or partial TLS alert before closing the socket.
          deadline = System.monotonic_time(:millisecond) + @timeout
          assert :closed = receive_eof(socket, deadline)
        end)

      # Allow TLS startup under coverage instrumentation. The peer never answers ClientHello.
      assert {:error, :timeout} =
               Client.connect(
                 "wss://127.0.0.1:#{port}",
                 "/socket",
                 %{supervise: unquote(supervise), tls_opts: [verify: :verify_none]},
                 @stalled_tls_await_timeout
               )

      Task.await(peer, @timeout)
    end

    test "synchronous upgrade failure releases the socket with supervise: #{supervise}" do
      {listener, port} = listen()

      assert {:invalid_request_line, :path, _} =
               catch_error(
                 Client.connect(
                   "ws://127.0.0.1:#{port}",
                   "/invalid\r\n",
                   %{supervise: unquote(supervise)},
                   @timeout
                 )
               )

      assert {:ok, socket} = :gen_tcp.accept(listener, @timeout)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)
    end
  end

  defp receive_eof(socket, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    case :gen_tcp.recv(socket, 0, remaining) do
      {:ok, _bytes} when remaining > 0 -> receive_eof(socket, deadline)
      {:ok, _bytes} -> {:error, :timeout}
      {:error, :closed} -> :closed
      {:error, _reason} = error -> error
    end
  end

  defp first_bytes(scheme, gun_opts) do
    {listener, port} = listen()

    peer =
      Task.async(fn ->
        assert {:ok, socket} = :gen_tcp.accept(listener, @timeout)
        # Read a fixed prefix so TCP segmentation cannot affect the assertion.
        assert {:ok, bytes} = :gen_tcp.recv(socket, 24, @timeout)
        bytes
      end)

    Client.connect(
      "#{scheme}://127.0.0.1:#{port}",
      "/socket",
      Map.put(gun_opts, :retry, 0),
      @timeout,
      [{"authorization", "Bearer dummy-token"}]
    )

    Task.await(peer, @timeout)
  end

  defp listen do
    assert {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    assert {:ok, port} = :inet.port(listener)
    {listener, port}
  end
end
