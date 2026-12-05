defmodule OffBroadwayWebSocket.ClientTransportTest do
  use ExUnit.Case, async: false

  alias OffBroadwayWebSocket.Client

  @timeout 3_000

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

  defp first_bytes(scheme, gun_opts) do
    assert {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    assert {:ok, port} = :inet.port(listener)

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
end
