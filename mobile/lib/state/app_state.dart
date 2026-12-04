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
import '../media/media_service.dart';
import '../messaging/group_policy.dart';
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
      : _push = pushService ?? PushNotificationService() {
    // Feature C: CallManager has no reason to otherwise know about
    // LocalDatabase, so it takes this as a plain callback — see
    // call_manager.dart's isBlocked field. Safe to read _db before
    // connect() ever runs (just returns false, same as no blocks yet).
    _callManager.isBlocked = (peer) => _db?.isBlocked(peer) ?? false;
  }

  final SecureStore _secureStore;
  final CallManager _callManager;
  final PushNotificationService _push;

  // 'generated_id' (not the legacy 'app.user_id'): ids are minted by the
  // app, unguessable, and never chosen or edited by the user.
  static const _kGeneratedId = 'app.generated_id';
  static const _kDisplayName = 'app.display_name';
  static const _kServer = 'app.server_url';
  static const _kVoiceRetentionDays = 'app.voice_retention_days';

  /// Feature B: how long a voice message's local audio survives before
  /// the janitor (see _sweepExpiredVoiceMessages) deletes it. 0 means
  /// "never auto-delete". Default matches the spec's "auto-delete after
  /// 7 days (configurable)".
  int voiceRetentionDays = 7;

  LocalDatabase? _db;
  SignalService? _signal;
  RelayClient? _relay;
  MediaService? _media;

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
      relay.connectMessageRelay(user, wsBase, onMessage: _onIncoming, auth: signal.auth);
      relay.connectSignaling(user, wsBase,
          onSignal: _callManager.handleSignal, auth: signal.auth);
      _callManager.bind(relay, server);

      _db = db;
      _signal = signal;
      _relay = relay;
      _media = MediaService(server, auth: signal.auth);
      serverUrl = server;
      this.displayName = displayName.trim();
      await _secureStore.writeKey(_kDisplayName, this.displayName);
      await _secureStore.writeKey(_kServer, server);

      // Feature B: voice message auto-delete. Best-effort, local-only —
      // never blocks connect() on a slow/large history scan.
      final storedRetention = await _secureStore.readKey(_kVoiceRetentionDays);
      if (storedRetention != null) {
        voiceRetentionDays = int.tryParse(storedRetention) ?? voiceRetentionDays;
      }
      unawaited(_sweepExpiredVoiceMessages());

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

  /// Directory for locally-set profile/contact photos (Feature C) — never
  /// uploaded anywhere, just app-local files referenced by path from
  /// self_profile/contacts rows. Created on first use by callers (see
  /// ProfileScreen/ContactDetailScreen), not eagerly here.
  Future<String> profilePhotosDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return p.join(docs.path, 'profile_photos');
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
    _media = null;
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

    try {
      final dir = Directory(await profilePhotosDir());
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      debugPrint('AppState.resetEncryption: deleting profile photos failed: $e');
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
      Future<http.Response> post(Map<String, String> headers) => http.post(
            Uri.parse('$server/register_fcm_token'),
            headers: {'Content-Type': 'application/json', ...headers},
            body: jsonEncode({'user_id': userId, 'fcm_token': token}),
          );
      final resp = await (_signal?.auth.send(post) ?? post(const {}));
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

  /// v1.1: mirrors [handleNotificationTap]'s auto-connect-if-needed shape,
  /// but for an incoming-call push notification instead of a chat one.
  /// Once connected, connect()/ensureConnected() already (re)dials the
  /// signaling socket, which flushes any still-queued call offer (see
  /// main.py's call_signaling) straight into CallManager.handleSignal —
  /// exactly the same path a live call takes, no separate "open the call
  /// screen" navigation needed here (main.dart already swaps to
  /// IncomingCallScreen the moment CallManager's status changes). This
  /// only needs to (a) ensure a connection exists, and (b) for
  /// [autoAccept] (the notification's "Accept" action specifically, not
  /// a plain body tap), arm CallManager to answer the moment that offer
  /// actually arrives.
  Future<void> handleIncomingCallNotificationTap(String peer,
      {required bool autoAccept}) async {
    // Arm BEFORE connecting: connecting is what delivers the queued offer,
    // which can arrive before connect() returns.
    if (autoAccept) _callManager.armAutoAccept(peer);
    if (!connected) {
      final (name, server) = await savedSettings();
      if (server == null) return; // never connected on this device
      try {
        await connect(server, displayName: name ?? '');
      } catch (_) {
        return;
      }
    } else {
      unawaited(ensureConnected());
    }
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
      relay.connectMessageRelay(uid, wsBase, onMessage: _onIncoming, auth: _signal?.auth);
    }
    if (needsSignalingReconnect) {
      relay.connectSignaling(uid, wsBase,
          onSignal: _callManager.handleSignal, auth: _signal?.auth);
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
    final uid = userId;
    if (db == null || signal == null || uid == null) return;
    // Feature C blocking: the relay already forwarded this frame (it can't
    // enforce blocking — see the plan's "client-side only" decision), so
    // the only thing this device controls is never decrypting/showing/
    // acknowledging it. No receipt is sent either, so (as far as this
    // protocol can signal) the sender never learns they were blocked.
    // Applies uniformly whether [from] sent this 1:1 or as a group member
    // — blocking someone blocks them everywhere, not just in 1:1 chat.
    if (db.isBlocked(from)) return;

    // Feature D: group chat messages are encrypted with GroupCipher, not
    // SessionCipher, and carry their own envelope shape (see
    // SignalService.encryptGroup) — detect and route BEFORE attempting
    // the normal 1:1 decrypt() below, which doesn't understand that type.
    final groupId = signal.groupIdIfGroupMessage(ciphertext);
    if (groupId != null) {
      await _onIncomingGroupMessage(db, signal, groupId, from, ciphertext);
      return;
    }

    try {
      final plaintext = await signal.decrypt(from, ciphertext);
      final payload = WirePayload.decode(plaintext);
      switch (payload.kind) {
        case WireKind.chat:
          db.addContact(from);
          db.saveMessage(from,
              outgoing: false,
              body: payload.text ?? '',
              msgId: payload.id,
              replyToMsgId: payload.replyToId);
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
        case WireKind.deleted:
          // v1.1: the peer deleted (one of) their own message(s) -- tombstone
          // our copy too. Scoped to messages [from] sent us, so a peer can
          // never erase ours or another conversation's. No receipt/ack
          // needed, same as delivered/read.
          await _deleteCachedMedia(
              db.tombstoneMessages(payload.ids, peer: from, outgoing: false));
        case WireKind.media:
          db.addContact(from);
          db.saveMediaMessage(
            from,
            outgoing: false,
            body: _mediaPlaceholderBody(payload.mediaType, payload.fileName),
            msgId: payload.id,
            mediaId: payload.mediaId!,
            mediaType: payload.mediaType!,
            mediaKey: payload.keyB64!,
            mediaNonce: payload.nonceB64!,
            mediaFileName: payload.fileName,
            mediaDurationMs: payload.durationMs,
          );
          // Not downloaded eagerly — ChatScreen fetches on first display
          // (tap-to-expand/play) via ensureMediaDownloaded, same as the
          // plan's "don't eagerly download" decision.
          if (payload.id != null) {
            if (_activeChatPeer == from) {
              await _sendReceipt(from, WirePayload.read([payload.id!]));
              db.markReadReceiptsSent([payload.id!]);
            } else {
              await _sendReceipt(from, WirePayload.delivered([payload.id!]));
            }
          }
        // Feature D group control messages — all 1:1-encrypted (see
        // wire_payload.dart's factories), each updates local group state
        // and/or the Sender Key store. See the per-handler docstrings.
        case WireKind.groupInvite:
          await _handleGroupInvite(db, signal, uid, from, payload);
        case WireKind.groupKeyDistribution:
          await _handleGroupKeyDistribution(signal, from, payload);
        case WireKind.groupMemberAdded:
          await _handleGroupMemberAdded(db, signal, from, payload);
        case WireKind.groupMemberRemoved:
          await _handleGroupMemberRemoved(db, signal, uid, from, payload);
        case WireKind.groupRenamed:
          _handleGroupRenamed(db, from, payload);
        case WireKind.groupLeft:
          await _handleGroupLeft(db, signal, uid, from, payload);
        case WireKind.profileShare:
          await _handleProfileShare(db, from, payload);
      }
    } catch (e) {
      // Undecryptable frame — record the failure instead of crashing.
      db.addContact(from);
      db.saveMessage(from,
          outgoing: false, body: '[undecryptable message: $e]');
    }
    notifyListeners();
  }

  /// Feature D: an already-detected group chat message (see
  /// [SignalService.groupIdIfGroupMessage]). Only ever carries
  /// [WireKind.chat] inside — group control messages never ride
  /// GroupCipher, see wire_payload.dart's docstring — so anything else
  /// found here is ignored rather than acted on.
  Future<void> _onIncomingGroupMessage(LocalDatabase db, SignalService signal,
      String groupId, String from, String ciphertext) async {
    // Unknown group, or a sender who isn't (or is no longer) in it.
    if (!isGroupMember(db, groupId, from)) return;
    try {
      final plaintext = await signal.decryptGroup(groupId, from, ciphertext);
      final payload = WirePayload.decode(plaintext);
      if (payload.kind != WireKind.chat) return;
      db.saveMessage(groupId,
          outgoing: false,
          body: payload.text ?? '',
          msgId: payload.id,
          senderId: from,
          replyToMsgId: payload.replyToId);
      // No delivered/read receipts for group messages (deliberate v1
      // scope decision — per-member receipt tracking in a group is a
      // real UI+data-model expansion, not just wiring up what 1:1 already
      // has). Still keeps the local unread badge accurate: marking
      // read-receipt-sent locally (no wire send) when the group chat is
      // the active one open on screen, same trigger 1:1 uses.
      if (payload.id != null && _activeChatPeer == groupId) {
        db.markReadReceiptsSent([payload.id!]);
      }
    } catch (e) {
      db.saveMessage(groupId,
          outgoing: false, body: '[undecryptable group message: $e]', senderId: from);
    }
    notifyListeners();
  }

  /// Admin → new member (or me, on group creation/being added): install
  /// the roster, process the admin's sender key, and — critically — send
  /// MY OWN sender key to every other member so they can decrypt what I
  /// send. Trust note: Signal Protocol guarantees this really came from
  /// [from], not that [from] is honestly claiming to be the admin — same
  /// trust model as everything else in this app (no server-side
  /// authorization exists at all, see main.py's module docstring).
  Future<void> _handleGroupInvite(LocalDatabase db, SignalService signal,
      String uid, String from, WirePayload payload) async {
    final groupId = payload.groupId;
    final keyDist = payload.groupKeyDistB64;
    if (groupId == null || keyDist == null) return;
    if (!mayApplyGroupInvite(db, from: from, selfId: uid, invite: payload)) return;
    db.createGroup(groupId,
        name: payload.groupName ?? '', adminId: from,
        memberIds: payload.memberIds);
    for (final member in payload.memberIds) {
      db.addContact(member);
    }
    await signal.processGroupKeyDistribution(groupId, from, keyDist);

    final myDist = await signal.createGroupSenderKey(groupId);
    for (final member in payload.memberIds.where((m) => m != uid)) {
      await _send1to1Control(
          member, WirePayload.groupKeyDistribution(groupId: groupId, groupKeyDistB64: myDist));
    }
  }

  Future<void> _handleGroupKeyDistribution(
      SignalService signal, String from, WirePayload payload) async {
    final groupId = payload.groupId;
    final keyDist = payload.groupKeyDistB64;
    if (groupId == null || keyDist == null) return;
    await signal.processGroupKeyDistribution(groupId, from, keyDist);
  }

  /// Admin → existing member: someone new joined. Adds them locally and
  /// sends them MY sender key directly (Sender Keys are per-sender — the
  /// admin's own invite only covers the admin's key, not mine).
  Future<void> _handleGroupMemberAdded(
      LocalDatabase db, SignalService signal, String from, WirePayload payload) async {
    final groupId = payload.groupId;
    final memberId = payload.memberId;
    if (groupId == null || memberId == null) return;
    final info = db.group(groupId);
    if (info == null || info.adminId != from) return; // only the admin can add members
    db.addGroupMember(groupId, memberId);
    db.addContact(memberId);
    final myDist = await signal.createGroupSenderKey(groupId);
    await _send1to1Control(
        memberId, WirePayload.groupKeyDistribution(groupId: groupId, groupKeyDistB64: myDist));
  }

  /// Admin → remaining member: someone was removed. If it was ME, the
  /// group is gone from this device entirely. Otherwise, drop them from
  /// the roster and rotate MY sender key (forward secrecy — see
  /// SignalService.rotateGroupSenderKey's docstring) so they can't
  /// decrypt anything I send from now on, even though they still have my
  /// old key.
  Future<void> _handleGroupMemberRemoved(LocalDatabase db, SignalService signal,
      String uid, String from, WirePayload payload) async {
    final groupId = payload.groupId;
    final memberId = payload.memberId;
    if (groupId == null || memberId == null) return;
    final info = db.group(groupId);
    if (info == null || info.adminId != from) return; // only the admin can remove members
    if (memberId == uid) {
      db.deleteGroup(groupId);
      return;
    }
    db.removeGroupMember(groupId, memberId);
    await _rotateAndRedistributeGroupKey(db, signal, uid, groupId);
  }

  void _handleGroupRenamed(LocalDatabase db, String from, WirePayload payload) {
    final groupId = payload.groupId;
    if (groupId == null) return;
    final info = db.group(groupId);
    if (info == null || info.adminId != from) return; // only the admin can rename
    db.renameGroup(groupId, payload.groupName ?? info.name);
  }

  /// A member telling everyone else they're leaving (self-initiated, no
  /// admin check needed — anyone can leave on their own). Same forward-
  /// secrecy rotation as an admin-driven removal.
  Future<void> _handleGroupLeft(LocalDatabase db, SignalService signal,
      String uid, String from, WirePayload payload) async {
    final groupId = payload.groupId;
    if (groupId == null || !isGroupMember(db, groupId, from)) return;
    db.removeGroupMember(groupId, from);
    await _rotateAndRedistributeGroupKey(db, signal, uid, groupId);
  }

  /// Profile sharing: [from] sent us their profile (see
  /// AppState._shareProfileWith / WirePayload.profileShare). Downloads
  /// and decrypts the photo if one was included (same MediaService
  /// pipeline as any other Feature B attachment — the server never sees
  /// the decrypted bytes) and stores it all as [from]'s self-reported
  /// profile, kept separate from our own local nickname/note for them.
  Future<void> _handleProfileShare(LocalDatabase db, String from, WirePayload payload) async {
    String? photoPath;
    final mediaId = payload.mediaId;
    final keyB64 = payload.keyB64;
    final nonceB64 = payload.nonceB64;
    final media = _media;
    if (mediaId != null && keyB64 != null && nonceB64 != null && media != null) {
      try {
        photoPath = await media.downloadAndDecrypt(
          mediaId: mediaId,
          keyB64: keyB64,
          nonceB64: nonceB64,
          fileName: 'profile_$from.jpg',
        );
      } catch (e) {
        debugPrint('AppState._handleProfileShare: photo download failed for $from: $e');
        // Still store name/bio even if the photo download failed.
      }
    }
    db.setTheirProfile(from,
        displayName: payload.profileDisplayName, bio: payload.profileBio, photoPath: photoPath);
  }

  Future<void> _rotateAndRedistributeGroupKey(
      LocalDatabase db, SignalService signal, String uid, String groupId) async {
    await signal.rotateGroupSenderKey(groupId);
    final newDist = await signal.createGroupSenderKey(groupId);
    for (final member in db.groupMembers(groupId).where((m) => m != uid)) {
      await _send1to1Control(
          member, WirePayload.groupKeyDistribution(groupId: groupId, groupKeyDistB64: newDist));
    }
  }

  /// 1:1-encrypted send for a control-plane payload — group control
  /// messages (see wire_payload.dart's group factories' docstrings for
  /// why those never use group crypto) and profile shares alike. Best-
  /// effort like [_sendReceipt]: a failed send (e.g. the peer's prekey
  /// bundle is gone) shouldn't break the caller's own state update,
  /// which has already happened locally by the time this is called.
  Future<void> _send1to1Control(String peer, WirePayload payload) async {
    final signal = _signal;
    final relay = _relay;
    if (signal == null || relay == null) return;
    try {
      relay.sendMessage(peer, await signal.encrypt(peer, payload.encode()));
    } catch (e) {
      debugPrint('AppState: group control send to $peer failed: $e');
    }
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

  /// ChatScreen/GroupChatScreen lifecycle: while a chat is open, its
  /// incoming messages are acknowledged as read (including anything
  /// received while it was closed). Groups (Feature D) never send an
  /// actual read receipt (deliberate v1 scope decision — see
  /// _onIncomingGroupMessage) — [peer] being a group just means the
  /// local unread badge still clears, without a wire message.
  Future<void> openChat(String peer) async {
    _activeChatPeer = peer;
    final db = _db;
    if (db == null) return;
    final pending = db.pendingReadReceiptIds(peer);
    if (pending.isEmpty) return;
    if (db.isGroup(peer)) {
      db.markReadReceiptsSent(pending);
    } else {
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
  ///
  /// Profile sharing: explicitly naming a contact (adding them, or later
  /// renaming them from ContactDetailScreen) is the trigger point for
  /// sending them your own profile — see [_shareProfileWith]. The silent
  /// auto-add path above (displayName: null) does NOT trigger a share;
  /// only an explicit, non-empty name does, since that's the point where
  /// you've actually identified this as someone you're engaging with.
  void addContact(String peer, {String? displayName}) {
    final trimmed = displayName?.trim();
    final named = trimmed != null && trimmed.isNotEmpty;
    _db?.addContact(peer, displayName: named ? trimmed : null);
    notifyListeners();
    if (named) unawaited(_shareProfileWith(peer));
  }

  // --- Feature C: profile, contact annotations, blocking ------------------

  String? contactPhotoPath(String peer) => _db?.contactPhotoPath(peer);
  String? contactNote(String peer) => _db?.contactNote(peer);

  void setContactAnnotations(String peer, {String? photoPath, String? note}) {
    _db?.setContactAnnotations(peer, photoPath: photoPath, note: note);
    notifyListeners();
  }

  bool isBlocked(String peer) => _db?.isBlocked(peer) ?? false;

  void setBlocked(String peer, bool blocked) {
    _db?.setBlocked(peer, blocked);
    notifyListeners();
  }

  List<String> get blockedContacts => _db?.blockedContacts() ?? const [];

  SelfProfile get selfProfile => _db?.selfProfile() ?? const SelfProfile();

  /// The contact's OWN self-reported profile (Profile sharing) — see
  /// LocalDatabase.theirProfile. Distinct from [contactPhotoPath]/
  /// [contactNote] above, which are your own private annotations.
  TheirProfile theirProfile(String peer) => _db?.theirProfile(peer) ?? const TheirProfile();

  /// Re-broadcasts your profile to every existing contact whenever you
  /// edit it — otherwise a contact added/named before you ever filled in
  /// your profile would be stuck with a stale (or blank) view of you
  /// forever. Also pushes to the backend's /profile/{userId} (see
  /// [_pushProfileToBackend]) so a contact who hasn't exchanged a 1:1
  /// session with you yet — or was offline when the P2P share went out —
  /// can still fetch it on demand.
  void setSelfProfile({String? displayName, String? photoPath, String? bio}) {
    _db?.setSelfProfile(displayName: displayName, photoPath: photoPath, bio: bio);
    notifyListeners();
    final contacts = _db?.contacts() ?? const [];
    for (final peer in contacts) {
      unawaited(_shareProfileWith(peer));
    }
    unawaited(_pushProfileToBackend());
  }

  /// PUTs your current profile to the backend — see main.py's
  /// UserProfile/update_profile docstrings for the (deliberate, flagged)
  /// access-control tradeoffs of this endpoint. One upload/PUT covers
  /// every contact at once, unlike [_shareProfileWith]'s per-peer
  /// re-encryption — the backend just stores one copy. Best-effort, same
  /// as every other network side-effect in this class.
  Future<void> _pushProfileToBackend() async {
    final db = _db;
    final media = _media;
    final uid = userId;
    final server = connected ? serverUrl : null;
    if (db == null || media == null || uid == null || server == null) return;

    final profile = db.selfProfile();
    String? photoMediaId;
    String? photoKeyB64;
    String? photoNonceB64;
    final photoPath = profile.photoPath;
    if (photoPath != null) {
      try {
        final bytes = await File(photoPath).readAsBytes();
        final uploaded = await media.encryptAndUpload(
          bytes: bytes,
          senderId: uid,
          recipientId: uid, // no single recipient for a backend-hosted profile photo
          mediaType: 'profile_photo',
          fileName: p.basename(photoPath),
        );
        photoMediaId = uploaded.mediaId;
        photoKeyB64 = uploaded.keyB64;
        photoNonceB64 = uploaded.nonceB64;
      } catch (e) {
        debugPrint('AppState._pushProfileToBackend: photo upload failed: $e');
        // Still push name/bio even if the photo upload failed.
      }
    }

    try {
      Future<http.Response> put(Map<String, String> headers) => http.put(
        Uri.parse('$server/profile/$uid'),
        headers: {'Content-Type': 'application/json', ...headers},
        body: jsonEncode({
          'display_name': profile.displayName,
          'bio_status': profile.bio,
          'photo_media_id': photoMediaId,
          'photo_key': photoKeyB64,
          'photo_nonce': photoNonceB64,
        }),
      );
      final resp = await (_signal?.auth.send(put) ?? put(const {}));
      debugPrint('AppState._pushProfileToBackend: PUT /profile/$uid -> '
          'HTTP ${resp.statusCode}');
    } catch (e) {
      debugPrint('AppState._pushProfileToBackend: request failed: $e');
    }
  }

  /// Fetches [peer]'s profile from the backend (main.py's GET
  /// /profile/{user_id}) and merges it into the same local cache
  /// [_shareProfileWith]'s P2P path already populates — see
  /// LocalDatabase.setTheirProfile — so ContactDetailScreen doesn't need
  /// to know or care which of the two mechanisms actually delivered the
  /// data. Called when a contact's detail screen opens. Best-effort: any
  /// failure just leaves whatever was already cached locally (from a
  /// prior P2P share or fetch) in place.
  Future<void> fetchContactProfile(String peer) async {
    final db = _db;
    final media = _media;
    if (db == null || !connected) return;
    try {
      final resp = await http
          .get(Uri.parse('$serverUrl/profile/$peer'))
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;

      String? photoPath;
      final photoUrl = data['profile_photo_url'] as String?;
      final keyB64 = data['photo_key'] as String?;
      final nonceB64 = data['photo_nonce'] as String?;
      if (photoUrl != null && keyB64 != null && nonceB64 != null && media != null) {
        // profile_photo_url is "/media/{id}" — media_id is everything
        // after the last slash, same shape MediaService already expects.
        final mediaId = photoUrl.split('/').last;
        try {
          photoPath = await media.downloadAndDecrypt(
            mediaId: mediaId, keyB64: keyB64, nonceB64: nonceB64, fileName: 'profile_$peer.jpg');
        } catch (e) {
          debugPrint('AppState.fetchContactProfile: photo download failed for $peer: $e');
        }
      }

      db.setTheirProfile(peer,
          displayName: data['display_name'] as String?,
          bio: data['bio_status'] as String?,
          photoPath: photoPath ?? db.theirProfile(peer).photoPath);
      notifyListeners();
    } catch (e) {
      debugPrint('AppState.fetchContactProfile: request failed for $peer: $e');
    }
  }

  /// Sends your current self-profile to [peer] over the existing 1:1
  /// Signal-encrypted channel — see WirePayload.profileShare's docstring
  /// for why this is peer-to-peer (no server storage, no public lookup
  /// endpoint: the server sees only more opaque ciphertext). Best-effort,
  /// like every other control-plane send in this class — a failure here
  /// never surfaces as an error to whatever UI action triggered it.
  Future<void> _shareProfileWith(String peer) async {
    final db = _db;
    final signal = _signal;
    final media = _media;
    final uid = userId;
    if (db == null || signal == null || uid == null) return;
    if (db.isBlocked(peer)) return;

    final profile = db.selfProfile();
    String? photoMediaId;
    String? photoKeyB64;
    String? photoNonceB64;
    final photoPath = profile.photoPath;
    if (photoPath != null && media != null) {
      try {
        final bytes = await File(photoPath).readAsBytes();
        final uploaded = await media.encryptAndUpload(
          bytes: bytes,
          senderId: uid,
          recipientId: peer,
          mediaType: 'image',
          fileName: p.basename(photoPath),
        );
        photoMediaId = uploaded.mediaId;
        photoKeyB64 = uploaded.keyB64;
        photoNonceB64 = uploaded.nonceB64;
      } catch (e) {
        debugPrint('AppState._shareProfileWith: photo upload failed for $peer: $e');
        // Still share name/bio even if the photo upload failed.
      }
    }

    await _send1to1Control(
      peer,
      WirePayload.profileShare(
        displayName: profile.displayName,
        bio: profile.bio,
        photoMediaId: photoMediaId,
        photoKeyB64: photoKeyB64,
        photoNonceB64: photoNonceB64,
      ),
    );
  }

  /// [replyToId] (v1.1): msg_id of the message being replied to/quoted —
  /// see WirePayload.chat's docstring.
  Future<void> sendMessage(String peer, String text, {String? replyToId}) async {
    final signal = _signal;
    final relay = _relay;
    final db = _db;
    if (signal == null || relay == null || db == null) {
      throw StateError('Not connected');
    }
    if (db.isBlocked(peer)) {
      throw StateError('Cannot message a blocked contact — unblock them first');
    }
    final payload = WirePayload.chat(text, replyToId: replyToId);
    final envelope = await signal.encrypt(peer, payload.encode());
    relay.sendMessage(peer, envelope);
    db.saveMessage(peer,
        outgoing: true, body: text, msgId: payload.id, replyToMsgId: replyToId);
    notifyListeners();
  }

  /// Best-effort removal of decrypted attachment copies belonging to
  /// messages that were just tombstoned.
  Future<void> _deleteCachedMedia(List<String> paths) async {
    for (final path in paths) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (e) {
        debugPrint('AppState: failed to remove cached media file: $e');
      }
    }
  }

  /// v1.1: deletes [message] for both sides ("delete for everyone") —
  /// only ever your own outgoing messages, enforced here rather than
  /// just left to the UI to not offer the option, so a buggy/modified
  /// caller can't silently tombstone someone else's message. Tombstones
  /// the LOCAL row immediately (never blocked on the peer notification
  /// succeeding — same fire-and-forget shape [sendMessage] has for its
  /// own relay.sendMessage call) and removes any cached local media file
  /// so a stale decrypted file isn't left behind once the row no longer
  /// references it.
  Future<void> deleteMessage(String peer, ChatMessage message) async {
    final signal = _signal;
    final relay = _relay;
    final db = _db;
    if (signal == null || relay == null || db == null) {
      throw StateError('Not connected');
    }
    if (!message.outgoing) {
      throw StateError('Can only delete your own messages');
    }
    final msgId = message.msgId;
    if (msgId == null) {
      throw StateError('This message cannot be deleted');
    }
    final paths = db.tombstoneMessages([msgId], peer: peer, outgoing: true);
    notifyListeners();
    await _deleteCachedMedia(paths);
    try {
      final envelope = await signal.encrypt(peer, WirePayload.deleted([msgId]).encode());
      relay.sendMessage(peer, envelope);
    } catch (e) {
      debugPrint('AppState.deleteMessage: failed to notify $peer for $msgId: $e');
      // Local delete already happened and already notified listeners
      // above -- the peer just won't find out this time. Not retried,
      // same best-effort shape as sendMessage's fire-and-forget relay
      // send.
    }
  }

  // --- Feature D: group messaging ------------------------------------------

  List<GroupInfo> get groups => _db?.groups() ?? const [];
  GroupInfo? groupInfo(String groupId) => _db?.group(groupId);
  List<String> groupMembers(String groupId) => _db?.groupMembers(groupId) ?? const [];
  bool isGroup(String id) => _db?.isGroup(id) ?? false;
  bool isGroupAdmin(String groupId) => _db?.group(groupId)?.adminId == userId;

  /// Creates a group locally, generates my own sender key, and invites
  /// every member via 1:1-encrypted [WirePayload.groupInvite] — see that
  /// factory's docstring for what a recipient does with it. Returns the
  /// new group's id.
  Future<String> createGroup(String name, List<String> memberIds) async {
    final db = _db;
    final signal = _signal;
    final uid = userId;
    if (db == null || signal == null || uid == null) {
      throw StateError('Not connected');
    }
    final groupId = generateGroupId();
    final allMembers = [uid, ...memberIds];
    db.createGroup(groupId, name: name, adminId: uid, memberIds: allMembers);
    final myDist = await signal.createGroupSenderKey(groupId);
    for (final member in memberIds) {
      await _send1to1Control(
          member,
          WirePayload.groupInvite(
            groupId: groupId,
            groupName: name,
            memberIds: allMembers,
            adminId: uid,
            groupKeyDistB64: myDist,
          ));
    }
    notifyListeners();
    return groupId;
  }

  /// Admin-only (enforced here, not just in the UI — see the plan's
  /// "client-side only" note: there's no server to enforce this either,
  /// so this check is best-effort against a well-behaved app, not a
  /// security boundary against a modified client). Tells existing
  /// members about the new one (they respond with their own key
  /// directly — see _handleGroupMemberAdded) and invites the new member
  /// with the current full roster + my key.
  Future<void> addGroupMember(String groupId, String memberId) async {
    final db = _db;
    final signal = _signal;
    final uid = userId;
    if (db == null || signal == null || uid == null) {
      throw StateError('Not connected');
    }
    final info = db.group(groupId);
    if (info == null || info.adminId != uid) {
      throw StateError('Only the group admin can add members');
    }
    db.addGroupMember(groupId, memberId);
    db.addContact(memberId);
    for (final member in db.groupMembers(groupId).where((m) => m != uid && m != memberId)) {
      await _send1to1Control(
          member, WirePayload.groupMemberAdded(groupId: groupId, memberId: memberId));
    }
    final myDist = await signal.createGroupSenderKey(groupId);
    await _send1to1Control(
        memberId,
        WirePayload.groupInvite(
          groupId: groupId,
          groupName: info.name,
          memberIds: db.groupMembers(groupId),
          adminId: uid,
          groupKeyDistB64: myDist,
        ));
    notifyListeners();
  }

  /// Admin-only. Notifies the removed member too (so their UI reflects
  /// it — same reasoning real apps have for telling someone they were
  /// removed), then rotates my sender key for forward secrecy — see
  /// SignalService.rotateGroupSenderKey.
  Future<void> removeGroupMember(String groupId, String memberId) async {
    final db = _db;
    final signal = _signal;
    final uid = userId;
    if (db == null || signal == null || uid == null) {
      throw StateError('Not connected');
    }
    final info = db.group(groupId);
    if (info == null || info.adminId != uid) {
      throw StateError('Only the group admin can remove members');
    }
    db.removeGroupMember(groupId, memberId);
    for (final peer in [...db.groupMembers(groupId).where((m) => m != uid), memberId]) {
      await _send1to1Control(
          peer, WirePayload.groupMemberRemoved(groupId: groupId, memberId: memberId));
    }
    await _rotateAndRedistributeGroupKey(db, signal, uid, groupId);
    notifyListeners();
  }

  Future<void> renameGroup(String groupId, String name) async {
    final db = _db;
    final uid = userId;
    if (db == null || uid == null) throw StateError('Not connected');
    final info = db.group(groupId);
    if (info == null || info.adminId != uid) {
      throw StateError('Only the group admin can rename the group');
    }
    db.renameGroup(groupId, name);
    for (final member in db.groupMembers(groupId).where((m) => m != uid)) {
      await _send1to1Control(member, WirePayload.groupRenamed(groupId: groupId, groupName: name));
    }
    notifyListeners();
  }

  /// Local-only, exactly like a contact photo (see setContactAnnotations)
  /// — never transmitted to other members. Spec: "optional group avatar
  /// (like contact photos)".
  void setGroupPhoto(String groupId, String? photoPath) {
    _db?.setGroupPhoto(groupId, photoPath);
    notifyListeners();
  }

  /// Tells every other member I'm leaving (they rotate their own sender
  /// key in response — see _handleGroupLeft), then drops the group
  /// locally. Works even if I'm the admin — the spec has no explicit
  /// admin-succession requirement, so an admin-less group after the
  /// admin leaves is a known, accepted gap, not silently patched over
  /// with an unrequested promotion mechanism.
  Future<void> leaveGroup(String groupId) async {
    final db = _db;
    final uid = userId;
    if (db == null || uid == null) throw StateError('Not connected');
    for (final member in db.groupMembers(groupId).where((m) => m != uid)) {
      await _send1to1Control(member, WirePayload.groupLeft(groupId: groupId));
    }
    db.deleteGroup(groupId);
    notifyListeners();
  }

  /// Encrypts once with my group sender key and fans out the SAME
  /// ciphertext to every other member individually — the relay has no
  /// multicast concept (see main.py). Blocked members are skipped
  /// outright: I don't deliver my messages to someone I've blocked, same
  /// spirit as them not being able to reach me (Feature C).
  Future<void> sendGroupMessage(String groupId, String text) async {
    final db = _db;
    final signal = _signal;
    final relay = _relay;
    final uid = userId;
    if (db == null || signal == null || relay == null || uid == null) {
      throw StateError('Not connected');
    }
    final recipients =
        db.groupMembers(groupId).where((m) => m != uid && !db.isBlocked(m)).toList();
    final payload = WirePayload.chat(text);
    final envelope = await signal.encryptGroup(groupId, payload.encode());
    for (final member in recipients) {
      relay.sendMessage(member, envelope, groupId: groupId);
    }
    db.saveMessage(groupId, outgoing: true, body: text, msgId: payload.id);
    notifyListeners();
  }

  /// Feature B: encrypts+uploads [bytes] (see MediaService) then sends the
  /// resulting key/nonce/metadata over the same Signal-encrypted channel
  /// as a normal chat message — see wire_payload.dart's WirePayload.media
  /// docstring for why attachments work this way instead of going through
  /// the Double Ratchet directly. [mediaType] is one of 'image'/'voice'/
  /// 'file' (matches the backend's _ALLOWED_MEDIA_TYPES).
  Future<void> sendMedia(
    String peer,
    Uint8List bytes, {
    required String mediaType,
    required String fileName,
    required String mimeType,
    int? durationMs,
  }) async {
    final signal = _signal;
    final relay = _relay;
    final db = _db;
    final media = _media;
    final uid = userId;
    if (signal == null || relay == null || db == null || media == null || uid == null) {
      throw StateError('Not connected');
    }
    if (db.isBlocked(peer)) {
      throw StateError('Cannot message a blocked contact — unblock them first');
    }

    final uploaded = await media.encryptAndUpload(
      bytes: bytes,
      senderId: uid,
      recipientId: peer,
      mediaType: mediaType,
      fileName: fileName,
    );
    final payload = WirePayload.media(
      mediaId: uploaded.mediaId,
      mediaType: mediaType,
      fileName: fileName,
      mimeType: mimeType,
      keyB64: uploaded.keyB64,
      nonceB64: uploaded.nonceB64,
      sizeBytes: bytes.length,
      durationMs: durationMs,
    );
    final envelope = await signal.encrypt(peer, payload.encode());
    relay.sendMessage(peer, envelope);

    // Cache the plaintext locally too (we already have the bytes — no
    // need to round-trip through our own upload to "download" them back)
    // so the outgoing bubble can render immediately.
    final cacheDirPath = p.join((await getTemporaryDirectory()).path, 'media_cache');
    final cacheDir = Directory(cacheDirPath);
    if (!await cacheDir.exists()) await cacheDir.create(recursive: true);
    final localPath = p.join(cacheDirPath, '${uploaded.mediaId}${p.extension(fileName)}');
    await File(localPath).writeAsBytes(bytes);

    db.saveMediaMessage(
      peer,
      outgoing: true,
      body: _mediaPlaceholderBody(mediaType, fileName),
      msgId: payload.id,
      mediaId: uploaded.mediaId,
      mediaType: mediaType,
      mediaKey: uploaded.keyB64,
      mediaNonce: uploaded.nonceB64,
      mediaFileName: fileName,
      mediaDurationMs: durationMs,
      mediaLocalPath: localPath,
    );
    notifyListeners();
  }

  /// Downloads+decrypts [message]'s attachment on first display (see
  /// ChatScreen) and caches the local path back into its row so later
  /// opens don't re-fetch it. No-ops (returns the existing path) if
  /// already cached. Rethrows [MediaServiceException] on failure — the UI
  /// shows that as a retry-able error rather than a permanent state.
  Future<String> ensureMediaDownloaded(ChatMessage message) async {
    final cached = message.mediaLocalPath;
    if (cached != null && await File(cached).exists()) return cached;
    final media = _media;
    if (media == null) throw StateError('Not connected');
    final path = await media.downloadAndDecrypt(
      mediaId: message.mediaId!,
      keyB64: message.mediaKey!,
      nonceB64: message.mediaNonce!,
      fileName: message.mediaFileName ?? message.mediaId!,
    );
    _db?.setMediaLocalPath(message.mediaId!, path);
    notifyListeners();
    return path;
  }

  /// Persists the auto-delete window (Settings UI) and immediately
  /// re-sweeps — shortening the window should take effect right away,
  /// not just for future messages.
  Future<void> setVoiceRetentionDays(int days) async {
    voiceRetentionDays = days;
    await _secureStore.writeKey(_kVoiceRetentionDays, days.toString());
    notifyListeners();
    unawaited(_sweepExpiredVoiceMessages());
  }

  /// Feature B janitor: deletes local audio for voice messages older than
  /// [voiceRetentionDays] (0 = disabled — spec: "auto-delete after 7
  /// days (configurable)"). Local-only, no server round-trip — the
  /// server-side 30-day media TTL (main.py's MEDIA_DIR sweep) is a
  /// separate, unrelated cleanup of the uploaded ciphertext, not this
  /// device's decrypted cache. Best-effort: a failure deleting one file
  /// doesn't stop the rest from being processed.
  Future<void> _sweepExpiredVoiceMessages() async {
    final db = _db;
    if (db == null || voiceRetentionDays <= 0) return;
    final cutoff = DateTime.now().subtract(Duration(days: voiceRetentionDays));
    for (final (rowId, ts, localPath) in db.voiceMessagesWithLocalAudio()) {
      if (ts.isAfter(cutoff)) continue;
      try {
        final f = File(localPath);
        if (await f.exists()) await f.delete();
      } catch (e) {
        debugPrint('AppState._sweepExpiredVoiceMessages: delete failed for $localPath: $e');
      }
      db.markMediaExpired(rowId);
    }
    notifyListeners();
  }

  static String _mediaPlaceholderBody(String? mediaType, String? fileName) => switch (mediaType) {
        'image' => '📷 Photo',
        'voice' => '🎤 Voice message',
        'file' => '📎 ${fileName ?? 'File'}',
        _ => '📎 Attachment',
      };

  @override
  void dispose() {
    _relay?.dispose();
    _db?.close();
    super.dispose();
  }
}
