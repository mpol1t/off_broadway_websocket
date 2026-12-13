# Configuration

`OffBroadwayWebSocket.Producer` accepts these primary options.

## Required

- `:url` - websocket base URL
- `:path` - request path and query string if needed

## Common optional settings

- `:ws_timeout` - idle timeout in milliseconds, checked after the WebSocket is ready
- `:await_timeout` - timeout in milliseconds for the transport to come up via `:gun.await_up/2`
- `:upgrade_timeout` - positive integer deadline in milliseconds for Gun to confirm the
  WebSocket upgrade after accepting its request. Defaults to `10_000`.
- `:headers` - websocket upgrade headers
- `:headers_fn` - optional zero-arity callback for per-connect header refresh
- `:telemetry_id` - prefix for telemetry events
- `:gun_opts` - options forwarded to `:gun`
- `:min_demand` / `:max_demand` - Broadway producer demand settings

## Retry behavior

- `:ws_retry_opts` - retry state map
- `:ws_retry_fun` - function used to compute the next retry state

A pending upgrade that times out or receives an aborting Gun error follows the
producer's retry policy. A final HTTP response that declines the upgrade stops
the producer with `{:handshake_failure, {status, headers}}`. See
[Auth Refresh and Handshake Failures](auth_refresh_and_handshake_failures.md).
An invalid `:upgrade_timeout` stops startup with `{:invalid_upgrade_timeout, value}`.

The default retry state is:

```elixir
%{
  max_retries: 5,
  retries_left: 5,
  delay: 10_000
}
```

## Bootstrap and session hooks

- `:on_upgrade` - optional MFA run after websocket upgrade and before readiness
- `:frame_handler` - optional MFA run for normalized inbound data frames
- `:frame_handler_state` - initial connection-local state for `:frame_handler`

## Header refresh for authenticated feeds

Use static `:headers` when auth headers are long-lived.
Use `:headers_fn` when headers need to be refreshed each reconnect.

`headers_fn` may return:

- `[{"header", "value"}]`
- `{:ok, [{"header", "value"}]}`
- `{:error, reason}` (connection attempt fails and retry/backoff applies)

## `gun_opts`

When `gun_opts[:transport]` is omitted, the URL scheme selects the transport
regardless of the port. `wss://` and `https://` use TLS. `ws://` and `http://`
use TCP. Set `gun_opts[:transport]` explicitly to override the scheme.
For a scheme-less URL, Gun selects the default transport by port. Gun receives
any caller-supplied `:tls_opts`, including certificate verification settings.

The built-in producer adapter sets Gun's transport retries to `retry: 0`.
Configure reconnects with the producer's `:ws_retry_opts` and `:ws_retry_fun`.
Producer startup accepts an omitted `gun_opts[:retry]` or an explicit zero
and rejects any other value or a supplied `gun_opts[:retry_fun]`.
Standalone `OffBroadwayWebSocket.Client.connect/5` forwards caller-supplied Gun
retry options.

Use `:gun_opts` to configure:

- transport (`:tcp` or `:tls`)
- TLS verification
- HTTP version
- websocket keepalive and ping behavior

Omit `gun_opts[:ws_opts][:flow]` when using the producer with the built-in Gun
adapter. Producer startup rejects positive integers for this option because a
finite receive window requires replenishing Gun credits. Gun credits count
received frames, while Broadway demand counts emitted payloads. Callers managing
their own Gun credits can set `:flow` with the low-level
`OffBroadwayWebSocket.Client.connect/5`.

Example:

```elixir
gun_opts: %{
  connect_timeout: 5_000,
  protocols: [:http],
  transport: :tls,
  tls_opts: [
    verify: :verify_peer,
    cacertfile: CAStore.file_path()
  ],
  ws_opts: %{
    keepalive: 10_000,
    silence_pings: false
  },
  http_opts: %{
    version: :"HTTP/1.1"
  }
}
```
