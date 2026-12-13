# On Upgrade Bootstrap

Some websocket APIs require outbound subscribe or bootstrap frames after the websocket upgrade completes.

Use `:on_upgrade` for that case.

## Contract

Pass an MFA:

```elixir
on_upgrade: {MyApp.Subscriptions, :bootstrap_frames, [args]}
```

The callback must return one of:

- `{:ok, []}`
- `{:ok, [{:text | :binary, iodata()}, ...]}`
- `{:error, reason}`

## Semantics

- the callback runs after websocket upgrade
- the producer validates the complete result before submitting any frames
- the producer submits valid frames in order with `:gun.ws_send/3`
- after submitting all frames, the producer becomes ready and emits connection-success telemetry
- `{:ok, []}` completes bootstrap without submitting frames

Readiness means local submission to Gun. Handle peer acknowledgements in your application protocol.

## Failure behavior

These are treated as bootstrap failures:

- callback returns `{:error, reason}`
- callback returns an invalid result
- immediate `:gun.ws_send/3` failure for any returned frame
- callback raises

Bootstrap failure follows the same reconnect/backoff path as connection failure.

## Typical use cases

- Kraken-style post-upgrade subscribe messages
- authentication or session-init frames
- initial channel registration before downstream processing starts
