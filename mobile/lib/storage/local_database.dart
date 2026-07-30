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
        CREATE TABLE contacts (user_id TEXT PRIMARY KEY, display_name TEXT);
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          peer TEXT NOT NULL, outgoing INTEGER NOT NULL,
          body TEXT NOT NULL, ts INTEGER NOT NULL,
          msg_id TEXT,
          status INTEGER NOT NULL DEFAULT 0,
          read_receipt_sent INTEGER NOT NULL DEFAULT 0);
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

  void saveMessage(String peer,
          {required bool outgoing, required String body, String? msgId}) =>
      _db.execute(
          'INSERT INTO messages (peer, outgoing, body, ts, msg_id) '
          'VALUES (?, ?, ?, ?, ?)',
          [
            peer,
            outgoing ? 1 : 0,
            body,
            DateTime.now().millisecondsSinceEpoch,
            msgId,
          ]);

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
            'SELECT outgoing, body, ts, msg_id, status FROM messages '
            'WHERE peer = ? ORDER BY id',
            [peer]))
          ChatMessage(
            outgoing: (row['outgoing'] as int) == 1,
            body: row['body'] as String,
            timestamp:
                DateTime.fromMillisecondsSinceEpoch(row['ts'] as int),
            msgId: row['msg_id'] as String?,
            status: MessageStatus.values[row['status'] as int],
          ),
      ];
}

/// Delivery state of an OUTGOING message (meaningless for incoming ones).
/// Index order matters: receipts only ever move status forward.
enum MessageStatus { sent, delivered, read }

class ChatMessage {
  const ChatMessage({
    required this.outgoing,
    required this.body,
    required this.timestamp,
    this.msgId,
    this.status = MessageStatus.sent,
  });

  final bool outgoing;
  final String body;
  final DateTime timestamp;
  final String? msgId;
  final MessageStatus status;
}
