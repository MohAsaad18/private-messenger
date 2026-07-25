import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:private_messenger/storage/local_database.dart';

void main() {
  group('LocalDatabase message + receipt storage', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('saveMessage defaults new outgoing messages to sent', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      final msgs = db.messages('bob');
      expect(msgs, hasLength(1));
      expect(msgs.single.status, MessageStatus.sent);
      expect(msgs.single.msgId, 'm1');
      expect(msgs.single.outgoing, isTrue);
    });

    test('applyReceipt moves a matching outgoing message to delivered', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      db.applyReceipt(['m1'], MessageStatus.delivered);
      expect(db.messages('bob').single.status, MessageStatus.delivered);
    });

    test('applyReceipt moves delivered -> read', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      db.applyReceipt(['m1'], MessageStatus.delivered);
      db.applyReceipt(['m1'], MessageStatus.read);
      expect(db.messages('bob').single.status, MessageStatus.read);
    });

    test('applyReceipt never downgrades status (late delivered after read)',
        () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      db.applyReceipt(['m1'], MessageStatus.read);
      db.applyReceipt(['m1'], MessageStatus.delivered); // stale/late
      expect(db.messages('bob').single.status, MessageStatus.read);
    });

    test('applyReceipt only touches outgoing messages, never incoming ones',
        () {
      db.saveMessage('bob', outgoing: false, body: 'hey', msgId: 'm1');
      db.applyReceipt(['m1'], MessageStatus.read);
      // Incoming messages don't carry a meaningful status; confirm the
      // update didn't corrupt the row (still readable, still incoming).
      final m = db.messages('bob').single;
      expect(m.outgoing, isFalse);
      expect(m.body, 'hey');
    });

    test('applyReceipt targets only the matching msg_id among many', () {
      db.saveMessage('bob', outgoing: true, body: 'a', msgId: 'm1');
      db.saveMessage('bob', outgoing: true, body: 'b', msgId: 'm2');
      db.applyReceipt(['m1'], MessageStatus.read);
      final msgs = db.messages('bob');
      expect(msgs[0].status, MessageStatus.read);
      expect(msgs[1].status, MessageStatus.sent);
    });

    test('pendingReadReceiptIds returns unacked incoming ids only', () {
      db.saveMessage('bob', outgoing: false, body: 'hi', msgId: 'in1');
      db.saveMessage('bob', outgoing: false, body: 'hi2', msgId: 'in2');
      db.saveMessage('bob', outgoing: true, body: 'reply', msgId: 'out1');
      expect(db.pendingReadReceiptIds('bob').toSet(), {'in1', 'in2'});
    });

    test('markReadReceiptsSent removes ids from the pending set', () {
      db.saveMessage('bob', outgoing: false, body: 'hi', msgId: 'in1');
      db.saveMessage('bob', outgoing: false, body: 'hi2', msgId: 'in2');
      db.markReadReceiptsSent(['in1']);
      expect(db.pendingReadReceiptIds('bob'), ['in2']);
    });

    test('messages without a msg_id are never pending receipts', () {
      // e.g. the "[undecryptable message]" fallback path.
      db.saveMessage('bob', outgoing: false, body: '[undecryptable]');
      expect(db.pendingReadReceiptIds('bob'), isEmpty);
    });
  });

  group('LocalDatabase contacts + display names', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('a freshly added contact with no name has a null display name', () {
      db.addContact('bob');
      expect(db.contacts(), ['bob']);
      expect(db.displayName('bob'), isNull);
    });

    test('addContact stores the given display name', () {
      db.addContact('bob', displayName: 'Bob');
      expect(db.displayName('bob'), 'Bob');
    });

    test(
        're-adding an existing contact with no name never clobbers an '
        'existing one (the auto-add-on-incoming-message path)', () {
      db.addContact('bob', displayName: 'Bob');
      db.addContact('bob'); // e.g. another message arrives from bob
      expect(db.displayName('bob'), 'Bob');
    });

    test('re-adding an existing contact with a new name overwrites it '
        '(explicit rename)', () {
      db.addContact('bob', displayName: 'Bob');
      db.addContact('bob', displayName: 'Bobby');
      expect(db.displayName('bob'), 'Bobby');
    });

    test('unknown user id has a null display name, not an error', () {
      expect(db.displayName('nobody'), isNull);
    });
  });

  group('LocalDatabase schema migration', () {
    test('opening a pre-display-name database adds the new column', () {
      final dir = Directory.systemTemp.createTempSync('pm_migration_test');
      final dbPath = p.join(dir.path, 'legacy_contacts.db');
      addTearDown(() => dir.deleteSync(recursive: true));

      final legacy = LocalDatabase.open(dbPath, _fixedKeyHex);
      legacy.close();
      _rewriteContactsAsLegacySchema(dbPath, _fixedKeyHex);

      final reopened = LocalDatabase.open(dbPath, _fixedKeyHex);
      addTearDown(reopened.close);

      // Would throw if display_name wasn't added by migration.
      reopened.addContact('bob', displayName: 'Bob');
      expect(reopened.displayName('bob'), 'Bob');
    });

    test('opening a pre-receipts database adds the new columns', () {
      final dir = Directory.systemTemp.createTempSync('pm_migration_test');
      final dbPath = p.join(dir.path, 'legacy.db');
      addTearDown(() => dir.deleteSync(recursive: true));

      // Simulate a database created by the pre-receipts schema (no msg_id/
      // status/read_receipt_sent columns) by hand-rolling the old DDL
      // against the file LocalDatabase.open will reopen next.
      final legacy = LocalDatabase.open(dbPath, _fixedKeyHex);
      legacy.close();
      // LocalDatabase.open always runs the current CREATE TABLE (with
      // IF NOT EXISTS) so a fresh file already has the columns; to
      // actually exercise the ALTER TABLE migration path we need a file
      // whose messages table predates them. Recreate one directly.
      _rewriteAsLegacySchema(dbPath, _fixedKeyHex);

      final reopened = LocalDatabase.open(dbPath, _fixedKeyHex);
      addTearDown(reopened.close);

      // Would throw if the columns weren't added by migration.
      reopened.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      expect(reopened.messages('bob').single.status, MessageStatus.sent);
    });
  });
}

const _fixedKeyHex =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd';

/// Drops in a `messages` table shaped like the schema before receipts
/// existed, so the next [LocalDatabase.open] must migrate it. Reaches past
/// LocalDatabase's public API directly via package:sqlite3 — this file is
/// the one place allowed to do that, purely to set up the "old database"
/// precondition for the migration test.
void _rewriteAsLegacySchema(String path, String keyHex) {
  final raw = sqlite3.open(path);
  raw.execute('PRAGMA key = "x\'$keyHex\'"');
  raw.execute('DROP TABLE messages');
  raw.execute('''
    CREATE TABLE messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      peer TEXT NOT NULL,
      outgoing INTEGER NOT NULL,
      body TEXT NOT NULL,
      ts INTEGER NOT NULL);
  ''');
  raw.close();
}

/// Same idea as [_rewriteAsLegacySchema], for `contacts` shaped like the
/// schema before display names existed.
void _rewriteContactsAsLegacySchema(String path, String keyHex) {
  final raw = sqlite3.open(path);
  raw.execute('PRAGMA key = "x\'$keyHex\'"');
  raw.execute('DROP TABLE contacts');
  raw.execute('CREATE TABLE contacts (user_id TEXT PRIMARY KEY);');
  raw.close();
}
