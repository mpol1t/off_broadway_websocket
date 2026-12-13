defmodule OffBroadwayWebSocket.State do
  @moduledoc """
  Holds the connection and retry state for a WebSocket producer in an Off-Broadway pipeline.

  ## Fields
  - **url**, **path** – Target WebSocket endpoint.
  - **gun_opts** – Options passed directly to Gun for HTTP/WebSocket setup.
  - **ws_timeout** – Idle timeout for WebSocket frames.
  - **await_timeout** – Timeout for synchronous Gun calls.
  - **upgrade_timeout** – Deadline for a pending WebSocket upgrade.
  - **headers** – HTTP headers for the upgrade.
  - **headers_fn** – Optional callback to refresh upgrade headers before each connect.
  - **on_upgrade** – Optional MFA invoked after websocket upgrade to produce outbound frames.
  - **frame_handler** – Optional MFA invoked for normalized inbound data frames.
  - **frame_handler_init_state** – Initial connection-local state for the frame handler.
  - **frame_handler_state** – Current connection-local state for the frame handler.
  - **min_demand**, **max_demand** – Broadway demand settings.
  - **telemetry_id** – ID used when firing telemetry events.
  - **message_queue** – Internal buffer for frames before dispatch.
  - **ws_init_retry_opts**, **ws_retry_opts** – Retry parameters for reconnect logic.
  - **ws_retry_fun** – Function computing delays and next-state.
  - **pid**, **conn_pid**, **conn_monitor**, **stream_ref** – Process and stream tracking.
  - **upgrade_timer** – Timer for the pending upgrade.
  - **idle_timer** – Timer for the current ready session's next idle check.
  - **last_activity_ms** – Ready-session activity timestamp in monotonic milliseconds.
  - **last_msg_dt**, **queue_size**, **total_demand** – Monitoring and backpressure.
  """

  @default_min_demand         10
  @default_max_demand         100
  @default_await_timeout      10_000
  @default_upgrade_timeout    10_000
  @default_ws_reconnect_delay 10_000
  @default_ws_max_retries     5
  @default_telemetry_id       :websocket_producer

  @enforce_keys [:url, :path]

  defstruct [
    # user-specified
    :url,
    :path,
    gun_opts:           %{},
    ws_timeout:         nil,
    await_timeout:      @default_await_timeout,
    upgrade_timeout:    @default_upgrade_timeout,
    headers:            [],
    headers_fn:         nil,
    on_upgrade:         nil,
    frame_handler:      nil,
    frame_handler_init_state: nil,
    frame_handler_state: nil,
    min_demand:         @default_min_demand,
    max_demand:         @default_max_demand,
    telemetry_id:       @default_telemetry_id,

    # retry logic
    ws_init_retry_opts: nil,
    ws_retry_opts:      nil,
    ws_retry_fun:       nil,

    # runtime state
    pid:                nil,
    conn_pid:           nil,
    conn_monitor:       nil,
    stream_ref:         nil,
    upgrade_timer:      nil,
    idle_timer:         nil,
    message_queue:      :queue.new(),
    last_msg_dt:        nil,
    last_activity_ms:   nil,
    queue_size:         0,
    total_demand:       0
  ]

  @type retry_opts :: %{
          required(:retries_left) => non_neg_integer(),
          required(:max_retries)  => non_neg_integer(),
          required(:delay)        => non_neg_integer()
        }

  # The function used to calculate the next retry options should accept the
  # current options map and return the updated map. Earlier versions used a
  # wrapped return value, but the implementation expects the options directly,
  # so we model the type accordingly.

  @type t :: %__MODULE__{
          url:                String.t() | nil,
          path:               String.t() | nil,
          gun_opts:           map(),
          ws_timeout:         non_neg_integer() | nil,
          await_timeout:      non_neg_integer(),
          upgrade_timeout:    pos_integer(),
          headers:            [{String.t(), String.t()}],
          headers_fn:         (() -> [{String.t(), String.t()}] | {:ok, [{String.t(), String.t()}]} | {:error, term()}) | nil,
          on_upgrade:         {module(), atom(), [term()]} | nil,
          frame_handler:      {module(), atom(), [term()]} | nil,
          frame_handler_init_state: term(),
          frame_handler_state: term(),
          min_demand:         non_neg_integer(),
          max_demand:         non_neg_integer(),
          telemetry_id:       atom(),
          message_queue:      :queue.queue(any()),
          ws_init_retry_opts: retry_opts() | nil,
          ws_retry_opts:      retry_opts() | nil,
          ws_retry_fun:       (retry_opts() -> retry_opts()),
          pid:                pid() | nil,
          conn_pid:           pid() | nil,
          conn_monitor:       reference() | nil,
          stream_ref:         reference() | nil,
          upgrade_timer:      reference() | nil,
          idle_timer:         reference() | nil,
          last_msg_dt:        DateTime.t() | nil,
          last_activity_ms:   integer() | nil,
          queue_size:         non_neg_integer(),
          total_demand:       non_neg_integer()
        }

  @doc """
  Builds a new state struct from the given options.

  Required options:
  - **:url** – WebSocket endpoint
  - **:path** – WebSocket path

  Optional:
  - **:gun_opts**, defaults to `%{}`
  - **:ws_timeout**, defaults to `nil`
  - **:await_timeout**, defaults to #{@default_await_timeout}
  - **:upgrade_timeout**, defaults to #{@default_upgrade_timeout} milliseconds
  - **:headers**, defaults to `[]`
  - **:headers_fn**, defaults to `nil`
  - **:on_upgrade**, defaults to `nil`
  - **:frame_handler**, defaults to `nil`
  - **:frame_handler_state**, defaults to `nil`
  - **:telemetry_id**, defaults to #{inspect(@default_telemetry_id)}
  - **:broadway**, to customize min_demand/max_demand
  - **:ws_retry_opts**, defaults to default_ws_retry_opts/0
  - **:ws_retry_fun**, callback used to calculate the next retry delay
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    {min_demand, max_demand} = parse_demand_opts(Keyword.get(opts, :broadway, []))
    retry_opts               = Keyword.get(opts, :ws_retry_opts, default_ws_retry_opts())
    frame_handler_init_state = Keyword.get(opts, :frame_handler_state, nil)

    %__MODULE__{
      message_queue:      :queue.new(),
      min_demand:         min_demand,
      max_demand:         max_demand,
      ws_init_retry_opts: retry_opts,
      ws_retry_opts:      retry_opts,
      url:                Keyword.fetch!(opts, :url),
      path:               Keyword.fetch!(opts, :path),
      gun_opts:           Keyword.get(opts,    :gun_opts,      %{}),
      ws_timeout:         Keyword.get(opts,    :ws_timeout,    nil),
      await_timeout:      Keyword.get(opts,    :await_timeout, @default_await_timeout),
      upgrade_timeout:    Keyword.get(opts,    :upgrade_timeout, @default_upgrade_timeout),
      headers:            Keyword.get(opts,    :headers,       []),
      headers_fn:         Keyword.get(opts,    :headers_fn,    nil),
      on_upgrade:         Keyword.get(opts,    :on_upgrade,    nil),
      frame_handler:      Keyword.get(opts,    :frame_handler, nil),
      frame_handler_init_state: frame_handler_init_state,
      frame_handler_state: frame_handler_init_state,
      telemetry_id:       Keyword.get(opts,    :telemetry_id,  @default_telemetry_id),
      ws_retry_fun:       Keyword.get(opts,    :ws_retry_fun,  &default_ws_retry_fun/1)
    }
  end

  @spec parse_demand_opts(keyword()) :: {non_neg_integer(), non_neg_integer()}
  defp parse_demand_opts(broadway_opts) do
    procs = broadway_opts |> Keyword.get(:processors, []) |> Keyword.get(:default, [])
    min   = Keyword.get(procs, :min_demand, @default_min_demand)
    max   = Keyword.get(procs, :max_demand, @default_max_demand)
    {min, max}
  end

  @doc """
  The default retry options map used for WebSocket reconnects.
  """
  @spec default_ws_retry_opts() :: retry_opts()
  def default_ws_retry_opts do
    %{
      max_retries:  @default_ws_max_retries,
      retries_left: @default_ws_max_retries,
      delay:        @default_ws_reconnect_delay
    }
  end

  @doc """
  Default function used for reconnect backoff.

  It simply decrements `retries_left` while keeping the delay constant. When the
  count reaches zero the returned map is unchanged.
  """
  @spec default_ws_retry_fun(retry_opts()) :: retry_opts()
  def default_ws_retry_fun(%{retries_left: 0} = opts), do: opts

  def default_ws_retry_fun(%{retries_left: n} = opts) when n > 0 do
    %{opts | retries_left: n - 1}
  end

  def update_on_msg(state, msg) do
    %__MODULE__{
      update_last_msg_dt(state)
      | message_queue: :queue.in(msg, state.message_queue),
        queue_size:    state.queue_size + 1
    }
  end

  def update_on_msgs(state, msgs) when is_list(msgs) do
    Enum.reduce(msgs, update_last_msg_dt(state), fn msg, acc ->
      %__MODULE__{
        acc
        | message_queue: :queue.in(msg, acc.message_queue),
          queue_size: acc.queue_size + 1
      }
    end)
  end

  def update_last_msg_dt(state) do
    %__MODULE__{
      state
      | last_msg_dt: DateTime.utc_now(),
        last_activity_ms: System.monotonic_time(:millisecond)
    }
  end

  def reset_frame_handler_state(state) do
    %__MODULE__{state | frame_handler_state: state.frame_handler_init_state}
  end
end
