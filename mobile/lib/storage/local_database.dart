import 'dart:typed_data';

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
  factory LocalDatabase.open(String path, String hexKey) {
    final db = sqlite3.open(path);
    db.execute('PRAGMA key = "x\'$hexKey\'"');
    // Fails here (not later) if the key is wrong or the file is corrupt.
    db.select('SELECT count(*) FROM sqlite_master');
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
        user_id TEXT PRIMARY KEY);
      CREATE TABLE IF NOT EXISTS messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        peer TEXT NOT NULL,
        outgoing INTEGER NOT NULL,
        body TEXT NOT NULL,
        ts INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS idx_messages_peer ON messages (peer, id);
    ''');
    return LocalDatabase._(db);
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
        CREATE TABLE contacts (user_id TEXT PRIMARY KEY);
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          peer TEXT NOT NULL, outgoing INTEGER NOT NULL,
          body TEXT NOT NULL, ts INTEGER NOT NULL);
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

  void addContact(String userId) => _db.execute(
      'INSERT OR IGNORE INTO contacts (user_id) VALUES (?)', [userId]);

  void saveMessage(String peer, {required bool outgoing, required String body}) =>
      _db.execute(
          'INSERT INTO messages (peer, outgoing, body, ts) VALUES (?, ?, ?, ?)',
          [peer, outgoing ? 1 : 0, body, DateTime.now().millisecondsSinceEpoch]);

  List<ChatMessage> messages(String peer) => [
        for (final row in _db.select(
            'SELECT outgoing, body, ts FROM messages WHERE peer = ? ORDER BY id',
            [peer]))
          ChatMessage(
            outgoing: (row['outgoing'] as int) == 1,
            body: row['body'] as String,
            timestamp:
                DateTime.fromMillisecondsSinceEpoch(row['ts'] as int),
          ),
      ];
}

class ChatMessage {
  const ChatMessage(
      {required this.outgoing, required this.body, required this.timestamp});

  final bool outgoing;
  final String body;
  final DateTime timestamp;
}
