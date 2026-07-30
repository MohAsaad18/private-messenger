import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Registered via FirebaseMessaging.onBackgroundMessage in main() — must
/// stay a top-level function per FCM's requirements (a fresh background
/// isolate calls this directly; it can't be a class method). Deliberately
/// does nothing: Android displays "notification"-type messages (the only
/// kind this app ever sends — see fcm.py's send_notification) natively
/// without any app code running, even fully terminated. This only exists
/// because some Android versions/OEMs are more reliable about background
/// delivery when a handler is registered at all, not because there's
/// anything to actually do here.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {}

/// Feature A: push notifications via FCM, backed by flutter_local_notifications
/// for the one case FCM doesn't handle automatically (foreground display).
///
/// Privacy: every notification this app shows is generic — "New message" /
/// "from someone" — never the actual message text, and never even the
/// sender's real local nickname (the backend has no way to know that;
/// nicknames are local-only by design, see LocalDatabase.displayName). The
/// only sender-identifying data that ever crosses FCM is the sender's raw
/// user id in the notification's `data` field, used purely for
/// tap-to-open-chat routing and never rendered as text — see fcm.py.
///
/// Fully optional at runtime: every method here is wrapped so a missing or
/// broken Firebase setup (no google-services.json yet, see README's
/// Feature A section) just means no push notifications, never a broken
/// app or a broken AppState.connect().
class PushNotificationService {
  final FlutterLocalNotificationsPlugin _local = FlutterLocalNotificationsPlugin();

  // Must match the channel id in AndroidManifest.xml's
  // com.google.firebase.messaging.default_notification_channel_id
  // meta-data, so background/terminated FCM-displayed notifications land
  // in the same named channel as the ones shown here for the foreground.
  static const _channelId = 'messages';
  static const _channelName = 'Messages';

  /// Fires with a fresh FCM token whenever one is available (first fetch or
  /// a refresh) — the caller (AppState) is responsible for POSTing it to
  /// /register_fcm_token.
  void Function(String token)? onToken;

  /// Fires with the peer id a notification (foreground tap, or a
  /// background/terminated FCM tap) should open a chat for.
  void Function(String peer)? onNotificationTap;

  bool _initialized = false;

  /// Registers listeners for all three states this app cares about
  /// (foreground display, background tap, terminated cold-start tap) and
  /// creates the Android notification channel. Call once, early (main()),
  /// independent of whether the user has connected yet this session — a
  /// terminated-app notification tap needs these listeners already
  /// registered before AppState.connect() ever runs.
  Future<void> initialize() async {
    if (_initialized) return;
    try {
      await _local.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ),
        onDidReceiveNotificationResponse: (response) {
          final peer = response.payload;
          if (peer != null && peer.isNotEmpty) onNotificationTap?.call(peer);
        },
      );
      const channel = AndroidNotificationChannel(
        _channelId,
        _channelName,
        importance: Importance.high,
      );
      await _local
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(channel);

      FirebaseMessaging.onMessage.listen(_showForegroundNotification);
      FirebaseMessaging.onMessageOpenedApp.listen(_handleRemoteTap);
      final initialMessage = await FirebaseMessaging.instance.getInitialMessage();
      if (initialMessage != null) _handleRemoteTap(initialMessage);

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
    if (notification == null) return;
    unawaited(_local.show(
      message.hashCode,
      notification.title,
      notification.body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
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
