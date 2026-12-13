defmodule OffBroadwayWebSocket.ClientTest do
  use ExUnit.Case, async: true

  alias OffBroadwayWebSocket.Client
  alias OffBroadwayWebSocket.State

  defmodule ConnectOnceClient do
    @behaviour OffBroadwayWebSocket.ClientBehaviour

    @impl true
    def connect(_url, _path, _gun_opts, _await_timeout, headers) do
      send(Process.get(:test_pid), {:connect_headers, headers})
      {:ok, %{conn_pid: :pid, stream_ref: :ref}}
    end
  end

  describe "connect/5" do
    test "successful connection" do
      url = "wss://example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{
        tls_opts: [verify: :verify_peer, cacertfile: ~c"dummy-ca.pem"],
        retry: 2,
        retry_fun: fn _, _ -> %{retries: 0, timeout: 1} end
      }
      await_timeout = 50
      headers = [{"authorization", "token"}]
      expected_port = 443

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn host_charlist, port, opts ->
        assert host_charlist == ~c"example.com"
        assert port == expected_port
        assert opts == Map.put(gun_opts, :transport, :tls)
        {:ok, :dummy_conn_pid}
      end)

      :meck.expect(:gun, :await_up, fn conn_pid, timeout ->
        assert conn_pid == :dummy_conn_pid
        assert timeout == await_timeout
        {:ok, :dummy_protocol}
      end)

      :meck.expect(:gun, :ws_upgrade, fn conn_pid, upgrade_path, upgrade_headers, upgrade_ws_opts ->
        assert conn_pid == :dummy_conn_pid
        assert upgrade_path == path
        assert upgrade_headers == headers
        assert upgrade_ws_opts == %{}
        :dummy_stream_ref
      end)

      assert {:ok, %{conn_pid: :dummy_conn_pid, stream_ref: :dummy_stream_ref}} =
               Client.connect(url, path, gun_opts, await_timeout, headers)

      assert :meck.num_calls(:gun, :open, 1)
      assert :meck.num_calls(:gun, :await_up, 1)
      assert :meck.num_calls(:gun, :ws_upgrade, 1)

      :meck.unload(:gun)
    end

    test "fails when :gun.open returns an error" do
      url = "wss://example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{}
      await_timeout = 50
      headers = []

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn _host, _port, _opts ->
        {:error, :dummy_reason}
      end)

      assert {:error, :dummy_reason} =
               Client.connect(url, path, gun_opts, await_timeout, headers)

      assert :meck.num_calls(:gun, :open, 1)
      :meck.unload(:gun)
    end

    test "uses default port 443 for https" do
      url = "https://example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{}
      await_timeout = 50

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn host_charlist, port, opts ->
        assert host_charlist == ~c"example.com"
        assert port == 443
        assert opts == %{transport: :tls}
        {:error, :fail}
      end)

      assert {:error, :fail} = Client.connect(url, path, gun_opts, await_timeout, [])

      assert :meck.num_calls(:gun, :open, 1)
      :meck.unload(:gun)
    end

    test "uses TCP for http on port 443" do
      :meck.new(:gun, [:non_strict, :no_link])
      on_exit(fn -> :meck.unload(:gun) end)

      :meck.expect(:gun, :open, fn host, port, opts ->
        assert host == ~c"example.com"
        assert port == 443
        assert opts == %{transport: :tcp}
        {:error, :stop_after_open}
      end)

      assert {:error, :stop_after_open} =
               Client.connect("http://example.com:443", "/socket", %{}, 50, [])
    end

    test "falls back to url as host when host is missing" do
      url = "example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{}
      await_timeout = 50

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn host_charlist, port, opts ->
        assert host_charlist == ~c"example.com"
        assert port == 80
        assert opts == gun_opts
        {:error, :fail}
      end)

      assert {:error, :fail} = Client.connect(url, path, gun_opts, await_timeout, [])

      assert :meck.num_calls(:gun, :open, 1)
      :meck.unload(:gun)
    end

    test "fails when :gun.await_up returns an error" do
      url = "wss://example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{}
      await_timeout = 50
      headers = []
      conn_pid = spawn(fn -> Process.sleep(:infinity) end)
      monitor = Process.monitor(conn_pid)

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn _host, _port, _opts ->
        {:ok, conn_pid}
      end)

      :meck.expect(:gun, :await_up, fn _conn_pid, _timeout ->
        {:error, :dummy_reason}
      end)

      assert {:error, :dummy_reason} =
               Client.connect(url, path, gun_opts, await_timeout, headers)

      assert_receive {:DOWN, ^monitor, :process, ^conn_pid, :killed}, 500
      assert :meck.num_calls(:gun, :open, 1)
      assert :meck.num_calls(:gun, :await_up, 1)

      :meck.unload(:gun)
    end

    test "passes ws_opts including finite flow to gun.ws_upgrade" do
      url = "wss://example.com"
      path = "/v1/test-endpoint"
      ws_opts = %{keepalive: 10_000, silence_pings: false, flow: 1}
      gun_opts = %{ws_opts: ws_opts, transport: :tls}
      await_timeout = 50
      headers = []

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn _host, _port, _opts ->
        {:ok, :dummy_conn_pid}
      end)

      :meck.expect(:gun, :await_up, fn _conn_pid, _timeout ->
        {:ok, :dummy_protocol}
      end)

      :meck.expect(:gun, :ws_upgrade, fn conn_pid, upgrade_path, upgrade_headers, upgrade_ws_opts ->
        assert conn_pid == :dummy_conn_pid
        assert upgrade_path == path
        assert upgrade_headers == headers
        assert upgrade_ws_opts == ws_opts
        :dummy_stream_ref
      end)

      assert {:ok, %{conn_pid: :dummy_conn_pid, stream_ref: :dummy_stream_ref}} =
               Client.connect(url, path, gun_opts, await_timeout, headers)

      :meck.unload(:gun)
    end

    test "uses default port when none provided" do
      url = "ws://example.com"
      path = "/v1/test-endpoint"
      gun_opts = %{}
      await_timeout = 50

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :open, fn host_charlist, port, opts ->
        assert host_charlist == ~c"example.com"
        assert port == 80
        assert opts == %{transport: :tcp}
        {:error, :fail}
      end)

      assert {:error, :fail} = Client.connect(url, path, gun_opts, await_timeout, [])

      assert :meck.num_calls(:gun, :open, 1)
      :meck.unload(:gun)
    end
  end

  describe "connect_once/1" do
    setup do
      original_client = Application.get_env(:off_broadway_websocket, :client)
      on_exit(fn -> Application.put_env(:off_broadway_websocket, :client, original_client) end)
      :ok
    end

    test "uses headers_fn result when provided" do
      test_pid = self()

      Process.put(:test_pid, test_pid)
      on_exit(fn -> Process.delete(:test_pid) end)
      Application.put_env(:off_broadway_websocket, :client, ConnectOnceClient)

      state =
        State.new(
          url: "wss://example.com",
          path: "/socket",
          headers: [{"authorization", "stale"}],
          headers_fn: fn -> [{"authorization", "fresh"}] end
        )

      assert {:ok, %{conn_pid: :pid, stream_ref: :ref}} = Client.connect_once(state)
      assert_receive {:connect_headers, [{"authorization", "fresh"}]}
    end

    test "returns typed error when headers_fn raises" do
      state =
        State.new(
          url: "wss://example.com",
          path: "/socket",
          headers_fn: fn -> raise "boom" end
        )

      assert {:error, {:headers_fn_exception, %RuntimeError{message: "boom"}}} =
               Client.connect_once(state)
    end
  end
end
