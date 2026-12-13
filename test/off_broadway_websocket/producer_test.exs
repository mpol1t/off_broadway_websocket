defmodule OffBroadwayWebSocket.ProducerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mox

  alias OffBroadwayWebSocket.Producer
  alias OffBroadwayWebSocket.State

  defmodule UpgradeHook do
    @moduledoc false

    def frames(test_pid, frames) do
      send(test_pid, {:on_upgrade_called, frames})
      {:ok, frames}
    end

    def fail(test_pid, reason) do
      send(test_pid, {:on_upgrade_called, {:error, reason}})
      {:error, reason}
    end

    def invalid(test_pid) do
      send(test_pid, {:on_upgrade_called, :invalid})
      :invalid
    end

    def boom(test_pid) do
      send(test_pid, {:on_upgrade_called, :boom})
      raise "boom"
    end
  end

  defmodule FrameHandler do
    @moduledoc false

    def emit(payload, state, test_pid) do
      send(test_pid, {:frame_handler_called, :emit, payload, state})
      {:emit, [payload, payload <> "-extra"], %{state | seen: [payload | state.seen]}}
    end

    def skip(payload, state, test_pid) do
      send(test_pid, {:frame_handler_called, :skip, payload, state})
      {:skip, Map.put(state, :skipped, payload)}
    end

    def fail(payload, state, test_pid) do
      send(test_pid, {:frame_handler_called, :error, payload, state})
      {:error, :bad_frame, Map.put(state, :failed, payload)}
    end
  end

  @test_opts [
    broadway: [processors: [default: [min_demand: 0, max_demand: 100]]],
    url: "wss://api.test.com",
    path: "/v1/test-endpoint",
    ws_timeout: 30_000,
    gun_opts: %{keepalive: 15_000},
    telemetry_id: :dummy_telemetry
  ]

  setup :set_mox_from_context
  setup :verify_on_exit!

  describe "init/1" do
    test "passes Gun options through to a custom client" do
      test_pid = self()
      gun_opts = %{ws_opts: %{flow: 1}, retry: 1, retry_fun: fn _, _ -> %{} end}

      expect(OffBroadwayWebSocket.MockClient, :connect, fn _url, _path, opts, _await, _headers ->
        send(test_pid, {:custom_client_options, opts})
        {:ok, %{conn_pid: nil, stream_ref: make_ref()}}
      end)

      assert {:ok, producer} = Producer.start_link(Keyword.put(@test_opts, :gun_opts, gun_opts))
      assert_receive {:custom_client_options, ^gun_opts}, 500
      GenStage.stop(producer)
    end

    test "successful connection" do
      expect(OffBroadwayWebSocket.MockClient, :connect, fn _url, _path, _opts, _await, _headers ->
        {:ok, %{conn_pid: :fake, stream_ref: :ref}}
      end)

      capture =
        capture_log(fn ->
          {:ok, pid} = Producer.start_link(@test_opts)
          send(self(), {:started, pid})
          Process.sleep(10)
        end)

      assert capture =~ "connected to wss://api.test.com/v1/test-endpoint"
      assert_receive {:started, pid}, 500

      %GenStage{state: state} = :sys.get_state(pid)
      assert state.conn_pid == :fake
      assert state.stream_ref == :ref
    end

    test "failed connection emits telemetry and schedules retry" do
      test_pid = self()
      retry_opts = %{delay: 5_000, retries_left: 2, max_retries: 2}

      opts =
        Keyword.merge(@test_opts,
          ws_retry_opts: retry_opts,
          ws_retry_fun: fn opts ->
            send(test_pid, {:retry_fun_called, opts})
            %{opts | retries_left: 1, delay: 10_000}
          end
        )

      :telemetry.attach(
        :fail,
        [:dummy_telemetry, :connection, :failure],
        fn _event, measurements, metadata, _ ->
          send(test_pid, {:failed, measurements, metadata})
        end,
        nil
      )

      expect(OffBroadwayWebSocket.MockClient, :connect, fn _url, _path, _opts, _await, _headers ->
        {:error, :fail}
      end)

      capture =
        capture_log(fn ->
          {:ok, pid} = Producer.start_link(opts)
          assert_receive {:retry_fun_called, ^retry_opts}, 500
          assert %GenStage{state: %{ws_retry_opts: %{retries_left: 1, delay: 10_000}}} =
                   :sys.get_state(pid)

          GenStage.stop(pid)
        end)

      assert capture =~ "connect failed: :fail"
      assert capture =~ "reconnecting in"
      assert_receive {:failed, %{count: 1}, %{reason: :fail}}, 500
      refute_receive {:retry_fun_called, _}, 0

      :telemetry.detach(:fail)
    end
  end

  describe "handle_info(:gun_upgrade)" do
    setup do
      pid = self()

      :telemetry.attach(
        :success,
        [:dummy_telemetry, :connection, :success],
        fn _e, ms, md, _ -> send(pid, {:success, ms, md}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(:success) end)
      :ok
    end

    test "schedules timeout when ws_timeout set" do
      conn = self()
      state = %{pending_state() | ws_timeout: 100}
      started_at = System.monotonic_time(:millisecond)

      capture =
        capture_log(fn ->
          assert {:noreply, [], new_state} =
                   Producer.handle_info({:gun_upgrade, conn, :ref, ["websocket"], []}, state)

          assert new_state.conn_pid == conn
          assert new_state.stream_ref == :ref
          assert_activity_recorded(new_state, started_at)
          idle_timer = new_state.idle_timer
          assert is_reference(idle_timer)
          assert_receive {:timeout, ^idle_timer, :check_timeout}, 200
        end)

      assert capture =~ "scheduled timeout"
      assert_receive {:success, %{count: 1}, %{url: "wss://api.test.com/v1/test-endpoint"}}, 500
    end

    test "does not schedule timeout when ws_timeout nil" do
      conn = self()
      state = %{pending_state() | ws_timeout: nil}

      capture =
        capture_log(fn ->
          assert {:noreply, [], new_state} =
                   Producer.handle_info({:gun_upgrade, conn, :ref, ["websocket"], []}, state)

          assert new_state.conn_pid == conn
          assert new_state.stream_ref == :ref
          assert new_state.idle_timer == nil
        end)

      assert capture =~ "WebSocket upgraded"
      assert_receive {:success, %{count: 1}, %{url: "wss://api.test.com/v1/test-endpoint"}}, 500
      refute_receive {:timeout, _, :check_timeout}
      refute_received :check_timeout
    end

    test "runs optional on_upgrade callback and sends outbound frames in order before readiness" do
      conn = self()
      frames = [
        {:text, "subscribe-1"},
        {:binary, "subscribe-2"},
        {:text, ["subscribe-", [?3]]},
        {:binary, [0 | <<1, 2>>]}
      ]

      state = %{
        State.new(
          Keyword.merge(@test_opts, on_upgrade: {UpgradeHook, :frames, [self(), frames]})
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self()
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :ws_send, fn ^conn, :ref, frame ->
        send(self(), {:ws_send, frame})
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == conn
          assert new_state.stream_ref == :ref
          assert new_state.last_msg_dt != nil
        end)

      assert capture =~ "WebSocket upgraded"

      events =
        for _ <- 1..(length(frames) + 2) do
          assert_receive event when elem(event, 0) in [:on_upgrade_called, :ws_send, :success], 0
          event
        end

      assert events ==
               [{:on_upgrade_called, frames}] ++
                 Enum.map(frames, &{:ws_send, &1}) ++
                 [{:success, %{count: 1}, %{url: "wss://api.test.com/v1/test-endpoint"}}]

      refute_received {:on_upgrade_called, _}
      refute_received {:ws_send, _}
      refute_received {:success, _, _}
      :meck.unload(:gun)
    end

    test "on_upgrade can return empty frames without calling ws_send" do
      conn = self()

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :frames, [self(), []]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self()
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :ws_send, fn ^conn, :ref, frame ->
        send(self(), {:ws_send, frame})
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == conn
          assert new_state.stream_ref == :ref
          assert new_state.last_msg_dt != nil
        end)

      assert capture =~ "WebSocket upgraded"
      assert_receive {:on_upgrade_called, []}, 200
      assert_receive {:success, %{count: 1}, %{url: "wss://api.test.com/v1/test-endpoint"}}, 200
      refute_receive {:ws_send, _}, 0
      refute_receive {:success, _, _}, 0

      :meck.unload(:gun)
    end

    test "on_upgrade callback failure triggers reconnect/backoff without readiness" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :bootstrap_fail_cb,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:bootstrap_failure, ms, md}) end,
        nil
      )

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :fail, [self(), :subscribe_failed]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.last_msg_dt == nil
        end)

      assert capture =~ "websocket bootstrap failed"
      assert_receive {:on_upgrade_called, {:error, :subscribe_failed}}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200
      assert_receive {:bootstrap_failure, %{count: 1}, %{reason: {:bootstrap_failure, :subscribe_failed}}}, 200
      refute_receive {:success, _, _}, 100

      :meck.unload(:gun)
      :telemetry.detach(:bootstrap_fail_cb)
    end

    test "invalid on_upgrade return triggers reconnect/backoff without readiness" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :bootstrap_fail_invalid,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:bootstrap_failure, ms, md}) end,
        nil
      )

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :invalid, [self()]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.last_msg_dt == nil
        end)

      assert capture =~ "websocket bootstrap failed"
      assert_receive {:on_upgrade_called, :invalid}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200

      assert_receive {:bootstrap_failure, %{count: 1},
                      %{reason: {:bootstrap_failure, {:invalid_on_upgrade_result, :invalid}}}}, 200

      refute_receive {:success, _, _}, 100

      :meck.unload(:gun)
      :telemetry.detach(:bootstrap_fail_invalid)
    end

    for {shape, frames} <- [
          {"an empty map", %{}},
          {"a map of valid frames", %{text: "subscribe"}},
          {"an improper frame list", [{:text, "subscribe"} | :invalid_tail]},
          {"a valid prefix before a control frame", [{:text, "subscribe"}, {:ping, "ping"}]},
          {"a valid prefix before invalid text iodata", [{:text, "subscribe"}, {:text, [256]}]},
          {"a valid prefix before invalid binary iodata", [{:text, "subscribe"}, {:binary, <<1::1>>}]}
        ] do
      test "rejects #{shape} before submitting any bootstrap frames" do
        test_pid = self()
        frames = unquote(Macro.escape(frames))
        invalid_result = {:ok, frames}
        handler = make_ref()

        :ok =
          :telemetry.attach(
            handler,
            [:dummy_telemetry, :connection, :failure],
            fn _event, measurements, metadata, _config ->
              send(test_pid, {:bootstrap_failure, measurements, metadata})
            end,
            nil
          )

        on_exit(fn -> :telemetry.detach(handler) end)

        :meck.new(:gun, [:non_strict])
        :meck.expect(:gun, :shutdown, fn ^test_pid -> :ok end)
        :meck.expect(:gun, :ws_send, fn ^test_pid, :ref, _frame -> :ok end)

        state = %{pending_state() | on_upgrade: {UpgradeHook, :frames, [test_pid, frames]}}

        assert {:noreply, [], %{conn_pid: nil, upgrade_timer: nil, last_msg_dt: nil}} =
                 Producer.handle_info({:gun_upgrade, test_pid, :ref, ["websocket"], []}, state)

        assert :meck.num_calls(:gun, :ws_send, 3) == 0

        assert_receive {:bootstrap_failure, %{count: 1},
                        %{reason: {:bootstrap_failure, {:invalid_on_upgrade_result, ^invalid_result}}}},
                       0

        refute_receive {:success, _, _}, 0
        :meck.unload(:gun)
      end
    end

    test "on_upgrade exception triggers reconnect/backoff without readiness" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :bootstrap_fail_exception,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:bootstrap_failure, ms, md}) end,
        nil
      )

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :boom, [self()]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.last_msg_dt == nil
        end)

      assert capture =~ "websocket bootstrap failed"
      assert_receive {:on_upgrade_called, :boom}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200

      assert_receive {:bootstrap_failure, %{count: 1},
                      %{reason: {:bootstrap_failure, {:on_upgrade_exception, %RuntimeError{message: "boom"}}}}}, 200

      refute_receive {:success, _, _}, 100

      :meck.unload(:gun)
      :telemetry.detach(:bootstrap_fail_exception)
    end

    test "immediate ws_send failure triggers reconnect/backoff without readiness" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :bootstrap_fail_send,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:bootstrap_failure, ms, md}) end,
        nil
      )

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :frames, [self(), [{:text, "subscribe-1"}]]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :ws_send, fn ^conn, :ref, {:text, "subscribe-1"} ->
        exit(:closed)
      end)

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.last_msg_dt == nil
        end)

      assert capture =~ "websocket bootstrap failed"
      assert_receive {:on_upgrade_called, [{:text, "subscribe-1"}]}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200

      assert_receive {:bootstrap_failure, %{count: 1},
                      %{reason: {:bootstrap_failure, {:ws_send_failed, {:text, "subscribe-1"}, :closed}}}}, 200

      refute_receive {:success, _, _}, 100

      :meck.unload(:gun)
      :telemetry.detach(:bootstrap_fail_send)
    end

    test "non-exit ws_send failure triggers reconnect/backoff without readiness" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :bootstrap_fail_send_throw,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:bootstrap_failure, ms, md}) end,
        nil
      )

      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :frames, [self(), [{:text, "subscribe-1"}]]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :ws_send, fn ^conn, :ref, {:text, "subscribe-1"} ->
        throw(:closed)
      end)

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info(
              {:gun_upgrade, conn, :ref, ["websocket"], []},
              state
            )

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.last_msg_dt == nil
        end)

      assert capture =~ "websocket bootstrap failed"
      assert_receive {:on_upgrade_called, [{:text, "subscribe-1"}]}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200

      assert_receive {:bootstrap_failure, %{count: 1},
                      %{reason: {:bootstrap_failure, {:ws_send_throw, {:text, "subscribe-1"}, {:throw, :closed}}}}}, 200

      refute_receive {:success, _, _}, 100

      :meck.unload(:gun)
      :telemetry.detach(:bootstrap_fail_send_throw)
    end

    test "reconnect reruns on_upgrade" do
      conn = self()
      replacement = make_ref()
      state = %{
        State.new(
          Keyword.merge(@test_opts,
            on_upgrade: {UpgradeHook, :frames, [self(), [{:text, "subscribe-1"}]]}
          )
        )
        | ws_timeout: nil,
          conn_pid: conn,
          stream_ref: :ref,
          upgrade_timer: make_ref(),
          pid: self(),
          ws_init_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1},
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn -> :ok end)

      :meck.expect(:gun, :ws_send, fn ^conn, _, {:text, "subscribe-1"} ->
        send(self(), {:ws_send, {:text, "subscribe-1"}})
        :ok
      end)

      {:noreply, [], ready_state} =
        Producer.handle_info(
          {:gun_upgrade, conn, :ref, ["websocket"], []},
          state
        )

      assert_receive {:on_upgrade_called, [{:text, "subscribe-1"}]}, 200
      assert_receive {:ws_send, {:text, "subscribe-1"}}, 200

      {:noreply, [], disconnected_state} =
        Producer.handle_info({:gun_down, conn, :ws, :normal, []}, ready_state)

      assert disconnected_state.conn_pid == nil

      next_attempt = %{
        disconnected_state
        | conn_pid: conn, stream_ref: replacement, upgrade_timer: make_ref()
      }

      assert {:noreply, [], ^next_attempt} =
               Producer.handle_info({:gun_upgrade, conn, :ref, ["websocket"], []}, next_attempt)

      refute_receive {:on_upgrade_called, _}, 0

      {:noreply, [], reconnected_state} =
        Producer.handle_info(
          {:gun_upgrade, conn, replacement, ["websocket"], []},
          next_attempt
        )

      assert reconnected_state.stream_ref == replacement
      assert_receive {:on_upgrade_called, [{:text, "subscribe-1"}]}, 200
      assert_receive {:ws_send, {:text, "subscribe-1"}}, 200

      :meck.unload(:gun)
    end
  end

  describe "handle_info(:gun_response)" do
    test "logs and returns correct values" do
      state = pending_state()

      capture = capture_log(
        fn ->
           {:stop, {:handshake_failure, {400, ["returned_headers"]}}, _state} =
             Producer.handle_info(
               {:gun_response, self(), :ref, :nofin, 400, ["returned_headers"]}, state
             ) 
        end
      )

      assert capture =~ "WebSocket handshake failed with status 400, headers: [\"returned_headers\"]"
    end

    test "handles :fin handshake failures deterministically" do
      state = pending_state()

      capture =
        capture_log(fn ->
          assert {:stop, {:handshake_failure, {401, ["returned_headers"]}}, _state} =
                   Producer.handle_info(
                     {:gun_response, self(), :ref, :fin, 401, ["returned_headers"]},
                     state
                   )
        end)

      assert capture =~ "WebSocket handshake failed with status 401, headers: [\"returned_headers\"]"
    end
  end
  

  describe "handle_info for ws frames" do
    test ":pong refreshes liveness" do
      state = ready_state()
      started_at = System.monotonic_time(:millisecond)

      assert {:noreply, [], new_state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, :pong}, state)

      assert new_state.last_msg_dt != nil
      assert_activity_recorded(new_state, started_at)
    end

    test ":ping no change" do
      state = ready_state()

      assert {:noreply, [], ^state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, :ping}, state)
    end

    test "requires both frame identifiers to match a ready session" do
      state = %{
        ready_state()
        | total_demand: 1,
          idle_timer: make_ref(),
          last_activity_ms: System.monotonic_time(:millisecond) - 1_000
      }
      pid = state.conn_pid
      ref = state.stream_ref

      for {other_pid, other_ref} <- [{pid, make_ref()}, {spawn(fn -> :ok end), ref}],
          frame <- [{:text, "late"}, :pong, :close] do
        assert {:noreply, [], ^state} =
                 Producer.handle_info({:gun_ws, other_pid, other_ref, frame}, state)
      end

      pending = %{state | upgrade_timer: make_ref()}
      disconnected = %{state | conn_pid: nil, stream_ref: nil}
      frame = {:gun_ws, pid, ref, {:text, "late"}}

      assert {:noreply, [], ^pending} = Producer.handle_info(frame, pending)
      assert {:noreply, [], ^disconnected} = Producer.handle_info(frame, disconnected)

      assert {:noreply, [], ^disconnected} =
               Producer.handle_info({:gun_ws, nil, nil, {:text, "late"}}, disconnected)
    end

    test "text enqueues when no demand" do
      msg = "hi"
      state = ready_state()

      assert {:noreply, [], new_state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, {:text, msg}}, state)

      assert new_state.queue_size == 1
    end

    test "text dispatches when demand" do
      msg = "hi"
      state = %{ready_state() | total_demand: 1}
      started_at = System.monotonic_time(:millisecond)

      {:noreply, [^msg], new_state} =
        Producer.handle_info({:gun_ws, self(), state.stream_ref, {:text, msg}}, state)

      assert new_state.queue_size == 0
      assert_activity_recorded(new_state, started_at)
    end

    test "frame_handler emit path can emit many payloads and update handler state" do
      state = %{
        ready_state(
          Keyword.merge(@test_opts,
            frame_handler: {FrameHandler, :emit, [self()]},
            frame_handler_state: %{seen: []}
          )
        )
        | total_demand: 2
      }
      started_at = System.monotonic_time(:millisecond)

      {:noreply, ["hi", "hi-extra"], new_state} =
        Producer.handle_info({:gun_ws, self(), state.stream_ref, {:text, "hi"}}, state)

      assert_receive {:frame_handler_called, :emit, "hi", %{seen: []}}, 200
      assert new_state.queue_size == 0
      assert new_state.frame_handler_state == %{seen: ["hi"]}
      assert new_state.last_msg_dt != nil
      assert_activity_recorded(new_state, started_at)
    end

    test "frame_handler skip path emits nothing and still refreshes liveness" do
      state = %{
        ready_state(
          Keyword.merge(@test_opts,
            frame_handler: {FrameHandler, :skip, [self()]},
            frame_handler_state: %{seen: []}
          )
        )
        | total_demand: 1
      }
      started_at = System.monotonic_time(:millisecond)

      assert {:noreply, [], new_state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, {:text, "hb"}}, state)

      assert_receive {:frame_handler_called, :skip, "hb", %{seen: []}}, 200
      assert new_state.queue_size == 0
      assert new_state.last_msg_dt != nil
      assert_activity_recorded(new_state, started_at)
      assert new_state.frame_handler_state == %{seen: [], skipped: "hb"}
    end

    test "frame_handler fatal error triggers reconnect/backoff and clears connection-local state" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :frame_handler_fail,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:frame_handler_failure, ms, md}) end,
        nil
      )

      state = %{
        ready_state(
          Keyword.merge(@test_opts,
            frame_handler: {FrameHandler, :fail, [self()]},
            frame_handler_state: %{seen: [], baseline: true}
          )
        )
        | total_demand: 2,
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :shutdown_called)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_ws, conn, state.stream_ref, {:text, "bad"}}, state)

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
          assert new_state.total_demand == 2
          assert new_state.frame_handler_state == %{seen: [], baseline: true}
        end)

      assert capture =~ "inbound frame handler failed"
      assert_receive {:frame_handler_called, :error, "bad", %{seen: [], baseline: true}}, 200
      assert_receive :shutdown_called, 200
      assert_receive :connect, 200

      assert_receive {:frame_handler_failure, %{count: 1},
                      %{reason: {:frame_handler_failure, :bad_frame}}}, 200

      :meck.unload(:gun)
      :telemetry.detach(:frame_handler_fail)
    end

    test "frame_handler_state resets to the initial baseline on reconnect" do
      expect(OffBroadwayWebSocket.MockClient, :connect, fn _url, _path, _opts, _await, _headers ->
        {:ok, %{conn_pid: :reconnected, stream_ref: :new_ref}}
      end)

      state = %{
        ready_state(
          Keyword.merge(@test_opts,
            frame_handler: {FrameHandler, :emit, [self()]},
            frame_handler_state: %{seen: [], baseline: true}
          )
        )
        | total_demand: 2,
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      {:noreply, ["hi", "hi-extra"], after_emit_state} =
        Producer.handle_info({:gun_ws, self(), state.stream_ref, {:text, "hi"}}, state)

      assert after_emit_state.frame_handler_state == %{seen: ["hi"], baseline: true}

      retired_state = %{after_emit_state | conn_pid: nil, stream_ref: nil}
      assert {:noreply, [], reconnected_state} = Producer.handle_info(:connect, retired_state)
      assert reconnected_state.conn_pid == :reconnected
      assert reconnected_state.stream_ref == :new_ref
      assert reconnected_state.frame_handler_state == %{seen: [], baseline: true}
    end
  end

  describe "handle_info(:gun_down)" do
    for first <- [:transport, :process] do
      test "schedules one replacement when #{first} loss arrives first" do
        pid = self()
        monitor = make_ref()
        state = %{
          State.new(@test_opts)
          | conn_pid: pid,
            conn_monitor: monitor,
            stream_ref: make_ref(),
            ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
        }

        transport_down = {:gun_down, pid, :ws, :closed, []}
        process_down = {:DOWN, monitor, :process, pid, :closed}

        {first, second} =
          if unquote(first) == :transport,
            do: {transport_down, process_down},
            else: {process_down, transport_down}

        assert {:noreply, [], retired} = Producer.handle_info(first, state)
        assert %{conn_pid: nil, conn_monitor: nil, stream_ref: nil} = retired
        assert {:noreply, [], ^retired} = Producer.handle_info(second, retired)
        assert_receive :connect, 200
        refute_receive :connect, 30
      end
    end

    test "logs and emits telemetry and schedules reconnect" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :disc,
        [:dummy_telemetry, :connection, :disconnected],
        fn _e, ms, md, _ -> send(pid, {:disc, ms, md}) end,
        nil
      )

      state = %{State.new(@test_opts) | conn_pid: conn, ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}}

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_down, conn, :proto, :reason, []}, state)

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
        end)

      assert capture =~ "connection lost: :reason"
      assert_receive {:disc, %{count: 1}, %{reason: :reason}}, 200
      assert_receive :connect, 200

      :telemetry.detach(:disc)
    end
  end

  describe "handle_info for idle timers" do
    test "timeout triggers reconnect" do
      conn = self()
      timer = :erlang.start_timer(0, self(), :check_timeout)
      expiry = {:timeout, timer, :check_timeout}

      state = %{
        ready_state()
        | idle_timer: timer,
          last_msg_dt: DateTime.add(DateTime.utc_now(), 10, :second),
          last_activity_ms: System.monotonic_time(:millisecond) - 100,
          pid: conn,
          ws_timeout: 100,
          ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}
      }

      assert_receive ^expiry, 200

      pid = self()

      :telemetry.attach(
        :to,
        [:dummy_telemetry, :connection, :timeout],
        fn _e, ms, md, _ -> send(pid, {:to, ms, md}) end,
        nil
      )

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :down)
        :ok
      end)

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} = Producer.handle_info(expiry, state)
          assert new_state.conn_pid == nil
          assert new_state.idle_timer == nil
          assert new_state.last_activity_ms == nil
          assert {:noreply, [], ^new_state} = Producer.handle_info(expiry, new_state)
        end)

      assert capture =~ "timeout"
      assert_receive :down, 500
      assert_receive {:to, %{count: 1}, %{}}, 500
      assert_receive :connect, 200
      refute_receive :connect, 20
      refute_received :down
      refute_received {:to, _, _}

      :meck.unload(:gun)
      :telemetry.detach(:to)
    end

    test "an early check reschedules only the remaining idle time" do
      timer = make_ref()
      expiry = {:timeout, timer, :check_timeout}
      activity_at = System.monotonic_time(:millisecond) - 20_000
      ws_timeout = 30_000
      deadline = activity_at + ws_timeout

      state = %{
        ready_state()
        | last_msg_dt: DateTime.add(DateTime.utc_now(), -60, :second),
          last_activity_ms: activity_at,
          idle_timer: timer,
          ws_timeout: ws_timeout,
          pid: self()
      }

      checked_at = System.monotonic_time(:millisecond)
      assert {:noreply, [], rescheduled} = Producer.handle_info(expiry, state)
      next_timer = rescheduled.idle_timer
      assert is_reference(next_timer)
      assert next_timer != timer
      assert rescheduled == %{state | idle_timer: next_timer}
      assert {:noreply, [], ^rescheduled} = Producer.handle_info(expiry, rescheduled)
      remaining = Process.cancel_timer(next_timer)
      read_at = System.monotonic_time(:millisecond)
      assert is_integer(remaining)
      assert remaining in (deadline - read_at - 1)..(deadline - checked_at + 1)
    end

    test "obsolete callbacks leave disconnected, pending and ready state unchanged" do
      idle_timer = make_ref()
      ready = %{ready_state() | idle_timer: idle_timer}
      pending = %{ready | idle_timer: nil, upgrade_timer: make_ref()}
      disconnected = State.new(@test_opts)

      for state <- [disconnected, pending, ready],
          expiry <- [:check_timeout, {:timeout, make_ref(), :check_timeout}] do
        assert {:noreply, [], ^state} = Producer.handle_info(expiry, state)
      end
    end
  end

  describe "handle_demand/2" do
    test "dispatches available events" do
      state = %{
        State.new(@test_opts)
        | message_queue: :queue.from_list([1, 2]),
          queue_size: 2
      }

      assert {:noreply, [1], new_state} = Producer.handle_demand(1, state)
      assert new_state.queue_size == 1
    end

    test "queues demand when insufficient" do
      state = %{
        State.new(@test_opts)
        | message_queue: :queue.new(),
          queue_size: 0,
          total_demand: 0,
          min_demand: 5
      }

      assert {:noreply, [], new_state} = Producer.handle_demand(3, state)
      assert new_state.total_demand == 3
    end
  end

  describe "terminate/2" do
    test "shutdowns when conn_pid" do
      conn = self()
      pid = self()

      :telemetry.attach(
        :stat,
        [:dummy_telemetry, :connection, :status],
        fn _e, ms, md, _ -> send(pid, {:stat, ms, md}) end,
        nil
      )

      :meck.new(:gun, [:non_strict])

      :meck.expect(:gun, :shutdown, fn ^conn ->
        send(pid, :down)
        :ok
      end)

      capture =
        capture_log(fn ->
          assert :ok = Producer.terminate(:reason, %{State.new(@test_opts) | conn_pid: conn})
        end)

      assert capture =~ "shutting down"
      assert_receive :down, 500
      assert_receive {:stat, %{value: 0}, %{}}, 500

      :meck.unload(:gun)
      :telemetry.detach(:stat)
    end

    test "no shutdown when nil conn_pid" do
      pid = self()

      :telemetry.attach(
        :stat2,
        [:dummy_telemetry, :connection, :status],
        fn _e, ms, md, _ -> send(pid, {:stat2, ms, md}) end,
        nil
      )

      :meck.new(:gun, [:non_strict])
      :meck.expect(:gun, :shutdown, fn _ -> flunk("called") end)

      capture =
        capture_log(fn ->
          assert :ok = Producer.terminate(:reason, State.new(@test_opts))
        end)

      assert capture =~ "shutting down"
      assert_receive {:stat2, %{value: 0}, %{}}, 500

      :meck.unload(:gun)
      :telemetry.detach(:stat2)
    end
  end

  describe "handle_info for ws frames (new clauses)" do
    test ":pong with payload updates last_msg_dt" do
      state = ready_state()

      assert {:noreply, [], new_state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, {:pong, "x"}}, state)

      assert new_state.last_msg_dt != nil
    end

    test ":ping with payload leaves state unchanged" do
      state = ready_state()

      assert {:noreply, [], ^state} =
               Producer.handle_info({:gun_ws, self(), state.stream_ref, {:ping, "x"}}, state)
    end

    test "binary enqueues/dispatches explicitly" do
      bin = <<0, 1, 2>>

      state = ready_state()

      # no demand → buffers
      {:noreply, [], st1} =
        Producer.handle_info({:gun_ws, self(), state.stream_ref, {:binary, bin}}, state)

      assert st1.queue_size == 1

      # demand → dispatch
      st2 = %{ready_state() | total_demand: 1}
      {:noreply, [^bin], st3} =
        Producer.handle_info({:gun_ws, self(), st2.stream_ref, {:binary, bin}}, st2)

      assert st3.queue_size == 0
    end
  end

  describe "handle_info(:gun_ws ... close*)" do
    setup do
      pid = self()

      :telemetry.attach(
        :disc_close,
        [:dummy_telemetry, :connection, :disconnected],
        fn _e, ms, md, _ -> send(pid, {:disc, ms, md}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(:disc_close) end)
      :ok
    end

    test ":close without payload clears conn and reconnects" do
      conn = self()
      state = %{ready_state() | ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}}

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_ws, conn, state.stream_ref, :close}, state)

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
        end)

      assert capture =~ "websocket closed"
      assert_receive {:disc, %{count: 1}, %{reason: {:ws_close, nil}}}, 200
      assert_receive :connect, 200
    end

    test "{:close, payload} clears conn and reconnects" do
      conn = self()
      state = %{ready_state() | ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}}

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_ws, conn, state.stream_ref, {:close, "bye"}}, state)

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
        end)

      assert capture =~ ~s|websocket closed: "bye"|
      assert_receive {:disc, %{count: 1}, %{reason: {:ws_close, "bye"}}}, 200
      assert_receive :connect, 200
    end

    test "{:close, code, reason} clears conn and reconnects" do
      conn = self()
      state = %{ready_state() | ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}}

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_ws, conn, state.stream_ref, {:close, 4003, "connection unused"}}, state)

          assert new_state.conn_pid == nil
          assert new_state.stream_ref == nil
        end)

      assert capture =~ ~s|websocket closed: code=4003 reason="connection unused"|
      assert_receive {:disc, %{count: 1}, %{reason: {:ws_close, {4003, "connection unused"}}}}, 200
      assert_receive :connect, 200
    end
  end

  describe "handle_info(:gun_error ...)" do
    setup do
      pid = self()

      :telemetry.attach(
        :fail_ws,
        [:dummy_telemetry, :connection, :failure],
        fn _e, ms, md, _ -> send(pid, {:failure, ms, md}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(:fail_ws) end)
      :ok
    end

    test "stream-level gun_error emits telemetry" do
      state = ready_state()

      capture =
        capture_log(fn ->
          {:noreply, [], ^state} =
            Producer.handle_info({:gun_error, self(), state.stream_ref, :econnreset}, state)
        end)

      assert capture =~ "gun connection error: :econnreset"
      assert_receive {:failure, %{count: 1}, %{reason: :econnreset}}, 200
    end

    test "connection-level gun_error emits telemetry" do
      state = ready_state()

      capture =
        capture_log(fn ->
          {:noreply, [], ^state} =
            Producer.handle_info({:gun_error, self(), :etimedout}, state)
        end)

      assert capture =~ "gun connection error: :etimedout"
      assert_receive {:failure, %{count: 1}, %{reason: :etimedout}}, 200
    end
  end

  describe "handle_info(:gun_down) (new variants)" do
    test "6-tuple gun_down handled like 5-tuple" do
      conn = self()
      state = %{State.new(@test_opts) | conn_pid: conn, ws_retry_opts: %{delay: 5, retries_left: 1, max_retries: 1}}

      capture =
        capture_log(fn ->
          {:noreply, [], new_state} =
            Producer.handle_info({:gun_down, conn, :ws, :normal, [], []}, state)

          assert new_state.conn_pid == nil
        end)

      assert capture =~ "connection lost: :normal"
      assert_receive :connect, 200
    end

    test "late gun_down for stale conn is ignored" do
      # state.conn_pid ≠ incoming conn; ensure we don't shutdown or schedule
      stale_conn = make_ref()
      state = %{State.new(@test_opts) | conn_pid: self()}

      :meck.new(:gun, [:non_strict])
      :meck.expect(:gun, :shutdown, fn _ -> flunk("shutdown should not be called for stale gun_down") end)

      capture =
        capture_log(fn ->
          {:noreply, [], ^state} =
            Producer.handle_info({:gun_down, stale_conn, :ws, :normal, []}, state)
        end)

      assert capture =~ "ignoring late gun_down for stale conn"
      refute_receive :connect, 100

      :meck.unload(:gun)
    end
  end

  defp pending_state do
    %{State.new(@test_opts) | conn_pid: self(), stream_ref: :ref, pid: self(), upgrade_timer: make_ref()}
  end

  defp assert_activity_recorded(state, started_at) do
    assert is_integer(state.last_activity_ms)
    assert state.last_activity_ms in started_at..System.monotonic_time(:millisecond)
  end

  defp ready_state(opts \\ @test_opts) do
    %{State.new(opts) | conn_pid: self(), stream_ref: make_ref()}
  end
end
