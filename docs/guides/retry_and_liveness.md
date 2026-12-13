# Retry and Liveness

The producer manages websocket lifecycle in two dimensions:

- retry and reconnect
- liveness tracking

## Reconnect and retry

Connection attempts are controlled by:

- `:ws_retry_opts`
- `:ws_retry_fun`

After a failed connect, pending upgrade timeout, aborting Gun upgrade error,
or bootstrap failure:

- `:ws_retry_fun` is called with the current retry state
- the returned `:delay` is used before the next attempt
- the updated retry state is stored for the next failure

The retry state carries across transport setup, upgrade confirmation, and bootstrap.
It resets to the initial `:ws_retry_opts` when bootstrap succeeds and the session
becomes ready. The producer resets `frame_handler_state` when starting the
pending upgrade.

## Liveness

The idle deadline starts when Gun confirms the WebSocket upgrade and any
configured bootstrap succeeds. The producer measures `:ws_timeout` in monotonic
milliseconds from readiness or the most recent activity on that ready session.

The deadline is refreshed by inbound data and pong frames delivered to the
producer, including data the frame handler accepts with `{:skip, new_state}`.
If a check runs before the latest deadline, it waits only for the remaining
time. When the deadline expires, the producer emits a timeout event and
reconnects.

`ws_timeout: nil` (the default) disables idle checks. The transport startup
deadline (`:await_timeout`) and the pending upgrade deadline
(`:upgrade_timeout`) apply independently.

## Important consequence

If your protocol emits heartbeats or acknowledgements that should not be sent downstream, handle them with `{:skip, new_state}` rather than dropping them outside the frame handler. That keeps the connection healthy without polluting Broadway messages.
