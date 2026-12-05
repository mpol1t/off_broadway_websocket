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
    - **await_timeout**: How long to wait for the connection to become ready.
    - **headers**: Optional headers for the WebSocket upgrade.

  ## Returns
    - **{:ok, %{conn_pid: pid(), stream_ref: reference()}}** on a successful connection and upgrade.
    - **{:error, reason}** if the connection or upgrade fails.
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
    uri = URI.parse(url)
    transport = default_transport(uri.scheme)
    host = uri.host || url
    port = uri.port || default_port(transport)
    gun_opts = if transport, do: Map.put_new(gun_opts, :transport, transport), else: gun_opts

    with {:ok, conn_pid} <- :gun.open(to_charlist(host), port, gun_opts),
         {:ok, _protocol} <- :gun.await_up(conn_pid, await_timeout) do
      {ws_opts, _} = Map.pop(gun_opts, :ws_opts, %{})
      stream_ref = :gun.ws_upgrade(conn_pid, path, headers, ws_opts)
      {:ok, %{conn_pid: conn_pid, stream_ref: stream_ref}}
    end
  end

  defp default_transport(scheme) when scheme in ["wss", "https"], do: :tls
  defp default_transport(scheme) when scheme in ["ws", "http"], do: :tcp
  defp default_transport(_), do: nil

  defp default_port(:tls), do: 443
  defp default_port(_), do: 80

  @spec connect_once(State.t()) :: {:ok, map()} | {:error, term()}
  def connect_once(state) do
    client =
      Application.get_env(
        :off_broadway_websocket,
        :client,
        OffBroadwayWebSocket.Client
      )

    with {:ok, headers} <- resolve_headers(state) do
      client.connect(state.url, state.path, state.gun_opts, state.await_timeout, headers)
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
