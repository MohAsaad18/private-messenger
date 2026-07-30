import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config.dart';
import '../crypto/key_backup.dart';
import '../crypto/signal_service.dart';
import '../messaging/wire_payload.dart';
import '../network/relay_client.dart';
import '../notifications/push_notification_service.dart';
import '../storage/local_database.dart';
import '../storage/secure_store.dart';
import '../validation.dart';
import 'call_manager.dart';

/// App-wide state: owns the SQLCipher database, SignalService, and
/// RelayClient. UI layers only ever see plaintext through here; everything
/// that leaves this object toward the network is already encrypted.
class AppState extends ChangeNotifier {
  /// [pushService] is optional so tests (which never call Firebase.
  /// initializeApp — see main.dart) can construct AppState with just the
  /// first two args, same as before Feature A existed. Every call this
  /// class makes into it is wrapped so a Firebase-less test host (or a
  /// real device without google-services.json yet) never breaks connect().
  AppState(this._secureStore, this._callManager, [PushNotificationService? pushService])
      : _push = pushService ?? PushNotificationService();

  final SecureStore _secureStore;
  final CallManager _callManager;
  final PushNotificationService _push;

  // 'generated_id' (not the legacy 'app.user_id'): ids are minted by the
  // app, unguessable, and never chosen or edited by the user.
  static const _kGeneratedId = 'app.generated_id';
  static const _kDisplayName = 'app.display_name';
  static const _kServer = 'app.server_url';

  LocalDatabase? _db;
  SignalService? _signal;
  RelayClient? _relay;

  String? userId;
  String displayName = '';
  String serverUrl = defaultRelayUrl;
  bool get connected => _signal != null;
  String? lastError;

  /// True while a dropped relay/signaling socket is mid-backoff, trying
  /// to reconnect on its own (see relay_client.dart) — drives a small
  /// "Reconnecting…" indicator in the UI.
  bool get isReconnecting => _relay?.isReconnecting ?? false;

  /// Set by [handleNotificationTap], consumed once by _AppRoot (main.dart)
  /// to push a ChatScreen for this peer, then cleared. Only ever set once
  /// [connected] is true (handleNotificationTap auto-connects first if
  /// needed), so main.dart doesn't need its own connected check.
  String? pendingChatPeer;

  void clearPendingChatPeer() => pendingChatPeer = null;

  /// Loads (or mints on first launch) this device's random user id.
  /// Falls back to an ephemeral in-memory id if secure storage is
  /// unavailable (host-side widget tests).
  Future<String> ensureUserId() async {
    final existing = userId;
    if (existing != null) return existing;
    String id;
    try {
      final stored = await _secureStore.readKey(_kGeneratedId);
      if (stored != null && validateUserId(stored) == null) {
        id = stored;
      } else {
        id = generateUserId();
        await _secureStore.writeKey(_kGeneratedId, id);
      }
    } catch (_) {
      id = generateUserId();
    }
    userId = id;
    notifyListeners();
    return id;
  }

  /// Prefill setup fields from the previous run. Returns nulls when secure
  /// storage is unavailable (e.g. host-side widget tests).
  Future<(String?, String?)> savedSettings() async {
    try {
      return (
        await _secureStore.readKey(_kDisplayName),
        await _secureStore.readKey(_kServer),
      );
    } catch (_) {
      return (null, null);
    }
  }

  /// Builds this device's recovery phrase from whatever identity is
  /// currently in SecureStore. Available any time after the first
  /// successful [connect] (that's when the identity key pair first gets
  /// generated) — does not require an active connection.
  ///
  /// This is the ONLY backup mechanism: there is no server-side copy of
  /// this key, by design (see SECURITY.md / architecture.md). It restores
  /// this device's address (user id) and long-term identity key on a new
  /// device — it does NOT and CANNOT restore message history, which only
  /// ever existed locally on this device.
  Future<String> exportRecoveryPhrase() async {
    final stored = await _secureStore.readKey(SignalService.kIdentityKeyPairKey);
    final uid = userId;
    if (stored == null || uid == null) {
      throw StateError('No identity yet — connect at least once first');
    }
    final identityKeyPair = IdentityKeyPair.fromSerialized(base64Decode(stored));
    return KeyBackup.encode(
      identityPrivateKey:
          Uint8List.fromList(identityKeyPair.getPrivateKey().serialize()),
      userId: uid,
    );
  }

  /// Restores a user id + identity key pair from a recovery phrase, for
  /// setting up a new device after losing the old one. Writes directly
  /// into SecureStore under the same keys SignalService.initialize()
  /// already reads on first connect — so the very next [connect] call
  /// picks up the restored identity transparently, no separate
  /// "restore mode" needed anywhere else.
  ///
  /// Meant to be called from the Setup screen BEFORE the first [connect].
  /// A fresh registration id and prekeys are generated as usual (those
  /// always rotate) — only the long-term identity key and address survive
  /// the restore. Throws [FormatException] on a malformed phrase.
  Future<void> restoreFromRecoveryPhrase(String phrase) async {
    final decoded = KeyBackup.decode(phrase);
    final idError = validateUserId(decoded.userId);
    if (idError != null) {
      throw FormatException('Recovery phrase decoded to an invalid id: $idError');
    }

    final keyPair = Curve.generateKeyPairFromPrivate(decoded.identityPrivateKey);
    final identityKeyPair = IdentityKeyPair(IdentityKey(keyPair.publicKey), keyPair.privateKey);

    await _secureStore.writeKey(
        SignalService.kIdentityKeyPairKey, base64Encode(identityKeyPair.serialize()));
    await _secureStore.writeKey(
        SignalService.kRegistrationIdKey, generateRegistrationId(false).toString());
    await _secureStore.writeKey(_kGeneratedId, decoded.userId);

    userId = decoded.userId;
    notifyListeners();
  }

  /// Opens the encrypted DB, initializes Signal state (generating identity
  /// and prekeys on first run), registers our bundle, and connects the
  /// relay WebSocket. The user id is the generated one — callers only
  /// supply the relay URL and the cosmetic display name.
  ///
  /// Throws [ArgumentError] on invalid input — the UI validates first, but
  /// nothing may connect with a bad id/URL even if called directly.
  Future<void> connect(String server, {String displayName = ''}) async {
    final user = await ensureUserId();
    final idError = validateUserId(user);
    if (idError != null) throw ArgumentError(idError);
    final urlError = validateServerUrl(server);
    if (urlError != null) throw ArgumentError(urlError);
    final nameError = validateDisplayName(displayName.trim());
    if (nameError != null) throw ArgumentError(nameError);

    lastError = null;
    try {
      final db = LocalDatabase.open(
        await _dbPath(),
        await _secureStore.getOrCreateDbKeyHex(),
      );

      final signal = SignalService(
        _secureStore,
        userId: user,
        serverUrl: server,
        storage: db,
      );
      await signal.initialize();
      await signal.uploadPrekeyBundle();

      final relay = RelayClient();
      // RelayClient auto-retries a dropped socket with backoff on its
      // own (see relay_client.dart) — this just surfaces that state to
      // the UI so it can show a "Reconnecting…" indicator.
      relay.onReconnectingChanged = (_) => notifyListeners();
      final wsBase = server.replaceFirst('http', 'ws');
      relay.connectMessageRelay(user, wsBase, onMessage: _onIncoming);
      relay.connectSignaling(user, wsBase, onSignal: _callManager.handleSignal);
      _callManager.bind(relay, server);

      _db = db;
      _signal = signal;
      _relay = relay;
      serverUrl = server;
      this.displayName = displayName.trim();
      await _secureStore.writeKey(_kDisplayName, this.displayName);
      await _secureStore.writeKey(_kServer, server);

      // Push notifications (Feature A): request permission only now that
      // there's a reason to (never before Connect — see main.dart/README).
      // Every step here is best-effort: no Firebase configured yet, no
      // permission granted, or a network hiccup all just mean no push
      // notifications, never a failed connect(). See push_notification_
      // service.dart for why registration lives here rather than in
      // RelayClient — RelayClient only knows about the message/signaling
      // sockets, it has no concept of FCM at all.
      _push.onToken = (token) => unawaited(_registerFcmToken(user, server, token));
      debugPrint('FCM: connect() succeeded for $user, requesting notification '
          'permission + token');
      unawaited(_push.requestPermissionAndGetToken().then((token) {
        if (token != null) {
          unawaited(_registerFcmToken(user, server, token));
        } else {
          debugPrint('FCM: no token to register (permission denied, Firebase '
              'unconfigured, or getToken() failed — see prior log lines)');
        }
      }));
    } catch (e) {
      lastError = e.toString();
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  Future<String> _dbPath() async {
    final docs = await getApplicationDocumentsDirectory();
    return p.join(docs.path, 'private_messenger.db');
  }

  /// Full manual reset for a device stuck with an unusable encrypted
  /// store (see SecureStore's docstring for the automatic version of
  /// this — this is the explicit, user-triggered escape hatch for cases
  /// automatic recovery can't reach, e.g. a local SQLCipher DB file left
  /// orphaned by a key that no longer matches it). Wipes BOTH layers
  /// together deliberately, not just secure storage alone: leaving a
  /// stale DB file around with a freshly-regenerated (different) key
  /// would just trade today's crypto error for the exact same failure on
  /// the next launch.
  ///
  /// Destructive and irreversible: local message history and this
  /// device's identity (user id) are permanently gone afterward — the UI
  /// (SettingsScreen) requires an explicit confirmation before calling
  /// this, same as [restoreFromRecoveryPhrase]'s overwrite guard.
  Future<void> resetEncryption() async {
    _relay?.dispose();
    _db?.close();
    _db = null;
    _signal = null;
    _relay = null;
    pendingChatPeer = null;

    try {
      await _secureStore.deleteAll();
    } catch (e) {
      debugPrint('AppState.resetEncryption: SecureStore.deleteAll() failed: $e');
    }

    try {
      final path = await _dbPath();
      // SQLite/SQLCipher can leave -wal/-shm auxiliary files alongside
      // the main one depending on journal mode — clear all three so
      // nothing stale survives to confuse the next open.
      for (final suffix in ['', '-wal', '-shm']) {
        final f = File('$path$suffix');
        if (await f.exists()) await f.delete();
      }
    } catch (e) {
      debugPrint('AppState.resetEncryption: deleting the local DB file failed: $e');
    }

    userId = null;
    displayName = '';
    serverUrl = defaultRelayUrl;
    lastError = null;
    notifyListeners();
  }

  /// POSTs a fresh or refreshed FCM token to the backend. Best-effort —
  /// a token the backend never learns about just means this device won't
  /// get push notifications until the next successful registration (e.g.
  /// the next token refresh), never a broken app — but logged either way
  /// (not silent) so a registration failure is diagnosable from
  /// `adb logcat` instead of a guessing game.
  Future<void> _registerFcmToken(String userId, String server, String token) async {
    debugPrint('FCM: POST /register_fcm_token for $userId (${token.length} char token)');
    try {
      final resp = await http.post(
        Uri.parse('$server/register_fcm_token'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'user_id': userId, 'fcm_token': token}),
      );
      if (resp.statusCode == 200) {
        debugPrint('FCM: /register_fcm_token succeeded: ${resp.body}');
      } else {
        debugPrint('FCM: /register_fcm_token returned HTTP ${resp.statusCode}: ${resp.body}');
      }
    } catch (e, st) {
      debugPrint('FCM: /register_fcm_token request failed: $e\n$st');
    }
  }

  /// Called when a push notification is tapped (foreground, background,
  /// or a terminated cold-start — see PushNotificationService). If this
  /// device was connected in a previous session but the app was fully
  /// killed since, [connected] is false here even though an identity and
  /// saved server already exist — reconnect using them before opening the
  /// chat, rather than leaving the tap to silently do nothing.
  Future<void> handleNotificationTap(String peer) async {
    if (!connected) {
      final (name, server) = await savedSettings();
      if (server == null) return; // never connected on this device
      try {
        await connect(server, displayName: name ?? '');
      } catch (_) {
        return; // couldn't auto-connect — give up quietly
      }
    }
    pendingChatPeer = peer;
    notifyListeners();
  }

  /// Call whenever the app returns to the foreground. There is no push
  /// notification service, so a socket Android killed while the app was
  /// backgrounded (Doze / background network restrictions) stays dead
  /// until something notices and redials it — this is that something.
  ///
  /// Deliberately lighter than [connect]: identity/session/prekeys are
  /// already established and don't need touching again, so this only
  /// recreates whichever socket [RelayClient] reports as closed. Redialing
  /// the message socket is also what makes offline delivery actually
  /// reliable end to end — the server flushes each user's queued messages
  /// as soon as /ws/relay/{id} accepts a connection (see main.py), so
  /// reconnecting here is what triggers that flush.
  Future<void> ensureConnected() async {
    final relay = _relay;
    final uid = userId;
    if (relay == null || uid == null || !connected) return;

    final needsMessageReconnect = !relay.isMessageRelayConnected;
    final needsSignalingReconnect = !relay.isSignalingConnected;
    if (!needsMessageReconnect && !needsSignalingReconnect) return;

    final wsBase = serverUrl.replaceFirst('http', 'ws');
    if (needsMessageReconnect) {
      relay.connectMessageRelay(uid, wsBase, onMessage: _onIncoming);
    }
    if (needsSignalingReconnect) {
      relay.connectSignaling(uid, wsBase, onSignal: _callManager.handleSignal);
    }
    // CallManager only holds a reference to the RelayClient, not the
    // individual sockets, so it's already pointed at the right object —
    // but rebind unconditionally in case that ever changes.
    _callManager.bind(relay, serverUrl);
    notifyListeners();
  }

  /// Peer whose ChatScreen is currently open (null when none). Incoming
  /// messages from this peer are acknowledged as read immediately.
  String? _activeChatPeer;

  Future<void> _onIncoming(String from, String ciphertext) async {
    final db = _db;
    final signal = _signal;
    if (db == null || signal == null) return;
    try {
      final plaintext = await signal.decrypt(from, ciphertext);
      final payload = WirePayload.decode(plaintext);
      switch (payload.kind) {
        case WireKind.chat:
          db.addContact(from);
          db.saveMessage(from,
              outgoing: false, body: payload.text ?? '', msgId: payload.id);
          // Receipts are E2E-encrypted like everything else. Read implies
          // delivered on the sender side, so an open chat sends only read.
          if (payload.id != null) {
            if (_activeChatPeer == from) {
              await _sendReceipt(from, WirePayload.read([payload.id!]));
              db.markReadReceiptsSent([payload.id!]);
            } else {
              await _sendReceipt(from, WirePayload.delivered([payload.id!]));
            }
          }
        case WireKind.delivered:
          db.applyReceipt(payload.ids, MessageStatus.delivered);
        case WireKind.read:
          db.applyReceipt(payload.ids, MessageStatus.read);
      }
    } catch (e) {
      // Undecryptable frame — record the failure instead of crashing.
      db.addContact(from);
      db.saveMessage(from,
          outgoing: false, body: '[undecryptable message: $e]');
    }
    notifyListeners();
  }

  Future<void> _sendReceipt(String peer, WirePayload receipt) async {
    final signal = _signal;
    final relay = _relay;
    if (signal == null || relay == null) return;
    try {
      relay.sendMessage(peer, await signal.encrypt(peer, receipt.encode()));
    } catch (_) {
      // Receipt delivery is best-effort; never let it break message flow.
    }
  }

  /// ChatScreen lifecycle: while a chat is open, its incoming messages are
  /// acknowledged as read (including anything received while it was closed).
  Future<void> openChat(String peer) async {
    _activeChatPeer = peer;
    final db = _db;
    if (db == null) return;
    final pending = db.pendingReadReceiptIds(peer);
    if (pending.isNotEmpty) {
      await _sendReceipt(peer, WirePayload.read(pending));
      db.markReadReceiptsSent(pending);
    }
  }

  void closeChat(String peer) {
    if (_activeChatPeer == peer) _activeChatPeer = null;
  }

  List<String> get contacts => _db?.contacts() ?? const [];

  /// Local nickname for [peer], or null if none is set — the UI must
  /// never fall back to showing the raw id itself (see LocalDatabase.
  /// displayName's docstring: this is local-only, like message history).
  String? displayNameFor(String peer) => _db?.displayName(peer);

  List<ChatMessage> messagesWith(String peer) =>
      _db?.messages(peer) ?? const [];

  /// Incoming messages from [peer] we haven't yet acknowledged as read
  /// (i.e. arrived while their chat wasn't open) — used for the contacts
  /// list's unread badge.
  int unreadCount(String peer) => _db?.pendingReadReceiptIds(peer).length ?? 0;

  /// Adds (or updates) a contact. [displayName] is optional so the
  /// auto-add-on-incoming-message path (_onIncoming, below) can add a
  /// contact without naming them — see LocalDatabase.addContact for the
  /// exact never-clobber-an-existing-name semantics that makes that safe.
  void addContact(String peer, {String? displayName}) {
    final trimmed = displayName?.trim();
    _db?.addContact(peer, displayName: (trimmed == null || trimmed.isEmpty) ? null : trimmed);
    notifyListeners();
  }

  Future<void> sendMessage(String peer, String text) async {
    final signal = _signal;
    final relay = _relay;
    final db = _db;
    if (signal == null || relay == null || db == null) {
      throw StateError('Not connected');
    }
    final payload = WirePayload.chat(text);
    final envelope = await signal.encrypt(peer, payload.encode());
    relay.sendMessage(peer, envelope);
    db.saveMessage(peer, outgoing: true, body: text, msgId: payload.id);
    notifyListeners();
  }

  @override
  void dispose() {
    _relay?.dispose();
    _db?.close();
    super.dispose();
  }
}
