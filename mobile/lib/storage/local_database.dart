import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:sqlite3/sqlite3.dart';

import 'protocol_storage.dart';

/// SQLCipher-encrypted local store (sqlite3 built with `source: sqlcipher`
/// via the pubspec `hooks:` section). Holds Signal Protocol state, message
/// history, and contacts. The passphrase comes from SecureStore
/// (Keychain/Keystore) — see SecureStore.getOrCreateDbPassphrase().
///
/// Everything in here is encrypted at rest; the identity PRIVATE key still
/// lives only in the Keychain, not in this database.
class LocalDatabase implements ProtocolStorage {
  LocalDatabase._(this._db);

  final Database _db;

  /// Opens (creating if needed) the database at [path], keyed with
  /// [hexKey] — a 32-byte key as hex, applied via SQLCipher's raw-key
  /// PRAGMA form so no passphrase-derivation or quoting issues apply.
  ///
  /// Note for whoever's chasing a javax.crypto.BadPaddingException here:
  /// this factory's crypto is native SQLCipher (OpenSSL, via sqlite3's C
  /// extension), not the javax.crypto Java API at all — a wrong/corrupt
  /// key on this path fails as a SqliteException ("file is not a
  /// database" or similar), never that Java exception class. See
  /// SecureStore's docstring for where a real BadPaddingException
  /// actually originates (flutter_secure_storage's Android layer).
  factory LocalDatabase.open(String path, String hexKey) {
    debugPrint('LocalDatabase: opening db at $path (key: ${hexKey.length} hex chars)');
    late final Database db;
    try {
      db = sqlite3.open(path);
      db.execute('PRAGMA key = "x\'$hexKey\'"');
      // Fails here (not later) if the key is wrong or the file is corrupt.
      db.select('SELECT count(*) FROM sqlite_master');
      debugPrint('LocalDatabase: opened + key verified successfully');
    } catch (e, st) {
      debugPrint('LocalDatabase: open/key-verify FAILED: $e\n$st');
      rethrow;
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS sessions (
        name TEXT NOT NULL, device_id INTEGER NOT NULL, record BLOB NOT NULL,
        PRIMARY KEY (name, device_id));
      CREATE TABLE IF NOT EXISTS prekeys (
        id INTEGER PRIMARY KEY, record BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS signed_prekeys (
        id INTEGER PRIMARY KEY, record BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS identities (
        name TEXT NOT NULL, device_id INTEGER NOT NULL, identity BLOB NOT NULL,
        PRIMARY KEY (name, device_id));
      CREATE TABLE IF NOT EXISTS contacts (
        user_id TEXT PRIMARY KEY,
        display_name TEXT);
      CREATE TABLE IF NOT EXISTS messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        peer TEXT NOT NULL,
        outgoing INTEGER NOT NULL,
        body TEXT NOT NULL,
        ts INTEGER NOT NULL,
        msg_id TEXT,
        status INTEGER NOT NULL DEFAULT 0,
        read_receipt_sent INTEGER NOT NULL DEFAULT 0);
      CREATE INDEX IF NOT EXISTS idx_messages_peer ON messages (peer, id);
      CREATE TABLE IF NOT EXISTS self_profile (
        id INTEGER PRIMARY KEY CHECK (id = 0),
        display_name TEXT,
        photo_path TEXT,
        bio TEXT);
      CREATE TABLE IF NOT EXISTS sender_keys (
        key TEXT PRIMARY KEY, record BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS groups (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        admin_id TEXT NOT NULL,
        photo_path TEXT,
        created_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS group_members (
        group_id TEXT NOT NULL,
        user_id TEXT NOT NULL,
        PRIMARY KEY (group_id, user_id));
    ''');
    _migrate(db);
    return LocalDatabase._(db);
  }

  /// Adds columns to databases created before they existed. (ADD COLUMN
  /// throws if the column is already there — ignore.)
  static void _migrate(Database db) {
    for (final ddl in [
      'ALTER TABLE messages ADD COLUMN msg_id TEXT',
      'ALTER TABLE messages ADD COLUMN status INTEGER NOT NULL DEFAULT 0',
      'ALTER TABLE messages ADD COLUMN read_receipt_sent INTEGER NOT NULL DEFAULT 0',
      'ALTER TABLE contacts ADD COLUMN display_name TEXT',
      // Feature C: local-only per-contact annotations (never transmitted —
      // see ContactDetailScreen's docstring) and the block list.
      'ALTER TABLE contacts ADD COLUMN photo_path TEXT',
      'ALTER TABLE contacts ADD COLUMN note TEXT',
      'ALTER TABLE contacts ADD COLUMN is_blocked INTEGER NOT NULL DEFAULT 0',
      // Feature B: media attachment metadata on a message row. NULL for
      // ordinary text messages — see MediaService/AppState.sendMedia.
      'ALTER TABLE messages ADD COLUMN media_id TEXT',
      'ALTER TABLE messages ADD COLUMN media_type TEXT',
      'ALTER TABLE messages ADD COLUMN media_key TEXT',
      'ALTER TABLE messages ADD COLUMN media_nonce TEXT',
      'ALTER TABLE messages ADD COLUMN media_file_name TEXT',
      'ALTER TABLE messages ADD COLUMN media_duration_ms INTEGER',
      'ALTER TABLE messages ADD COLUMN media_local_path TEXT',
      'ALTER TABLE messages ADD COLUMN media_expired INTEGER NOT NULL DEFAULT 0',
      // Feature D: attributes an incoming GROUP message to the specific
      // member who sent it. NULL for 1:1 messages (sender is implied by
      // `peer`) and for all outgoing messages (always self). See
      // LocalDatabase.saveGroupMessage.
      'ALTER TABLE messages ADD COLUMN sender_id TEXT',
      // Profile sharing: a contact's OWN self-reported profile, as they
      // told us over the encrypted channel (WireKind.profileShare) —
      // distinct from photo_path/note above, which are OUR private
      // annotations about them. See LocalDatabase.setTheirProfile.
      'ALTER TABLE contacts ADD COLUMN their_display_name TEXT',
      'ALTER TABLE contacts ADD COLUMN their_bio TEXT',
      'ALTER TABLE contacts ADD COLUMN their_photo_path TEXT',
      // v1.1: delete + reply/quote. `deleted` tombstones a row (body
      // cleared, media cleared) rather than removing it outright -- see
      // LocalDatabase.tombstoneMessages. `reply_to_msg_id` is the
      // msg_id (not row id) of the quoted message, since it must survive
      // being carried over the wire to the other device -- see
      // WirePayload.chat's replyToId field.
      'ALTER TABLE messages ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0',
      'ALTER TABLE messages ADD COLUMN reply_to_msg_id TEXT',
    ]) {
      try {
        db.execute(ddl);
      } on SqliteException {
        // column already exists
      }
    }
  }

  /// In-memory variant (still real sqlite) — used by tests when the native
  /// library is available on the host.
  factory LocalDatabase.memory() {
    final db = sqlite3.openInMemory();
    return LocalDatabase._(db)
      .._db.execute('''
        CREATE TABLE sessions (
          name TEXT NOT NULL, device_id INTEGER NOT NULL, record BLOB NOT NULL,
          PRIMARY KEY (name, device_id));
        CREATE TABLE prekeys (id INTEGER PRIMARY KEY, record BLOB NOT NULL);
        CREATE TABLE signed_prekeys (id INTEGER PRIMARY KEY, record BLOB NOT NULL);
        CREATE TABLE identities (
          name TEXT NOT NULL, device_id INTEGER NOT NULL, identity BLOB NOT NULL,
          PRIMARY KEY (name, device_id));
        CREATE TABLE contacts (
          user_id TEXT PRIMARY KEY, display_name TEXT,
          photo_path TEXT, note TEXT, is_blocked INTEGER NOT NULL DEFAULT 0,
          their_display_name TEXT, their_bio TEXT, their_photo_path TEXT);
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          peer TEXT NOT NULL, outgoing INTEGER NOT NULL,
          body TEXT NOT NULL, ts INTEGER NOT NULL,
          msg_id TEXT,
          status INTEGER NOT NULL DEFAULT 0,
          read_receipt_sent INTEGER NOT NULL DEFAULT 0,
          media_id TEXT, media_type TEXT, media_key TEXT, media_nonce TEXT,
          media_file_name TEXT, media_duration_ms INTEGER,
          media_local_path TEXT, media_expired INTEGER NOT NULL DEFAULT 0,
          sender_id TEXT, deleted INTEGER NOT NULL DEFAULT 0,
          reply_to_msg_id TEXT);
        CREATE TABLE self_profile (
          id INTEGER PRIMARY KEY CHECK (id = 0),
          display_name TEXT, photo_path TEXT, bio TEXT);
        CREATE TABLE sender_keys (key TEXT PRIMARY KEY, record BLOB NOT NULL);
        CREATE TABLE groups (
          id TEXT PRIMARY KEY, name TEXT NOT NULL, admin_id TEXT NOT NULL,
          photo_path TEXT, created_at INTEGER NOT NULL);
        CREATE TABLE group_members (
          group_id TEXT NOT NULL, user_id TEXT NOT NULL,
          PRIMARY KEY (group_id, user_id));
      ''');
  }

  void close() => _db.close();

  Uint8List? _blob(ResultSet rs, String column) =>
      rs.isEmpty ? null : rs.first[column] as Uint8List;

  // --- ProtocolStorage ----------------------------------------------------

  @override
  Future<Uint8List?> getSession(String name, int deviceId) async => _blob(
      _db.select('SELECT record FROM sessions WHERE name = ? AND device_id = ?',
          [name, deviceId]),
      'record');

  @override
  Future<void> putSession(String name, int deviceId, Uint8List record) async =>
      _db.execute(
          'INSERT OR REPLACE INTO sessions (name, device_id, record) VALUES (?, ?, ?)',
          [name, deviceId, record]);

  @override
  Future<void> deleteSession(String name, int deviceId) async => _db.execute(
      'DELETE FROM sessions WHERE name = ? AND device_id = ?', [name, deviceId]);

  @override
  Future<void> deleteAllSessions(String name) async =>
      _db.execute('DELETE FROM sessions WHERE name = ?', [name]);

  @override
  Future<List<int>> sessionDeviceIds(String name) async => [
        for (final row
            in _db.select('SELECT device_id FROM sessions WHERE name = ?', [name]))
          row['device_id'] as int,
      ];

  @override
  Future<Uint8List?> getPreKey(int id) async => _blob(
      _db.select('SELECT record FROM prekeys WHERE id = ?', [id]), 'record');

  @override
  Future<void> putPreKey(int id, Uint8List record) async => _db.execute(
      'INSERT OR REPLACE INTO prekeys (id, record) VALUES (?, ?)', [id, record]);

  @override
  Future<void> deletePreKey(int id) async =>
      _db.execute('DELETE FROM prekeys WHERE id = ?', [id]);

  @override
  Future<List<int>> preKeyIds() async => [
        for (final row in _db.select('SELECT id FROM prekeys ORDER BY id'))
          row['id'] as int,
      ];

  @override
  Future<Uint8List?> getSignedPreKey(int id) async => _blob(
      _db.select('SELECT record FROM signed_prekeys WHERE id = ?', [id]),
      'record');

  @override
  Future<void> putSignedPreKey(int id, Uint8List record) async => _db.execute(
      'INSERT OR REPLACE INTO signed_prekeys (id, record) VALUES (?, ?)',
      [id, record]);

  @override
  Future<void> deleteSignedPreKey(int id) async =>
      _db.execute('DELETE FROM signed_prekeys WHERE id = ?', [id]);

  @override
  Future<List<Uint8List>> allSignedPreKeys() async => [
        for (final row
            in _db.select('SELECT record FROM signed_prekeys ORDER BY id'))
          row['record'] as Uint8List,
      ];

  @override
  Future<Uint8List?> getTrustedIdentity(String name, int deviceId) async =>
      _blob(
          _db.select(
              'SELECT identity FROM identities WHERE name = ? AND device_id = ?',
              [name, deviceId]),
          'identity');

  @override
  Future<void> putTrustedIdentity(
          String name, int deviceId, Uint8List key) async =>
      _db.execute(
          'INSERT OR REPLACE INTO identities (name, device_id, identity) VALUES (?, ?, ?)',
          [name, deviceId, key]);

  @override
  Future<Uint8List?> getSenderKey(String key) async =>
      _blob(_db.select('SELECT record FROM sender_keys WHERE key = ?', [key]), 'record');

  @override
  Future<void> putSenderKey(String key, Uint8List record) async => _db.execute(
      'INSERT OR REPLACE INTO sender_keys (key, record) VALUES (?, ?)', [key, record]);

  @override
  Future<void> deleteSenderKey(String key) async =>
      _db.execute('DELETE FROM sender_keys WHERE key = ?', [key]);

  // --- Feature D: groups (entirely local — the server has no group ------
  // concept at all, see AppState's group methods and main.py) ------------

  /// Creates (or, for a rejoin/re-invite, overwrites the name/admin of) a
  /// local group record with an initial member list. Idempotent-ish on
  /// `id` like [addContact] — safe to call again if e.g. a duplicate
  /// invite arrives.
  void createGroup(String id,
      {required String name, required String adminId, List<String> memberIds = const []}) {
    _db.execute(
        'INSERT OR REPLACE INTO groups (id, name, admin_id, created_at) VALUES (?, ?, ?, ?)',
        [id, name, adminId, DateTime.now().millisecondsSinceEpoch]);
    for (final userId in memberIds) {
      addGroupMember(id, userId);
    }
  }

  /// Whether [id] refers to a known local group — the only way this app
  /// distinguishes a group chat from a 1:1 one, since `messages.peer`
  /// holds either kind of id interchangeably (see this file's class docs
  /// for why: group ids and user ids share the same random-token shape).
  bool isGroup(String id) =>
      _db.select('SELECT 1 FROM groups WHERE id = ?', [id]).isNotEmpty;

  GroupInfo? group(String id) {
    final rs = _db.select(
        'SELECT id, name, admin_id, photo_path FROM groups WHERE id = ?', [id]);
    if (rs.isEmpty) return null;
    final row = rs.first;
    return GroupInfo(
      id: row['id'] as String,
      name: row['name'] as String,
      adminId: row['admin_id'] as String,
      photoPath: row['photo_path'] as String?,
    );
  }

  List<GroupInfo> groups() => [
        for (final row in _db.select(
            'SELECT id, name, admin_id, photo_path FROM groups ORDER BY name'))
          GroupInfo(
            id: row['id'] as String,
            name: row['name'] as String,
            adminId: row['admin_id'] as String,
            photoPath: row['photo_path'] as String?,
          ),
      ];

  void renameGroup(String id, String name) =>
      _db.execute('UPDATE groups SET name = ? WHERE id = ?', [name, id]);

  /// Local-only, like contact photos (see LocalDatabase.setContactAnnotations)
  /// — never transmitted to any member.
  void setGroupPhoto(String id, String? photoPath) =>
      _db.execute('UPDATE groups SET photo_path = ? WHERE id = ?', [photoPath, id]);

  void addGroupMember(String groupId, String userId) => _db.execute(
      'INSERT OR IGNORE INTO group_members (group_id, user_id) VALUES (?, ?)',
      [groupId, userId]);

  void removeGroupMember(String groupId, String userId) => _db.execute(
      'DELETE FROM group_members WHERE group_id = ? AND user_id = ?', [groupId, userId]);

  List<String> groupMembers(String groupId) => [
        for (final row in _db.select(
            'SELECT user_id FROM group_members WHERE group_id = ? ORDER BY user_id',
            [groupId]))
          row['user_id'] as String,
      ];

  /// Full local teardown for "I left" / "the group was disbanded" —
  /// unlike removeGroupMember (one member), this drops the group record
  /// itself and all membership rows. Message history is left alone
  /// (same "history survives even after a contact relationship ends"
  /// precedent this app already has — nothing currently deletes 1:1
  /// history either).
  void deleteGroup(String id) {
    _db.execute('DELETE FROM groups WHERE id = ?', [id]);
    _db.execute('DELETE FROM group_members WHERE group_id = ?', [id]);
  }

  // --- App data: contacts + message history -------------------------------

  List<String> contacts() => [
        for (final row in _db.select('SELECT user_id FROM contacts ORDER BY user_id'))
          row['user_id'] as String,
      ];

  /// Local nickname for [userId], or null if none is set yet. Set from the
  /// device that added the contact — never sent to or read from the
  /// server, same as message history (see architecture.md's privacy
  /// principles). Each side of a contact relationship can (and often
  /// will) have a different name for the other, same as WhatsApp.
  String? displayName(String userId) {
    final rs = _db.select(
        'SELECT display_name FROM contacts WHERE user_id = ?', [userId]);
    return rs.isEmpty ? null : rs.first['display_name'] as String?;
  }

  /// Adds [userId] as a contact, optionally with a local nickname.
  /// Re-adding an existing contact with [displayName] == null (the
  /// auto-add-on-incoming-message path — see AppState._onIncoming) never
  /// clobbers a name already set; passing a non-null [displayName]
  /// (explicit add/rename from ContactsScreen) always overwrites it.
  void addContact(String userId, {String? displayName}) => _db.execute(
      'INSERT INTO contacts (user_id, display_name) VALUES (?, ?) '
      'ON CONFLICT (user_id) DO UPDATE SET '
      'display_name = COALESCE(excluded.display_name, contacts.display_name)',
      [userId, displayName]);

  // --- Feature C: local-only contact annotations + blocking --------------
  //
  // photo_path/note are exactly like display_name: private, per-device,
  // never transmitted to the contact or the server (confirmed design
  // decision — see the Features B+C plan). They're your own annotations
  // about a contact, not that contact's real self-chosen profile.

  /// Absolute path to the locally-set photo for [userId], or null.
  String? contactPhotoPath(String userId) {
    final rs = _db.select(
        'SELECT photo_path FROM contacts WHERE user_id = ?', [userId]);
    return rs.isEmpty ? null : rs.first['photo_path'] as String?;
  }

  /// Your private note about [userId] (not their status — they never set
  /// this, you do), or null.
  String? contactNote(String userId) {
    final rs =
        _db.select('SELECT note FROM contacts WHERE user_id = ?', [userId]);
    return rs.isEmpty ? null : rs.first['note'] as String?;
  }

  void setContactAnnotations(String userId, {String? photoPath, String? note}) {
    addContact(userId);
    _db.execute(
        'UPDATE contacts SET photo_path = ?, note = ? WHERE user_id = ?',
        [photoPath, note, userId]);
  }

  bool isBlocked(String userId) {
    final rs = _db.select(
        'SELECT is_blocked FROM contacts WHERE user_id = ?', [userId]);
    return rs.isNotEmpty && (rs.first['is_blocked'] as int) == 1;
  }

  void setBlocked(String userId, bool blocked) {
    addContact(userId);
    _db.execute('UPDATE contacts SET is_blocked = ? WHERE user_id = ?',
        [blocked ? 1 : 0, userId]);
  }

  List<String> blockedContacts() => [
        for (final row in _db.select(
            'SELECT user_id FROM contacts WHERE is_blocked = 1 ORDER BY user_id'))
          row['user_id'] as String,
      ];

  // --- Profile sharing: a contact's own self-reported profile, received
  // over the encrypted channel (WireKind.profileShare) — see AppState's
  // _handleProfileShare. Distinct from photo_path/note above (your own
  // private annotations about them, never transmitted either way).

  TheirProfile theirProfile(String userId) {
    final rs = _db.select(
        'SELECT their_display_name, their_bio, their_photo_path FROM contacts '
        'WHERE user_id = ?',
        [userId]);
    if (rs.isEmpty) return const TheirProfile();
    final row = rs.first;
    return TheirProfile(
      displayName: row['their_display_name'] as String?,
      bio: row['their_bio'] as String?,
      photoPath: row['their_photo_path'] as String?,
    );
  }

  void setTheirProfile(String userId,
      {String? displayName, String? bio, String? photoPath}) {
    addContact(userId);
    _db.execute(
        'UPDATE contacts SET their_display_name = ?, their_bio = ?, '
        'their_photo_path = ? WHERE user_id = ?',
        [displayName, bio, photoPath, userId]);
  }

  // --- Feature C: own profile (local-only, never transmitted) ------------

  SelfProfile selfProfile() {
    final rs = _db.select(
        'SELECT display_name, photo_path, bio FROM self_profile WHERE id = 0');
    if (rs.isEmpty) return const SelfProfile();
    final row = rs.first;
    return SelfProfile(
      displayName: row['display_name'] as String?,
      photoPath: row['photo_path'] as String?,
      bio: row['bio'] as String?,
    );
  }

  void setSelfProfile({String? displayName, String? photoPath, String? bio}) =>
      _db.execute(
          'INSERT INTO self_profile (id, display_name, photo_path, bio) '
          'VALUES (0, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET '
          'display_name = excluded.display_name, '
          'photo_path = excluded.photo_path, bio = excluded.bio',
          [displayName, photoPath, bio]);

  /// [senderId] (Feature D): which group member sent an INCOMING group
  /// message — null for 1:1 (sender is implied by [peer]) and for all
  /// outgoing messages (always self). See ChatMessage.senderId and
  /// GroupChatScreen, which is the only reader that needs this.
  void saveMessage(String peer,
          {required bool outgoing,
          required String body,
          String? msgId,
          String? senderId,
          String? replyToMsgId}) =>
      _db.execute(
          'INSERT INTO messages (peer, outgoing, body, ts, msg_id, sender_id, reply_to_msg_id) '
          'VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            peer,
            outgoing ? 1 : 0,
            body,
            DateTime.now().millisecondsSinceEpoch,
            msgId,
            senderId,
            replyToMsgId,
          ]);

  /// Like [saveMessage] but for a media attachment (Feature B) — [body] is
  /// a short human-readable placeholder (e.g. "[image]"), the real payload
  /// lives in the media_* columns. [mediaKey]/[mediaNonce] are the base64
  /// AES-GCM key/nonce carried inside the Signal-encrypted WireKind.media
  /// payload (see wire_payload.dart) — stored locally so the message can be
  /// re-downloaded/decrypted later without re-fetching them from the peer.
  void saveMediaMessage(
    String peer, {
    required bool outgoing,
    required String body,
    String? msgId,
    required String mediaId,
    required String mediaType,
    required String mediaKey,
    required String mediaNonce,
    String? mediaFileName,
    int? mediaDurationMs,
    String? mediaLocalPath,
  }) =>
      _db.execute(
          'INSERT INTO messages (peer, outgoing, body, ts, msg_id, media_id, '
          'media_type, media_key, media_nonce, media_file_name, '
          'media_duration_ms, media_local_path) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            peer,
            outgoing ? 1 : 0,
            body,
            DateTime.now().millisecondsSinceEpoch,
            msgId,
            mediaId,
            mediaType,
            mediaKey,
            mediaNonce,
            mediaFileName,
            mediaDurationMs,
            mediaLocalPath,
          ]);

  /// Records where a media attachment's decrypted bytes were cached after
  /// [MediaService.downloadAndDecrypt] — so re-opening the chat shows it
  /// instantly instead of re-downloading.
  void setMediaLocalPath(String mediaId, String localPath) => _db.execute(
      'UPDATE messages SET media_local_path = ? WHERE media_id = ?',
      [localPath, mediaId]);

  /// Marks a voice message's local audio as deleted by the auto-delete
  /// janitor (Settings-configurable retention window) — see AppState's
  /// startup cleanup pass. Only ever applies to already-downloaded voice
  /// messages; text/image/file attachments are untouched by that janitor.
  void markMediaExpired(int messageRowId) => _db.execute(
      'UPDATE messages SET media_expired = 1, media_local_path = NULL '
      'WHERE id = ?',
      [messageRowId]);

  /// Row ids + local paths of voice messages with a cached local file,
  /// for the auto-delete janitor to scan by age.
  List<(int, DateTime, String)> voiceMessagesWithLocalAudio() => [
        for (final row in _db.select(
            "SELECT id, ts, media_local_path FROM messages "
            "WHERE media_type = 'voice' AND media_local_path IS NOT NULL "
            "AND media_expired = 0"))
          (
            row['id'] as int,
            DateTime.fromMillisecondsSinceEpoch(row['ts'] as int),
            row['media_local_path'] as String,
          ),
      ];

  /// Applies a delivered/read receipt to our OUTGOING messages. Status only
  /// moves forward (sent -> delivered -> read) — a late "delivered" can't
  /// downgrade an already-read message.
  void applyReceipt(List<String> msgIds, MessageStatus status) {
    if (msgIds.isEmpty) return;
    final marks = List.filled(msgIds.length, '?').join(',');
    _db.execute(
        'UPDATE messages SET status = max(status, ?) '
        'WHERE outgoing = 1 AND msg_id IN ($marks)',
        [status.index, ...msgIds]);
  }

  /// Incoming chat-message ids from [peer] that we have not yet sent a
  /// read receipt for.
  List<String> pendingReadReceiptIds(String peer) => [
        for (final row in _db.select(
            'SELECT msg_id FROM messages WHERE peer = ? AND outgoing = 0 '
            'AND read_receipt_sent = 0 AND msg_id IS NOT NULL',
            [peer]))
          row['msg_id'] as String,
      ];

  void markReadReceiptsSent(List<String> msgIds) {
    if (msgIds.isEmpty) return;
    final marks = List.filled(msgIds.length, '?').join(',');
    _db.execute(
        'UPDATE messages SET read_receipt_sent = 1 WHERE msg_id IN ($marks)',
        msgIds);
  }

  List<ChatMessage> messages(String peer) => [
        for (final row in _db.select(
            'SELECT id, outgoing, body, ts, msg_id, status, media_id, '
            'media_type, media_key, media_nonce, media_file_name, '
            'media_duration_ms, media_local_path, media_expired, sender_id, '
            'deleted, reply_to_msg_id '
            'FROM messages WHERE peer = ? ORDER BY id',
            [peer]))
          ChatMessage(
            rowId: row['id'] as int,
            outgoing: (row['outgoing'] as int) == 1,
            body: row['body'] as String,
            timestamp:
                DateTime.fromMillisecondsSinceEpoch(row['ts'] as int),
            msgId: row['msg_id'] as String?,
            status: MessageStatus.values[row['status'] as int],
            mediaId: row['media_id'] as String?,
            mediaType: row['media_type'] as String?,
            mediaKey: row['media_key'] as String?,
            mediaNonce: row['media_nonce'] as String?,
            mediaFileName: row['media_file_name'] as String?,
            mediaDurationMs: row['media_duration_ms'] as int?,
            mediaLocalPath: row['media_local_path'] as String?,
            mediaExpired: (row['media_expired'] as int) == 1,
            senderId: row['sender_id'] as String?,
            deleted: (row['deleted'] as int) == 1,
            replyToMsgId: row['reply_to_msg_id'] as String?,
          ),
      ];

  /// v1.1: tombstones messages in ONE conversation, in ONE direction —
  /// body cleared, `deleted` flagged, media reference cleared.
  ///
  /// [peer] and [outgoing] are the authorization check, not a convenience
  /// filter: a msg_id alone proves nothing, since whoever receives a
  /// message learns its id. A peer's WireKind.deleted must only ever
  /// reach messages THEY sent us (`peer: from, outgoing: false`); our own
  /// delete only reaches what we sent (`outgoing: true`).
  ///
  /// Returns the cached media file paths of the rows it tombstoned, which
  /// the caller must delete from disk (the database no longer references
  /// them afterwards).
  List<String> tombstoneMessages(List<String> msgIds,
      {required String peer, required bool outgoing}) {
    if (msgIds.isEmpty) return const [];
    final marks = List.filled(msgIds.length, '?').join(',');
    final where = 'peer = ? AND outgoing = ? AND msg_id IN ($marks)';
    final args = <Object?>[peer, outgoing ? 1 : 0, ...msgIds];
    final paths = [
      for (final row in _db.select(
          'SELECT media_local_path FROM messages '
          'WHERE media_local_path IS NOT NULL AND $where',
          args))
        row['media_local_path'] as String,
    ];
    _db.execute(
        'UPDATE messages SET body = ?, deleted = 1, media_id = NULL, '
        'media_type = NULL, media_key = NULL, media_nonce = NULL, '
        'media_file_name = NULL, media_duration_ms = NULL, '
        'media_local_path = NULL, media_expired = 0 '
        'WHERE $where',
        ['', ...args]);
    return paths;
  }
}

/// A local group record (Feature D) — see LocalDatabase's group methods.
/// `name`/`photoPath` are this device's own view; a rename/photo change
/// by the admin arrives as a WirePayload control message that updates
/// these same fields, not a live/synced value.
class GroupInfo {
  const GroupInfo({
    required this.id,
    required this.name,
    required this.adminId,
    this.photoPath,
  });

  final String id;
  final String name;
  final String adminId;
  final String? photoPath;
}

/// Delivery state of an OUTGOING message (meaningless for incoming ones).
/// Index order matters: receipts only ever move status forward.
enum MessageStatus { sent, delivered, read }

class ChatMessage {
  const ChatMessage({
    required this.rowId,
    required this.outgoing,
    required this.body,
    required this.timestamp,
    this.msgId,
    this.status = MessageStatus.sent,
    this.mediaId,
    this.mediaType,
    this.mediaKey,
    this.mediaNonce,
    this.mediaFileName,
    this.mediaDurationMs,
    this.mediaLocalPath,
    this.mediaExpired = false,
    this.senderId,
    this.deleted = false,
    this.replyToMsgId,
  });

  final int rowId;
  final bool outgoing;
  final String body;
  final DateTime timestamp;
  final String? msgId;
  final MessageStatus status;

  /// v1.1: true once this message has been deleted (by you, or by the
  /// peer telling you they deleted theirs) -- [body] is cleared to ''
  /// when this is set; render "[deleted]" rather than an empty bubble.
  final bool deleted;

  /// v1.1: msg_id of the message this one is replying to/quoting, or
  /// null for an ordinary (non-reply) message. Resolve it against the
  /// same peer's message list to render the quoted snippet -- see
  /// ChatScreen.
  final String? replyToMsgId;

  /// Feature B: non-null exactly when this message is a media attachment
  /// (image/voice/file) rather than plain text — see MediaService and
  /// AppState.sendMedia/_onIncoming.
  final String? mediaId;
  final String? mediaType;
  final String? mediaKey;
  final String? mediaNonce;
  final String? mediaFileName;
  final int? mediaDurationMs;
  final String? mediaLocalPath;
  final bool mediaExpired;

  /// Feature D: which group member sent this — only set for INCOMING
  /// messages in a group chat (see LocalDatabase.saveMessage's docstring).
  final String? senderId;

  bool get isMedia => mediaId != null;
}

/// Own profile (Feature C) — local-only, never sent to the server or any
/// contact. See LocalDatabase.selfProfile/setSelfProfile.
class SelfProfile {
  const SelfProfile({this.displayName, this.photoPath, this.bio});

  final String? displayName;
  final String? photoPath;
  final String? bio;
}

/// A contact's own self-reported profile, as received over the
/// Signal-encrypted channel (WireKind.profileShare) — never fetched from
/// or stored by the server; see LocalDatabase.theirProfile/setTheirProfile
/// and AppState._handleProfileShare. `photoPath` is a local cache of the
/// decrypted photo (same download-on-receipt pattern as Feature B
/// attachments), not the profile photo itself.
class TheirProfile {
  const TheirProfile({this.displayName, this.bio, this.photoPath});

  final String? displayName;
  final String? bio;
  final String? photoPath;
}
