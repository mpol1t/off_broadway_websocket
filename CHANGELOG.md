# Changelog

All notable changes to this project are documented in this file.

The format is based on Keep a Changelog, and this project follows Semantic Versioning.

## [3.0.0] - 2026-12-13

### Changed

- The Broadway producer's built-in Gun adapter rejects nonzero `gun_opts[:retry]` and any `gun_opts[:retry_fun]`. Remove these options and use `:ws_retry_opts` and `:ws_retry_fun` to configure reconnects.
- The built-in producer adapter rejects finite Gun WebSocket receive windows. Remove positive integer values from `gun_opts[:ws_opts][:flow]` in producer configuration. Standalone `OffBroadwayWebSocket.Client.connect/5` still supports Gun retry and flow options.

### Added

- Add `:upgrade_timeout`, a separate deadline for pending WebSocket upgrades that defaults to 10,000 milliseconds. A timeout retires the attempt and follows the producer retry policy.

### Fixed

- Give the producer sole ownership of Gun attempts. Release failed connections, schedule at most one replacement per retirement, and ignore late frames and idle timers from retired sessions.
- Keep informational HTTP responses pending and report final upgrade rejections as `{:handshake_failure, {status, headers}}`.
- Validate all bootstrap frames before submitting any of them. Reset the retry budget after successful bootstrap when the session becomes ready.
- Measure ready WebSocket idle deadlines in monotonic milliseconds and rearm early checks for the remaining time. Review subsecond `:ws_timeout` values when upgrading since they now expire at the configured duration.

## [2.0.1] - 2026-12-05

### Security

- Select TLS by default for `wss://` and `https://` URLs on every port, preventing plaintext WebSocket upgrade requests on nonstandard ports.
- Select TCP by default for `ws://` and `http://` URLs. Explicit `gun_opts[:transport]` overrides and caller-supplied TLS options still apply.

## [2.0.0] - 2026-11-29

### Security

- Require Gun 2.8 or later within the 2.x series, which requires Cowlib 2.22.0 or later.
- Require `ssl_verify_fun` 1.1.9 or later within the 1.x series to pick up the hostname verification fix.

### Changed

- Require Elixir 1.17 and Erlang/OTP 27 or later. Upgrade older runtimes before installing this release.
- Gun 2.8 defaults to a 32 KiB HTTP/2 header-list limit. Review explicit Gun options if your upstream requires larger header lists.
- Preserve the connection error tuples returned by Gun and initialize the producer's message queue in the state constructor.

## [1.2.2] - 2026-07-14

### Changed

- Fixed `gun_opts[:ws_opts]` handling so documented websocket upgrade options are forwarded via `:gun.ws_upgrade/4`.

### Tests

- Added coverage verifying `ws_opts` is passed through to the Gun websocket upgrade call.

## [1.2.1] - 2026-03-22

### Added

- Added optional `:headers_fn` connection option for dynamic websocket upgrade header refresh on each connect/reconnect attempt.
- Added HexDocs guide for auth-header refresh and handshake-failure behavior.

### Changed

- `OffBroadwayWebSocket.Client.connect_once/1` now resolves headers through `:headers_fn` when configured and returns typed errors for invalid callback results.
- Handshake failures with `:gun_response` in both `:nofin` and `:fin` variants now stop deterministically with `{:handshake_failure, {status, headers}}`.

### Tests

- Added coverage for `headers_fn` success/error paths and `:fin` handshake-failure handling.

## [1.2.0] - 2026-03-13

### Added

- Added `:on_upgrade` to send outbound websocket frames immediately after upgrade and before the connection is considered ready.
- Added `:frame_handler` and `:frame_handler_state` for session-aware inbound websocket protocols.
- Added reconnect-time reset of connection-local frame-handler state.
- Added HexDocs guide structure for configuration, bootstrap hooks, frame handlers, retry/liveness, and telemetry.

### Changed

- Treat immediate `on_upgrade` callback failures and immediate `:gun.ws_send/3` failures as bootstrap failures that follow reconnect/backoff.
- Allow skipped inbound frames to refresh liveness when using a `:frame_handler`.
- Delay connection-success telemetry and ready-state transition until bootstrap frames have been sent successfully.

### Tests

- Expanded producer and state coverage for bootstrap success/failure, frame-handler emit/skip/error paths, and reconnect state reset.

## [1.1.1] - 2025-03-05

### Changed

- Released the current `1.1.x` line after the signal-handling improvements from `1.1.0`.

## [1.1.0] - 2025-03-02

### Added

- Added a dedicated telemetry module and expanded connection telemetry coverage.
- Added handling for missing `:gun_ws` signal clauses.

### Changed

- Improved connection defaults and state enforcement.
- Refactored producer and state handling around websocket lifecycle and retry behavior.
- Improved project documentation.

## [1.0.2] - 2024-10-29

### Changed

- Released the `1.0.x` line before the later signal-handling and telemetry refactor work.
