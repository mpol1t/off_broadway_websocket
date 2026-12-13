defmodule OffBroadwayWebSocket.ProducerTransportTest do
  use ExUnit.Case, async: false

  alias OffBroadwayWebSocket.{Client, Producer, State}

  @timeout 3_000

  defmodule Pipeline do
    use Broadway

    @impl true
    def handle_message(_processor, message, _context), do: message
  end

  defmodule Consumer do
    use GenStage

    def start_link({producer, test_pid, demand}) do
      GenStage.start_link(__MODULE__, {producer, test_pid, demand})
    end

    @impl true
    def init({producer, test_pid, demand}),
      do: {:consumer, {test_pid, demand}, subscribe_to: [producer]}

    @impl true
    def handle_subscribe(:producer, _opts, subscription, {test_pid, demand}) do
      GenStage.ask(subscription, demand)
      {:manual, test_pid}
    end

    @impl true
    def handle_events(events, _from, test_pid) do
      send(test_pid, {:events, events})
      {:noreply, [], test_pid}
    end
  end

  defmodule DelayedGunOpen do
    @behaviour :gun_event

    @impl true
    def init(_event, {test_pid, tag} = state) do
      send(test_pid, {:opening_gun, tag, self()})

      receive do
        {:finish_open, ^tag} -> state
      after
        3_000 -> raise "timed out waiting to finish opening Gun"
      end
    end

    for {name, 2} <- :gun_event.behaviour_info(:callbacks), name != :init do
      @impl true
      def unquote(name)(event, state) do
        :gun_default_event_h.unquote(name)(event, state)
      end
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

  test "producer rejects Gun transport retry options before opening a connection" do
    Process.flag(:trap_exit, true)

    :meck.new(:gun, [:non_strict, :no_link])
    on_exit(fn -> :meck.unload(:gun) end)
    :meck.expect(:gun, :open, fn _, _, _ -> {:error, :unexpected_connection_attempt} end)

    for {key, value} <- [retry: 1, retry_fun: fn _, _ -> %{retries: 0, timeout: 1} end] do
      assert {:error, {:invalid_gun_options, message}} =
               Producer.start_link(
                 url: "ws://127.0.0.1",
                 path: "/socket",
                 gun_opts: %{key => value}
               )

      assert message =~ "gun_opts[:#{key}]"
    end

    assert :meck.num_calls(:gun, :open, 3) == 0
  end

  test "producer rejects invalid upgrade deadlines at startup" do
    Process.flag(:trap_exit, true)

    for timeout <- [0, -1, nil, :infinity, 1.5] do
      assert {:error, {:invalid_upgrade_timeout, ^timeout}} =
               Producer.start_link(
                 url: "ws://127.0.0.1",
                 path: "/socket",
                 upgrade_timeout: timeout
               )
    end
  end

  for {status, phrase, body} <- [
        {200, "OK", ""},
        {200, "OK", "body"},
        {302, "Found", ""},
        {302, "Found", "body"},
        {401, "Unauthorized", ""},
        {503, "Service Unavailable", "body"}
      ] do
    test "HTTP #{status} with #{byte_size(body)} body bytes stops with a handshake failure" do
      {listener, url} = listen()

      producer =
        start_supervised!(
          {Producer, [url: url, path: "/socket", on_upgrade: {__MODULE__, :notify_upgrade, [self()]}]},
          restart: :temporary
        )

      {socket, _headers} = accept_upgrade(listener)
      %{conn_pid: gun} = producer_state(producer)
      producer_monitor = Process.monitor(producer)
      gun_monitor = Process.monitor(gun)
      status = unquote(status)
      phrase = unquote(phrase)
      body = unquote(body)
      length = Integer.to_string(byte_size(body))

      assert :ok =
               :gen_tcp.send(socket, [
                 "HTTP/1.1 #{status} #{phrase}\r\n",
                 "content-length: #{length}\r\n",
                 "location: /elsewhere\r\n\r\n",
                 body
               ])

      assert_receive {:DOWN, ^producer_monitor, :process, ^producer,
                      {:handshake_failure, {^status, headers}}}, @timeout
      assert {"content-length", length} in headers
      assert {"location", "/elsewhere"} in headers
      assert_receive {:DOWN, ^gun_monitor, :process, ^gun, _reason}, @timeout
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)
      assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
      refute_receive :upgraded, 0
    end
  end

  test "HTTP 103 leaves the upgrade pending and a valid 101 bootstraps once" do
    {listener, url} = listen()

    producer =
      start_supervised!(
        {Producer, [url: url, path: "/socket", on_upgrade: {__MODULE__, :notify_upgrade, [self()]}]},
        restart: :temporary
      )

    {socket, headers} = accept_upgrade(listener)
    assert %{
             conn_pid: gun,
             stream_ref: stream,
             upgrade_timer: timer,
             last_msg_dt: nil
           } = producer_state(producer)
    assert is_reference(timer)

    assert :ok = :gen_tcp.send(socket, "HTTP/1.1 103 Early Hints\r\nlink: </hint>\r\n\r\n")
    other_stream = make_ref()
    send(producer, {:gun_upgrade, self(), stream, ["websocket"], []})
    send(producer, {:gun_upgrade, gun, other_stream, ["websocket"], []})
    send(producer, {:gun_response, self(), stream, :fin, 302, []})
    send(producer, {:gun_response, gun, other_stream, :fin, 200, []})
    assert %{upgrade_timer: ^timer, last_msg_dt: nil} = producer_state(producer)
    refute_receive :upgraded, 0

    upgrade(socket, headers)
    assert_receive :upgraded, @timeout
    assert %{upgrade_timer: nil, last_msg_dt: %DateTime{} = ready_at} = producer_state(producer)
    assert Process.read_timer(timer) == false

    # Simulate a deadline already delivered when the successful upgrade cancels it.
    send(producer, {:timeout, timer, :upgrade_timeout})
    send(producer, {:gun_upgrade, gun, stream, ["websocket"], []})
    send(producer, {:gun_response, gun, stream, :fin, 401, []})
    assert %{conn_pid: ^gun, stream_ref: ^stream, last_msg_dt: ^ready_at} = producer_state(producer)
    refute_receive :upgraded, 0
  end

  for supervise <- [true, false], failure <- [:upgrade_timeout, :stream_error, :connection_error] do
    test "#{failure} retires a pending upgrade and retries once (supervise: #{supervise})" do
      {listener, url} = listen()
      test_pid = self()
      retry_opts = %{delay: 40, retries_left: 2, max_retries: 2}
      failure = unquote(failure)
      upgrade_timeout = if failure == :upgrade_timeout, do: 750, else: 10_000
      idle_timeout = 250
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:websocket_producer, :connection, :failure],
          fn _event, _measurements, %{reason: reason}, _config ->
            send(test_pid, {:failure, reason})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      producer =
        start_supervised!(
          {Producer,
           [
             url: url,
             path: "/socket",
             upgrade_timeout: upgrade_timeout,
             ws_timeout: idle_timeout,
             gun_opts: %{supervise: unquote(supervise)},
             ws_retry_opts: retry_opts,
             ws_retry_fun: fn opts ->
               send(test_pid, {:retry, opts})
               %{opts | retries_left: opts.retries_left - 1}
             end,
             on_upgrade: {__MODULE__, :notify_upgrade, [test_pid]}
           ]},
          restart: :temporary
        )

      {socket, _headers} = accept_upgrade(listener)
      assert %{
               conn_pid: gun,
               conn_monitor: conn_monitor,
               stream_ref: stream,
               upgrade_timer: timer,
               idle_timer: nil
             } = producer_state(producer)
      monitor = Process.monitor(gun)

      case failure do
        :upgrade_timeout ->
          # The peer stays silent past ws_timeout while the upgrade deadline is armed.
          refute_receive {:retry, _}, idle_timeout + 50
          assert_receive {:failure, :upgrade_timeout}, @timeout

        :stream_error ->
          send(producer, {:gun_error, gun, make_ref(), :wrong_stream})
          send(producer, {:gun_error, self(), stream, :wrong_pid})
          send(producer, {:gun_error, self(), :wrong_pid})
          assert %{conn_pid: ^gun, upgrade_timer: ^timer} = producer_state(producer)
          send(producer, {:gun_error, gun, stream, :aborted})
          assert_receive {:failure, :aborted}, @timeout

        :connection_error ->
          assert :ok = :gen_tcp.send(socket, "invalid status line\r\n\r\n")
          assert_receive {:failure, {:connection_error, :protocol_error, _}}, @timeout
      end

      assert_receive {:retry, ^retry_opts}, @timeout
      {replacement_socket, replacement_headers} = accept_upgrade(listener)
      assert %{conn_pid: replacement, ws_retry_opts: %{retries_left: 1}} =
               producer_state(producer)
      assert replacement != gun
      assert_receive {:DOWN, ^monitor, :process, ^gun, _reason}, @timeout
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)

      send(producer, {:timeout, timer, :upgrade_timeout})
      send(producer, {:gun_error, gun, stream, :late})
      send(producer, {:gun_error, gun, :late})
      send(producer, {:gun_down, gun, :http, :closed, [stream]})
      send(producer, {:DOWN, conn_monitor, :process, gun, :closed})
      send(producer, {:gun_upgrade, gun, stream, ["websocket"], []})
      send(producer, {:gun_ws, gun, stream, :pong})
      send(producer, {:gun_data, gun, stream, :fin, "late body"})
      send(producer, {:timeout, make_ref(), :check_timeout})
      assert %{conn_pid: ^replacement, last_msg_dt: nil, queue_size: 0} = producer_state(producer)
      refute_receive :upgraded, 0

      upgrade(replacement_socket, replacement_headers)
      assert_receive :upgraded, @timeout
      assert %{conn_pid: ^replacement, ws_retry_opts: ^retry_opts, upgrade_timer: nil} =
               producer_state(producer)
      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
      refute_receive {:retry, _}, 0
      refute_receive {:failure, _}, 0
    end
  end

  test "bootstrap failures exhaust the retry budget across real Gun upgrades" do
    {listener, url} = listen()
    initial = %{delay: 10, retries_left: 2, max_retries: 2}
    reduced = %{initial | delay: 20, retries_left: 1}
    producer = start_bootstrap_producer(url, initial)
    monitor = Process.monitor(producer)

    fail_bootstrap(listener, producer, initial)
    fail_bootstrap(listener, producer, reduced)

    assert_receive {:DOWN, ^monitor, :process, ^producer,
                    {:connection_failure, :max_retries_exhausted}}, @timeout

    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    refute_receive {:failure, _, _}, 0
    refute_receive {:retry, _}, 0
    refute_receive {:success, _, _}, 0
  end

  test "a ready session restores the retry budget for later bootstrap failures" do
    {listener, url} = listen()
    initial = %{delay: 10, retries_left: 2, max_retries: 2}
    reduced = %{initial | delay: 20, retries_left: 1}
    producer = start_bootstrap_producer(url, initial)
    monitor = Process.monitor(producer)
    endpoint = url <> "/socket"

    fail_bootstrap(listener, producer, initial)

    {socket, headers} = accept_upgrade(listener)
    assert %{ws_retry_opts: ^reduced} = producer_state(producer)
    upgrade(socket, headers)
    assert_receive {:bootstrap_started, ^producer}, @timeout
    send(producer, {:bootstrap_result, {:ok, []}})
    assert_receive {:success, %{count: 1}, %{url: ^endpoint}}, @timeout
    assert %{upgrade_timer: nil, ws_retry_opts: ^initial} = producer_state(producer)
    assert :ok = :gen_tcp.close(socket)

    fail_bootstrap(listener, producer, initial)
    fail_bootstrap(listener, producer, reduced)

    assert_receive {:DOWN, ^monitor, :process, ^producer,
                    {:connection_failure, :max_retries_exhausted}}, @timeout

    refute_receive {:failure, _, _}, 0
    refute_receive {:retry, _}, 0
    refute_receive {:success, _, _}, 0
  end

  test "a transport drop during upgrade uses the producer delay and refreshes headers once" do
    {listener, url} = listen()
    test_pid = self()
    delay = 250

    producer =
      start_supervised!(
        {Producer,
         [
           url: url,
           path: "/socket",
           ws_retry_opts: %{delay: delay, retries_left: 2, max_retries: 2},
           headers_fn: fn ->
             token = Integer.to_string(System.unique_integer([:positive]))
             send(test_pid, {:headers_resolved, token, System.monotonic_time(:millisecond)})
             [{"authorization", token}]
           end
         ]},
        restart: :temporary
      )

    {socket, headers} = accept_upgrade(listener)
    assert_receive {:headers_resolved, first_token, _}, @timeout
    assert headers["authorization"] == first_token
    %{conn_pid: first_gun} = producer_state(producer)
    monitor = Process.monitor(first_gun)

    dropped_at = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.close(socket)

    {replacement_socket, replacement_headers} = accept_upgrade(listener)
    assert_receive {:headers_resolved, replacement_token, attempted_at}, @timeout
    assert attempted_at - dropped_at >= delay - 10
    assert replacement_token != first_token
    assert replacement_headers["authorization"] == replacement_token
    assert_receive {:DOWN, ^monitor, :process, ^first_gun, _}, @timeout
    assert {:error, :timeout} = :gen_tcp.accept(listener, delay)
    refute_receive {:headers_resolved, _, _}, 0
    GenStage.stop(producer)
    assert {:error, :closed} = :gen_tcp.recv(replacement_socket, 0, @timeout)
  end

  for supervise <- [true, false] do
    test "preserves linked callback child failures (supervise: #{supervise})" do
      {listener, url} = listen()
      tag = make_ref()

      producer =
        start_supervised!(
          {Producer,
           [
             url: url,
             path: "/socket",
             gun_opts: %{supervise: unquote(supervise)},
             headers_fn: linked_headers(self(), tag)
           ]},
          restart: :temporary
        )

      monitor = Process.monitor(producer)
      {_socket, _headers} = accept_upgrade(listener)
      assert_receive {:headers_child, ^tag, child}, @timeout
      send(child, {:fail, tag})
      assert_receive {:DOWN, ^monitor, :process, ^producer, :callback_child_failure}, @timeout
    end

    test "recovers from Gun exit without idle checks and cleans up on stop (supervise: #{supervise})" do
      {listener, url} = listen()
      test_pid = self()

      producer =
        start_supervised!(
          {Producer,
           [
             url: url,
             path: "/socket",
             ws_timeout: nil,
             gun_opts: %{supervise: unquote(supervise), retry: 0},
             ws_retry_opts: %{delay: 40, retries_left: 2, max_retries: 2},
             on_upgrade: {__MODULE__, :notify_upgrade, [test_pid]}
           ]},
          restart: :temporary
        )

      {socket, headers} = accept_upgrade(listener)
      upgrade(socket, headers)
      assert_receive :upgraded, @timeout
      %{conn_pid: active_gun} = producer_state(producer)
      Process.exit(active_gun, :kill)

      {replacement_socket, _headers} = accept_upgrade(listener)
      %{conn_pid: replacement_gun} = producer_state(producer)
      assert replacement_gun != active_gun
      assert Process.alive?(producer)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)
      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)

      monitor = Process.monitor(replacement_gun)
      GenStage.stop(producer)
      assert_receive {:DOWN, ^monitor, :process, ^replacement_gun, _}, @timeout
      assert {:error, :closed} = :gen_tcp.recv(replacement_socket, 0, @timeout)
      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    end
  end

  test "preserves a linked callback child failure during linked Gun startup" do
    {_listener, url} = listen()
    tag = make_ref()

    producer =
      start_supervised!(
        {Producer,
         [
           url: url,
           path: "/socket",
           gun_opts: %{supervise: false, event_handler: {DelayedGunOpen, {self(), tag}}},
           headers_fn: linked_headers(self(), tag)
         ]},
        restart: :temporary
      )

    monitor = Process.monitor(producer)
    assert_receive {:headers_child, ^tag, child}, @timeout
    assert_receive {:opening_gun, ^tag, gun}, @timeout
    send(child, {:fail, tag})
    deadline = System.monotonic_time(:millisecond) + @timeout
    assert queued_message?(producer, {:EXIT, child, :callback_child_failure}, deadline)
    send(gun, {:finish_open, tag})

    assert_receive {:DOWN, ^monitor, :process, ^producer, :callback_child_failure}, @timeout
  end

  test "a closing attempt cannot reclaim ownership while its WebSocket peer delays the reply" do
    {listener, url} = listen()

    producer =
      start_supervised!({Producer,
       [
         url: url,
         path: "/socket",
         gun_opts: %{ws_opts: %{closing_timeout: 5_000}},
         ws_retry_opts: %{delay: 40, retries_left: 2, max_retries: 2},
         on_upgrade: {__MODULE__, :notify_upgrade, [self()]}
       ]})

    {socket, headers} = accept_upgrade(listener)
    upgrade(socket, headers)
    assert_receive :upgraded, @timeout
    %{conn_pid: gun, stream_ref: stream} = producer_state(producer)
    monitor = Process.monitor(gun)

    # Trigger retirement with a real WebSocket that will await the peer's close reply.
    send(producer, {:gun_ws, gun, stream, :close})
    assert {:ok, <<0x88, 0x82, _masked_payload::binary-size(6)>>} =
             :gen_tcp.recv(socket, 8, @timeout)

    {replacement_socket, _headers} = accept_upgrade(listener)
    %{conn_pid: replacement, stream_ref: replacement_stream} = producer_state(producer)
    assert gun != replacement
    assert Process.alive?(gun)

    send(producer, {:gun_upgrade, gun, stream, ["websocket"], []})
    send(producer, {:gun_ws, gun, stream, :close})
    assert %{conn_pid: ^replacement, stream_ref: ^replacement_stream} = producer_state(producer)
    refute_receive :upgraded, 0

    assert :ok = :gen_tcp.send(socket, <<0x88, 0>>)
    assert_receive {:DOWN, ^monitor, :process, ^gun, _}, @timeout
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    assert {:error, :timeout} = :gen_tcp.recv(replacement_socket, 0, 0)
  end

  test "a fatal frame retires its session before Gun's next queued frame is handled" do
    {listener, url} = listen()

    producer =
      start_supervised!({Producer,
       [
         url: url,
         path: "/socket",
         ws_retry_opts: %{delay: 40, retries_left: 2, max_retries: 2},
         on_upgrade: {__MODULE__, :notify_upgrade, [self()]},
         frame_handler: {__MODULE__, :handle_frame, [self()]},
         frame_handler_state: :initial
       ]})

    {socket, headers} = accept_upgrade(listener)
    upgrade(socket, headers)
    assert_receive :upgraded, @timeout
    %{conn_pid: gun, stream_ref: stream, upgrade_timer: nil} = producer_state(producer)

    assert :ok = :gen_tcp.send(socket, <<0x81, 3, "one", 0x81, 3, "two">>)
    assert_receive {:frame_handled, "one", :initial}, @timeout
    assert_receive {:frame_handled, "two", :seen}, @timeout

    assert :ok = :gen_tcp.send(socket, <<0x81, 5, "fatal", 0x81, 4, "late">>)
    assert_receive {:frame_handled, "fatal", :seen}, @timeout
    deadline = System.monotonic_time(:millisecond) + @timeout
    assert queued_message?(producer, {:gun_ws, gun, stream, {:text, "late"}}, deadline)
    send(producer, :fail_frame)

    assert %{queue_size: 2, message_queue: queue} = producer_state(producer)
    assert :queue.to_list(queue) == ["one", "two"]
    refute_receive {:frame_handled, "late", _}, 0

    {replacement_socket, replacement_headers} = accept_upgrade(listener)
    upgrade(replacement_socket, replacement_headers)
    assert_receive :upgraded, @timeout
    assert %{conn_pid: replacement, upgrade_timer: nil} = producer_state(producer)
    assert replacement != gun

    start_supervised!({Consumer, {producer, self(), 3}})
    assert_receive {:events, ["one", "two"]}, @timeout
    assert %{total_demand: 1} = producer_state(producer)

    assert :ok = :gen_tcp.send(replacement_socket, <<0x81, 4, "next">>)
    assert_receive {:frame_handled, "next", :initial}, @timeout
    assert_receive {:events, ["next"]}, @timeout
    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
  end

  test "a quiet ready Gun connection expires at a subsecond idle deadline" do
    {listener, url} = listen()
    test_pid = self()
    telemetry_id = :quiet_ready_peer

    :ok =
      :telemetry.attach_many(
        telemetry_id,
        [[telemetry_id, :connection, :success], [telemetry_id, :connection, :timeout]],
        fn [_, :connection, event], _, _, pid ->
          send(pid, {event, System.monotonic_time(:millisecond)})
        end,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)

    producer =
      start_supervised!(
        {Producer, [url: url, path: "/socket", ws_timeout: 100, telemetry_id: telemetry_id]}
      )

    {socket, headers} = accept_upgrade(listener)
    assert %{idle_timer: nil, last_activity_ms: nil} = producer_state(producer)

    upgrade(socket, headers)
    assert_receive {:success, ready_at}, @timeout
    assert_receive {:timeout, expired_at}, 800
    assert expired_at - ready_at in 90..800
  end

  test "closing a ready retry-zero session invalidates even an already queued idle check" do
    {listener, url} = listen()
    idle_timeout = 1_500
    retry_delay = 40

    producer =
      start_supervised!({Producer,
       [
         url: url,
         path: "/socket",
         gun_opts: %{retry: 0},
         ws_timeout: idle_timeout,
         ws_retry_opts: %{delay: retry_delay, retries_left: 2, max_retries: 2},
         on_upgrade: {__MODULE__, :notify_upgrade, [self()]}
       ]})

    {socket, headers} = accept_upgrade(listener)
    upgrade(socket, headers)
    assert_receive :upgraded, @timeout
    %{conn_pid: gun, stream_ref: stream, idle_timer: timer} = producer_state(producer)
    monitor = Process.monitor(gun)

    :ok = :sys.suspend(producer)
    checked_at = System.monotonic_time(:millisecond)
    remaining = Process.read_timer(timer)
    assert is_integer(remaining) and remaining > 0
    assert :ok = :gen_tcp.send(socket, <<0x88, 2, 1000::16>>)
    deadline = System.monotonic_time(:millisecond) + @timeout
    assert queued_message?(producer, {:gun_ws, gun, stream, {:close, 1000, ""}}, deadline)
    expiry = {:timeout, timer, :check_timeout}
    send(producer, expiry)
    assert queued_message?(producer, expiry, deadline)
    :ok = :sys.resume(producer)

    assert %{conn_pid: current} = producer_state(producer)
    assert current != gun
    assert Process.read_timer(timer) == false
    assert System.monotonic_time(:millisecond) < checked_at + remaining

    {replacement_socket, replacement_headers} = accept_upgrade(listener)
    assert_receive {:DOWN, ^monitor, :process, ^gun, _}, @timeout

    send(producer, expiry)
    assert %{conn_pid: replacement, idle_timer: nil, upgrade_timer: pending} =
             producer_state(producer)

    assert is_reference(pending)
    assert replacement != gun
    upgrade(replacement_socket, replacement_headers)
    assert_receive :upgraded, @timeout
    assert %{conn_pid: ^replacement, idle_timer: replacement_timer, upgrade_timer: nil} =
             producer_state(producer)

    assert is_reference(replacement_timer)
    assert replacement_timer != timer
    send(producer, expiry)
    assert %{conn_pid: ^replacement, idle_timer: ^replacement_timer} = producer_state(producer)

    # Observe the replacement before its own valid idle deadline.
    assert {:error, :timeout} = :gen_tcp.accept(listener, 3 * retry_delay)
    assert %{conn_pid: ^replacement, upgrade_timer: nil} = producer_state(producer)
  end

  test "the default Gun window delivers separate frames on outstanding demand" do
    assert_separate_frames([], false)
  end

  test "explicit WebSocket options reach Gun and preserve frame delivery" do
    assert_separate_frames([gun_opts: %{ws_opts: %{compress: true}}], true)
  end

  defp assert_separate_frames(opts, compression_requested?) do
    {listener, url} = listen()
    producer_opts = [url: url, path: "/socket"] ++ opts
    producer = start_supervised!({Producer, producer_opts})
    {socket, headers} = accept_upgrade(listener)
    :ok = :gen_tcp.close(listener)

    extensions = Map.get(headers, "sec-websocket-extensions", "")
    assert String.contains?(extensions, "permessage-deflate") == compression_requested?
    upgrade(socket, headers)

    start_supervised!({Consumer, {producer, self(), 2}})

    assert :ok = :gen_tcp.send(socket, <<0x81, 5, "first">>)
    assert_receive {:events, ["first"]}, @timeout
    assert :ok = :gen_tcp.send(socket, <<0x81, 6, "second">>)
    assert_receive {:events, ["second"]}, @timeout
  end

  def notify_upgrade(test_pid) do
    send(test_pid, :upgraded)
    {:ok, []}
  end

  def handle_frame(payload, state, test_pid) do
    send(test_pid, {:frame_handled, payload, state})

    if payload == "fatal" do
      receive do
        :fail_frame -> {:error, :bad_frame, :failed}
      after
        @timeout -> raise "timed out waiting to fail the frame"
      end
    else
      {:emit, [payload], :seen}
    end
  end

  def bootstrap_result(test_pid) do
    send(test_pid, {:bootstrap_started, self()})

    receive do
      {:bootstrap_result, result} -> result
    after
      @timeout -> raise "timed out waiting for a bootstrap result"
    end
  end

  defp start_bootstrap_producer(url, retry_opts) do
    test_pid = self()
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        [
          [:websocket_producer, :connection, :failure],
          [:websocket_producer, :connection, :success]
        ],
        fn [:websocket_producer, :connection, event], measurements, metadata, _config ->
          send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    start_supervised!(
      {Producer,
       [
         url: url,
         path: "/socket",
         gun_opts: %{retry: 0},
         ws_retry_opts: retry_opts,
         ws_retry_fun: fn opts ->
           send(test_pid, {:retry, opts})
           %{State.default_ws_retry_fun(opts) | delay: opts.delay + 10}
         end,
         on_upgrade: {__MODULE__, :bootstrap_result, [test_pid]}
       ]},
      restart: :temporary
    )
  end

  defp fail_bootstrap(listener, producer, retry_opts) do
    {socket, headers} = accept_upgrade(listener)
    upgrade(socket, headers)
    assert_receive {:bootstrap_started, ^producer}, @timeout
    send(producer, {:bootstrap_result, {:error, :subscribe_failed}})

    assert_receive {:failure, %{count: 1}, %{reason: {:bootstrap_failure, :subscribe_failed}}}, @timeout
    assert_receive {:retry, ^retry_opts}, @timeout
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, @timeout)
    refute_receive {:success, _, _}, 0
  end

  defp linked_headers(test_pid, tag) do
    fn ->
      child =
        spawn_link(fn ->
          receive do
            {:fail, ^tag} -> exit(:callback_child_failure)
          end
        end)

      send(test_pid, {:headers_child, tag, child})
      []
    end
  end

  defp queued_message?(producer, message, deadline) do
    case Process.info(producer, :messages) do
      {:messages, messages} ->
        cond do
          message in messages ->
            true

          System.monotonic_time(:millisecond) >= deadline ->
            false

          true ->
            Process.sleep(5)
            queued_message?(producer, message, deadline)
        end

      nil ->
        false
    end
  end

  defp producer_state(producer) do
    %GenStage{state: state} = :sys.get_state(producer)
    state
  end

  defp listen do
    assert {:ok, listener} =
             :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])

    assert {:ok, port} = :inet.port(listener)
    {listener, "ws://127.0.0.1:#{port}"}
  end

  defp accept_upgrade(listener) do
    assert {:ok, socket} = :gen_tcp.accept(listener, @timeout)
    assert {:ok, "GET /socket HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, @timeout)
    headers = read_headers(socket, %{})
    :ok = :inet.setopts(socket, packet: :raw)
    {socket, headers}
  end

  defp upgrade(socket, headers) do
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
