/// The ONE place to update after deploying the backend for real — see
/// README's "Phase 6 — production deployment (Railway)" section for the
/// full walkthrough. Everything else (Setup screen's prefilled field,
/// TURN credential fetching in webrtc_service.dart, and the WebSocket
/// URL used for /ws/relay + /ws/signaling) follows this value, since
/// they all go through AppState.serverUrl, which defaults to it.
///
/// Only an HTTP(S) base URL is stored — there's no separate "default
/// WebSocket URL" constant, because AppState.connect derives one from
/// this value automatically (`server.replaceFirst('http', 'ws')`, which
/// turns "https://" into "wss://" too, since "http" is literally the
/// first four characters of "https"). Pointing this at an `https://` URL
/// is therefore sufficient on its own to make the app use `wss://` for
/// both WebSocket endpoints — verified: 'https://foo'.replaceFirst(
/// 'http', 'ws') == 'wss://foo'.
///
/// Deployed 2026-07-26: Railway (see README) — backend, Postgres, Redis,
/// and Metered.ca TURN all live, working without any particular laptop
/// needing to be on.
const String defaultRelayUrl = 'https://private-messenger-production.up.railway.app';
