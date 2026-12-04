import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;

import '../network/auth_client.dart';
import '../storage/secure_store.dart';

// Must match the channel ids PushNotificationService.initialize() creates
// below — top-level so the background-isolate functions further down
// (which can't reference instance members) can use the same ids.
const _kChannelId = 'messages';
const _kChannelName = 'Messages';
const _kCallChannelId = 'calls';
const _kCallChannelName = 'Incoming calls';

// Distinguishes a call-notification payload from a plain chat one on the
// same `payload` string field (flutter_local_notifications gives every
// notification exactly one payload string, no separate "kind" field) —
// see PushNotificationService's response handling.
const _kCallPayloadPrefix = 'call:';

/// Registered via FirebaseMessaging.onBackgroundMessage in main() — must
/// stay a top-level function per FCM's requirements (a fresh background
/// isolate calls this directly; it can't be a class method).
///
/// For an ordinary chat message (has a `notification` block): does
/// nothing, same as before v1.1 — Android displays it natively without
/// any app code running, even fully terminated.
///
/// For a call push (v1.1: `data['type'] == 'call'`, deliberately
/// data-only — see fcm.py's send_call_notification): builds and shows
/// the rich "calls" channel notification ourselves — Accept/Decline
/// actions, full-screen intent, distinct channel — since a bare FCM
/// auto-display has none of that. This is the realistic scope of "ring
/// while backgrounded/killed" achievable without a full native CallKit-
/// style integration: a loud, actionable, full-screen-capable
/// notification, not an actual looping ringtone service.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  if (message.data['type'] != 'call') return;
  final peer = message.data['peer'];
  if (peer is! String || peer.isEmpty) return;

  final local = FlutterLocalNotificationsPlugin();
  await local.initialize(
    const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        // Permission is asked later, via requestPermissionAndGetToken.
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    ),
    onDidReceiveNotificationResponse: notificationResponseHandler,
    onDidReceiveBackgroundNotificationResponse: notificationResponseHandler,
  );
  const callChannel = AndroidNotificationChannel(
    _kCallChannelId,
    _kCallChannelName,
    description: 'Incoming voice calls',
    importance: Importance.max,
  );
  await local
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(callChannel);

  await local.show(
    peer.hashCode,
    // Generic, like every other notification this app shows (see class
    // docstring) — never the caller's real local nickname, which the
    // backend never has anyway.
    'Incoming call',
    'Amaan voice call',
    NotificationDetails(
      android: AndroidNotificationDetails(
        _kCallChannelId,
        _kCallChannelName,
        channelDescription: 'Incoming voice calls',
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.call,
        fullScreenIntent: true,
        ongoing: true,
        autoCancel: false,
        // A caller who gives up sends this device nothing, so the
        // notification expires with the queued call (see the server's
        // queue_call_offer) instead of staying up forever.
        timeoutAfter: 45000,
        playSound: true,
        enableVibration: true,
        vibrationPattern: Int64List.fromList([0, 1000, 500, 1000, 500, 1000]),
        actions: const [
          AndroidNotificationAction('accept', 'Accept',
              showsUserInterface: true, cancelNotification: true),
          AndroidNotificationAction('decline', 'Decline',
              showsUserInterface: false, cancelNotification: true),
        ],
      ),
    ),
    payload: '$_kCallPayloadPrefix$peer',
  );
}

/// Shared response handler for BOTH `onDidReceiveNotificationResponse`
/// (already-running isolate) and `onDidReceiveBackgroundNotificationResponse`
/// (fresh isolate, app not running) — top-level per flutter_local_
/// notifications' requirement for the background variant. Only acts on
/// call-notification taps (payload prefixed [_kCallPayloadPrefix]);
/// plain chat-notification taps are handled separately by
/// PushNotificationService's instance callback (`onNotificationTap`),
/// wired directly in `initialize()` below since those never need to
/// survive a background isolate.
///
/// DECLINE is the only action handled HERE, synchronously, because it's
/// the only one that must happen even if the user never actually opens
/// the app: a single best-effort HTTP POST to /call_decline (see
/// main.py), using credentials read straight from SecureStore since
/// there's no live AppState in a fresh background isolate. ACCEPT and a
/// plain body tap are deliberately NOT handled here — both launch the
/// app (the plugin does this itself for a tap, and for an action only
/// when `showsUserInterface: true`, which Accept sets), and the
/// subsequently-running app picks the same response back up via
/// `FlutterLocalNotificationsPlugin.getNotificationAppLaunchDetails()`
/// in `initialize()` below — the correct, documented cold-start API for
/// "was this app launched by tapping a local notification," the local-
/// notification equivalent of FCM's `getInitialMessage()`.
@pragma('vm:entry-point')
Future<void> notificationResponseHandler(NotificationResponse response) async {
  final payload = response.payload;
  if (payload == null || !payload.startsWith(_kCallPayloadPrefix)) return;
  if (response.actionId != 'decline') return;
  WidgetsFlutterBinding.ensureInitialized();
  final callerId = payload.substring(_kCallPayloadPrefix.length);
  try {
    final secureStore = SecureStore();
    final calleeId = await secureStore.readKey('app.generated_id');
    final server = await secureStore.readKey('app.server_url');
    if (calleeId == null || server == null) return;
    final auth =
        AuthClient(serverUrl: server, userId: calleeId, secureStore: secureStore);
    await auth
        .send((headers) => http.post(
              Uri.parse('$server/call_decline'),
              headers: {'Content-Type': 'application/json', ...headers},
              body: jsonEncode({'caller_id': callerId, 'callee_id': calleeId}),
            ))
        .timeout(const Duration(seconds: 10));
  } catch (e) {
    debugPrint('FCM: background call decline failed: $e');
  }
}

/// Feature A: push notifications via FCM, backed by flutter_local_notifications
/// for the cases FCM doesn't handle automatically (foreground display, and
/// v1.1's richer call notification — see [firebaseMessagingBackgroundHandler]).
///
/// Privacy: every notification this app shows is generic — "New message" /
/// "from someone" / "Incoming call" — never the actual message content,
/// and never even the sender's real local nickname (the backend has no way
/// to know that; nicknames are local-only by design, see
/// LocalDatabase.displayName). The only sender-identifying data that ever
/// crosses FCM is the sender's raw user id in the notification's `data`
/// field, used purely for tap-to-open routing and never rendered as text —
/// see fcm.py.
///
/// Fully optional at runtime: every method here is wrapped so a missing or
/// broken Firebase setup (no google-services.json yet, see README's
/// Feature A section) just means no push notifications, never a broken
/// app or a broken AppState.connect().
class PushNotificationService {
  final FlutterLocalNotificationsPlugin _local = FlutterLocalNotificationsPlugin();

  /// Fires with a fresh FCM token whenever one is available (first fetch or
  /// a refresh) — the caller (AppState) is responsible for POSTing it to
  /// /register_fcm_token.
  void Function(String token)? onToken;

  /// Fires with the peer id a notification (foreground tap, or a
  /// background/terminated FCM tap) should open a chat for.
  void Function(String peer)? onNotificationTap;

  /// v1.1: fires when a call notification's body, or its "Accept" action
  /// specifically, is tapped. [autoAccept] is true only for the Accept
  /// action (the call should be answered the moment its offer arrives,
  /// no second manual tap needed) — false for a plain body tap (just open
  /// the app to the normal ringing screen for a manual decision). Never
  /// fires for Decline — see [notificationResponseHandler]'s docstring
  /// for why that's handled independently of whether the app ever opens.
  void Function(String peer, bool autoAccept)? onIncomingCallNotification;

  bool _initialized = false;

  void _handleResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    if (payload.startsWith(_kCallPayloadPrefix)) {
      if (response.actionId == 'decline') return; // handled by notificationResponseHandler
      final peer = payload.substring(_kCallPayloadPrefix.length);
      onIncomingCallNotification?.call(peer, response.actionId == 'accept');
      return;
    }
    onNotificationTap?.call(payload);
  }

  /// Registers listeners for all three states this app cares about
  /// (foreground display, background tap, terminated cold-start tap) and
  /// creates the Android notification channels. Call once, early (main()),
  /// independent of whether the user has connected yet this session — a
  /// terminated-app notification tap needs these listeners already
  /// registered before AppState.connect() ever runs.
  Future<void> initialize() async {
    if (_initialized) return;
    try {
      await _local.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          iOS: DarwinInitializationSettings(
            // Permission is asked later, via requestPermissionAndGetToken.
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
        ),
        onDidReceiveNotificationResponse: _handleResponse,
        onDidReceiveBackgroundNotificationResponse: notificationResponseHandler,
      );
      const channel = AndroidNotificationChannel(
        _kChannelId,
        _kChannelName,
        importance: Importance.high,
      );
      const callChannel = AndroidNotificationChannel(
        _kCallChannelId,
        _kCallChannelName,
        description: 'Incoming voice calls',
        importance: Importance.max,
      );
      final androidPlugin = _local
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(channel);
      await androidPlugin?.createNotificationChannel(callChannel);

      FirebaseMessaging.onMessage.listen(_showForegroundNotification);
      FirebaseMessaging.onMessageOpenedApp.listen(_handleRemoteTap);
      final initialMessage = await FirebaseMessaging.instance.getInitialMessage();
      if (initialMessage != null) _handleRemoteTap(initialMessage);

      // v1.1: cold start via tapping OUR OWN call notification (built by
      // firebaseMessagingBackgroundHandler, not FCM's auto-display) — a
      // separate cold-start API from getInitialMessage() above, which
      // only ever covers FCM's own auto-shown "notification"-block
      // messages, never a local notification this app built itself.
      final launchDetails = await _local.getNotificationAppLaunchDetails();
      final launchResponse = launchDetails?.notificationResponse;
      if ((launchDetails?.didNotificationLaunchApp ?? false) && launchResponse != null) {
        _handleResponse(launchResponse);
      }

      FirebaseMessaging.instance.onTokenRefresh.listen((token) {
        debugPrint('FCM: token refreshed (${token.length} chars)');
        onToken?.call(token);
      });

      _initialized = true;
      debugPrint('FCM: PushNotificationService.initialize() succeeded');
    } catch (e, st) {
      // Firebase not configured (no google-services.json yet) or the
      // platform channel is unavailable (e.g. a test host) — no push
      // notifications, nothing else about the app is affected. Logged,
      // not silent, so "why aren't notifications working" is diagnosable
      // from `adb logcat` instead of a guessing game.
      debugPrint('FCM: initialize() failed, push notifications disabled: $e\n$st');
    }
  }

  /// Call once, after AppState.connect() succeeds — never before, so the
  /// permission prompt only appears once the user has a reason to say
  /// yes (see main.dart). Returns the current token, or null if
  /// permission was denied, Firebase isn't configured, or anything else
  /// went wrong.
  Future<String?> requestPermissionAndGetToken() async {
    try {
      final settings = await FirebaseMessaging.instance.requestPermission();
      debugPrint('FCM: requestPermission() -> ${settings.authorizationStatus}');
      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        debugPrint('FCM: permission denied, not fetching a token');
        return null;
      }
      final token = await FirebaseMessaging.instance.getToken();
      debugPrint(token == null
          ? 'FCM: getToken() returned null'
          : 'FCM: getToken() succeeded (${token.length} chars)');
      return token;
    } catch (e, st) {
      debugPrint('FCM: requestPermissionAndGetToken() failed: $e\n$st');
      return null;
    }
  }

  void _showForegroundNotification(RemoteMessage message) {
    final notification = message.notification;
    debugPrint('FCM: onMessage (foreground) received, '
        'hasNotification=${notification != null}, data=${message.data}');
    // v1.1 call pushes are data-only (no `notification` block, see
    // fcm.py's send_call_notification) precisely so they never show a
    // notification here — while the app is genuinely in the foreground,
    // an incoming call is already surfacing live via the open /ws/
    // signaling socket (CallManager.handleSignal -> IncomingCallScreen),
    // so a notification on top of that would be redundant.
    if (notification == null) return;
    unawaited(_local.show(
      message.hashCode,
      notification.title,
      notification.body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          _kChannelId,
          _kChannelName,
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
      // Only ever the sender's id, for tap-routing — see class docstring.
      payload: message.data['peer'] as String?,
    ));
  }

  void _handleRemoteTap(RemoteMessage message) {
    final peer = message.data['peer'];
    debugPrint('FCM: notification tapped, data=${message.data}');
    if (peer is String && peer.isNotEmpty) onNotificationTap?.call(peer);
  }
}
