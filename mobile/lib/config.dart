/// The ONE place to update after deploying the backend for real — see
/// README's "Production deployment (Railway)" section for the full
/// walkthrough. Everything else (Setup screen's prefilled field, TURN
/// credential fetching in webrtc_service.dart) follows this value, since
/// they all go through AppState.serverUrl, which defaults to it.
///
/// Update this to your actual Railway URL (e.g.
/// "https://amaan-relay.up.railway.app") once you've deployed, then
/// rebuild the release APK — see README's "Signed release APK" section.
/// Left pointing at the Android emulator's host-loopback address
/// (10.0.2.2 = the host machine, from inside the emulator) until then,
/// so local development keeps working out of the box.
const String defaultRelayUrl = 'http://10.0.2.2:8765';
