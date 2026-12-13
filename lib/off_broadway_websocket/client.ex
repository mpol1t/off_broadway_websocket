defmodule OffBroadwayWebSocket.Client do
  @moduledoc """
  Provides functions to establish and configure WebSocket connections
  using the **gun** library, with customizable timeouts and connection options.
  """

  @behaviour OffBroadwayWebSocket.ClientBehaviour

  alias OffBroadwayWebSocket.State

  @doc """
  Establishes a WebSocket connection using `:gun`.

  The `gun_opts` map is passed to `:gun.open/3`. When it omits `:transport`,
  `wss` and `https` URLs use TLS and `ws` and `http` URLs use TCP on any port.

  The call waits up to `await_timeout` milliseconds for `:gun.await_up/2` to
  succeed before returning an error. Additional upgrade headers may be supplied
  via `headers`.

  ## Parameters
    - **url**: The base URL for the WebSocket connection (e.g., "wss://example.com").
    - **path**: The WebSocket path to upgrade to (e.g., "/ws").
    - **gun_opts**: Options passed to `:gun.open/3`.
    - **await_timeout**: How long to wait for the transport to come up.
    - **headers**: Optional headers for the WebSocket upgrade.

  ## Returns
    - **{:ok, %{conn_pid: pid(), stream_ref: reference()}}** once the transport is up
      and Gun has accepted the upgrade request. The reference identifies the pending
      upgrade. Listen for a matching `:gun_upgrade` message to confirm success.
    - **{:error, reason}** if transport setup fails. The upgrade outcome arrives
      asynchronously in a Gun message.
  """
  @spec connect(
          url :: String.t(),
          path :: String.t(),
          gun_opts :: map(),
          await_timeout :: non_neg_integer(),
          headers :: [{String.t(), String.t()}]
        ) ::
        {:ok, %{conn_pid: pid(), stream_ref: reference()}} | {:error, term()}
  def connect(url, path, gun_opts, await_timeout, headers \\ []) do
    connect(url, path, gun_opts, await_timeout, headers, :standalone)
  end

  defp connect(url, path, gun_opts, await_timeout, headers, caller) do
    uri = URI.parse(url)
    {transport, default_port} = connection_defaults(uri.scheme)
    host = uri.host || url
    port = uri.port || default_port
    gun_opts = if transport, do: Map.put_new(gun_opts, :transport, transport), else: gun_opts

    with {:ok, conn_pid} <- open(to_charlist(host), port, gun_opts, caller) do
      finish_setup(conn_pid, path, headers, Map.get(gun_opts, :ws_opts, %{}), await_timeout)
    end
  end

  defp open(host, port, %{supervise: false} = opts, :producer) do
    # Gun monitors its owner independently of the link created by start_link.
    # Detach only that link so the producer can monitor Gun like a supervised attempt.
    trap_exit = Process.flag(:trap_exit, true)

    try do
      with {:ok, pid} = opened <- :gun.open(host, port, opts) do
        Process.unlink(pid)

        receive do
          {:EXIT, ^pid, _reason} -> :ok
        after
          0 -> :ok
        end

        opened
      end
    after
      Process.flag(:trap_exit, trap_exit)
    end
  end

  defp open(host, port, opts, _caller), do: :gun.open(host, port, opts)

  defp finish_setup(conn_pid, path, headers, ws_opts, await_timeout) do
    case :gun.await_up(conn_pid, await_timeout) do
      {:ok, _protocol} ->
        stream_ref = :gun.ws_upgrade(conn_pid, path, headers, ws_opts)
        {:ok, %{conn_pid: conn_pid, stream_ref: stream_ref}}

      {:error, _reason} = error ->
        abort_attempt(conn_pid)
        error
    end
  catch
    kind, reason ->
      abort_attempt(conn_pid)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc false
  @spec abort_attempt(pid()) :: :ok
  def abort_attempt(conn_pid) do
    # A shutdown cast can wait for TLS setup or for an unanswered HTTP request.
    # Unlink first because supervise: false starts Gun linked to this caller.
    monitor = Process.monitor(conn_pid)
    Process.unlink(conn_pid)
    Process.exit(conn_pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^conn_pid, _reason} -> :ok
    end
  end

  defp connection_defaults(scheme) when scheme in ["wss", "https"], do: {:tls, 443}
  defp connection_defaults(scheme) when scheme in ["ws", "http"], do: {:tcp, 80}
  defp connection_defaults(_), do: {nil, 80}

  @doc false
  @spec adapter() :: module()
  def adapter do
    Application.get_env(:off_broadway_websocket, :client, __MODULE__)
  end

  @spec connect_once(State.t()) :: {:ok, map()} | {:error, term()}
  def connect_once(state) do
    client = adapter()

    with {:ok, headers} <- resolve_headers(state) do
      if client == __MODULE__ do
        gun_opts = Map.put(state.gun_opts, :retry, 0)
        connect(state.url, state.path, gun_opts, state.await_timeout, headers, :producer)
      else
        client.connect(state.url, state.path, state.gun_opts, state.await_timeout, headers)
      end
    end
  end

  defp resolve_headers(%State{headers_fn: nil, headers: headers}), do: {:ok, headers}

  defp resolve_headers(%State{headers_fn: headers_fn}) when is_function(headers_fn, 0) do
    try do
      case headers_fn.() do
        headers when is_list(headers) ->
          {:ok, headers}

        {:ok, headers} when is_list(headers) ->
          {:ok, headers}

        {:error, reason} ->
          {:error, {:headers_resolution_failed, reason}}

        other ->
          {:error, {:invalid_headers_fn_result, other}}
      end
    rescue
      error ->
        {:error, {:headers_fn_exception, error}}
    end
  end
end
