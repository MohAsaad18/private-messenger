import 'dart:io';
import 'dart:typed_data';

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

  group('LocalDatabase v1.1: delete messages (tombstoneMessages)', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('a fresh message is not deleted', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      expect(db.messages('bob').single.deleted, isFalse);
    });

    test('tombstoneMessages clears the body and sets deleted', () {
      db.saveMessage('bob', outgoing: true, body: 'secret plan', msgId: 'm1');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: true);
      final m = db.messages('bob').single;
      expect(m.deleted, isTrue);
      expect(m.body, '');
    });

    test('tombstoneMessages clears media fields too', () {
      db.saveMediaMessage('bob',
          outgoing: true,
          body: '📷 Photo',
          msgId: 'm1',
          mediaId: 'srv1',
          mediaType: 'image',
          mediaKey: 'k',
          mediaNonce: 'n',
          mediaLocalPath: '/tmp/cached.jpg');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: true);
      final m = db.messages('bob').single;
      expect(m.deleted, isTrue);
      expect(m.isMedia, isFalse);
      expect(m.mediaLocalPath, isNull);
    });

    test('tombstoneMessages targets only the matching msg_id among many', () {
      db.saveMessage('bob', outgoing: true, body: 'a', msgId: 'm1');
      db.saveMessage('bob', outgoing: true, body: 'b', msgId: 'm2');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: true);
      final msgs = db.messages('bob');
      expect(msgs[0].deleted, isTrue);
      expect(msgs[1].deleted, isFalse);
      expect(msgs[1].body, 'b');
    });

    test('tombstoneMessages works on an INCOMING message too (peer-initiated delete)', () {
      // Mirrors what happens when a WireKind.deleted arrives from a peer
      // for a message THEY sent us — see AppState._onIncoming.
      db.saveMessage('bob', outgoing: false, body: 'their message', msgId: 'm1');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: false);
      final m = db.messages('bob').single;
      expect(m.deleted, isTrue);
      expect(m.outgoing, isFalse);
    });

    test('tombstoneMessages with an empty list is a no-op', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      db.tombstoneMessages([], peer: 'bob', outgoing: true);
      expect(db.messages('bob').single.deleted, isFalse);
    });

    test('tombstoneMessages with an unknown msg_id touches nothing', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      db.tombstoneMessages(['does-not-exist'], peer: 'bob', outgoing: true);
      expect(db.messages('bob').single.deleted, isFalse);
    });

    test('a peer-initiated delete cannot erase messages WE sent', () {
      // The peer knows our message ids (they received them).
      db.saveMessage('bob', outgoing: true, body: 'mine', msgId: 'm1');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: false);
      final m = db.messages('bob').single;
      expect(m.deleted, isFalse);
      expect(m.body, 'mine');
    });

    test('a delete from one peer cannot reach another conversation', () {
      db.saveMessage('carol', outgoing: false, body: 'from carol', msgId: 'm1');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: false);
      expect(db.messages('carol').single.deleted, isFalse);
    });

    test('returns only the cached media paths of rows it tombstoned', () {
      for (final (id, outgoing) in [('m1', false), ('m2', true)]) {
        db.saveMediaMessage('bob',
            outgoing: outgoing,
            body: 'photo',
            msgId: id,
            mediaId: 'srv-$id',
            mediaType: 'image',
            mediaKey: 'k',
            mediaNonce: 'n',
            mediaLocalPath: '/tmp/$id.jpg');
      }
      expect(db.tombstoneMessages(['m1', 'm2'], peer: 'bob', outgoing: false),
          ['/tmp/m1.jpg']);
    });
  });

  group('LocalDatabase v1.1: reply/quote (reply_to_msg_id)', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('a fresh message has no replyToMsgId', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      expect(db.messages('bob').single.replyToMsgId, isNull);
    });

    test('saveMessage stores and messages() surfaces replyToMsgId', () {
      db.saveMessage('bob', outgoing: true, body: 'original', msgId: 'm1');
      db.saveMessage('bob',
          outgoing: false, body: 'a reply', msgId: 'm2', replyToMsgId: 'm1');
      final msgs = db.messages('bob');
      expect(msgs[0].replyToMsgId, isNull);
      expect(msgs[1].replyToMsgId, 'm1');
    });

    test('a reply pointing at a since-deleted message keeps its reference', () {
      // The quote is resolved at render time (see ChatScreen) -- deleting
      // the original doesn't retroactively rewrite replies to it.
      db.saveMessage('bob', outgoing: true, body: 'original', msgId: 'm1');
      db.saveMessage('bob',
          outgoing: false, body: 'a reply', msgId: 'm2', replyToMsgId: 'm1');
      db.tombstoneMessages(['m1'], peer: 'bob', outgoing: true);
      final msgs = db.messages('bob');
      expect(msgs[0].deleted, isTrue);
      expect(msgs[1].replyToMsgId, 'm1');
      expect(msgs[1].deleted, isFalse);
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

  group('LocalDatabase Feature C: blocking + contact annotations', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('a fresh contact is not blocked', () {
      expect(db.isBlocked('bob'), isFalse);
    });

    test('setBlocked(true) then isBlocked reflects it, and it is listed', () {
      db.setBlocked('bob', true);
      expect(db.isBlocked('bob'), isTrue);
      expect(db.blockedContacts(), ['bob']);
    });

    test('setBlocked(false) unblocks and removes from the list', () {
      db.setBlocked('bob', true);
      db.setBlocked('bob', false);
      expect(db.isBlocked('bob'), isFalse);
      expect(db.blockedContacts(), isEmpty);
    });

    test('setBlocked on a not-yet-added contact creates the row (addContact is implicit)', () {
      db.setBlocked('stranger', true);
      expect(db.isBlocked('stranger'), isTrue);
    });

    test('contact photo/note annotations round-trip and default to null', () {
      expect(db.contactPhotoPath('bob'), isNull);
      expect(db.contactNote('bob'), isNull);
      db.setContactAnnotations('bob', photoPath: '/tmp/bob.jpg', note: 'met at work');
      expect(db.contactPhotoPath('bob'), '/tmp/bob.jpg');
      expect(db.contactNote('bob'), 'met at work');
    });

    test('blocking a contact does not clobber their existing nickname', () {
      db.addContact('bob', displayName: 'Bob');
      db.setBlocked('bob', true);
      expect(db.displayName('bob'), 'Bob');
    });
  });

  group('LocalDatabase Feature C: self profile', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('defaults to an empty profile before anything is set', () {
      final profile = db.selfProfile();
      expect(profile.displayName, isNull);
      expect(profile.photoPath, isNull);
      expect(profile.bio, isNull);
    });

    test('setSelfProfile then selfProfile round-trips all fields', () {
      db.setSelfProfile(displayName: 'Alice', photoPath: '/tmp/me.jpg', bio: 'busy');
      final profile = db.selfProfile();
      expect(profile.displayName, 'Alice');
      expect(profile.photoPath, '/tmp/me.jpg');
      expect(profile.bio, 'busy');
    });

    test('setSelfProfile called again overwrites rather than duplicating', () {
      db.setSelfProfile(displayName: 'Alice', bio: 'first');
      db.setSelfProfile(displayName: 'Alice 2', bio: 'second');
      final profile = db.selfProfile();
      expect(profile.displayName, 'Alice 2');
      expect(profile.bio, 'second');
    });
  });

  group('LocalDatabase Profile sharing: a contact\'s received profile', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('defaults to an empty profile for an unknown contact', () {
      final profile = db.theirProfile('bob');
      expect(profile.displayName, isNull);
      expect(profile.bio, isNull);
      expect(profile.photoPath, isNull);
    });

    test('setTheirProfile then theirProfile round-trips all fields', () {
      db.setTheirProfile('bob',
          displayName: 'Bob', bio: 'on vacation', photoPath: '/tmp/bob.jpg');
      final profile = db.theirProfile('bob');
      expect(profile.displayName, 'Bob');
      expect(profile.bio, 'on vacation');
      expect(profile.photoPath, '/tmp/bob.jpg');
    });

    test('setTheirProfile creates the contact row if it does not exist yet', () {
      db.setTheirProfile('stranger', displayName: 'Stranger');
      expect(db.theirProfile('stranger').displayName, 'Stranger');
    });

    test('their profile is independent of your own local nickname/note for them', () {
      db.addContact('bob', displayName: 'Bobby (my nickname)');
      db.setContactAnnotations('bob', note: 'met at work');
      db.setTheirProfile('bob', displayName: 'Bob', bio: 'their real bio');

      expect(db.displayName('bob'), 'Bobby (my nickname)');
      expect(db.contactNote('bob'), 'met at work');
      expect(db.theirProfile('bob').displayName, 'Bob');
      expect(db.theirProfile('bob').bio, 'their real bio');
    });

    test('setTheirProfile called again overwrites rather than duplicating', () {
      db.setTheirProfile('bob', displayName: 'Bob', bio: 'first');
      db.setTheirProfile('bob', displayName: 'Bob 2', bio: 'second');
      final profile = db.theirProfile('bob');
      expect(profile.displayName, 'Bob 2');
      expect(profile.bio, 'second');
    });
  });

  group('LocalDatabase Feature B: media messages', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('saveMediaMessage stores media fields and isMedia is true', () {
      db.saveMediaMessage(
        'bob',
        outgoing: true,
        body: '📷 Photo',
        msgId: 'm1',
        mediaId: 'srv123',
        mediaType: 'image',
        mediaKey: 'a2V5',
        mediaNonce: 'bm9uY2U=',
        mediaFileName: 'photo.jpg',
        mediaLocalPath: '/tmp/photo.jpg',
      );
      final m = db.messages('bob').single;
      expect(m.isMedia, isTrue);
      expect(m.mediaId, 'srv123');
      expect(m.mediaType, 'image');
      expect(m.mediaKey, 'a2V5');
      expect(m.mediaNonce, 'bm9uY2U=');
      expect(m.mediaFileName, 'photo.jpg');
      expect(m.mediaLocalPath, '/tmp/photo.jpg');
      expect(m.mediaExpired, isFalse);
    });

    test('a plain text message is not media', () {
      db.saveMessage('bob', outgoing: true, body: 'hi', msgId: 'm1');
      expect(db.messages('bob').single.isMedia, isFalse);
    });

    test('setMediaLocalPath updates the cached path after a later download', () {
      db.saveMediaMessage(
        'bob',
        outgoing: false,
        body: '🎤 Voice message',
        msgId: 'm1',
        mediaId: 'srv456',
        mediaType: 'voice',
        mediaKey: 'a2V5',
        mediaNonce: 'bm9uY2U=',
        mediaDurationMs: 5000,
      );
      expect(db.messages('bob').single.mediaLocalPath, isNull);
      db.setMediaLocalPath('srv456', '/tmp/voice.m4a');
      expect(db.messages('bob').single.mediaLocalPath, '/tmp/voice.m4a');
    });

    test('voiceMessagesWithLocalAudio only returns downloaded, non-expired voice messages', () {
      db.saveMediaMessage('bob',
          outgoing: false, body: 'v', msgId: 'm1', mediaId: 'v1', mediaType: 'voice',
          mediaKey: 'k', mediaNonce: 'n', mediaLocalPath: '/tmp/v1.m4a');
      db.saveMediaMessage('bob',
          outgoing: false, body: 'v', msgId: 'm2', mediaId: 'v2', mediaType: 'voice',
          mediaKey: 'k', mediaNonce: 'n'); // not downloaded yet
      db.saveMediaMessage('bob',
          outgoing: false, body: 'i', msgId: 'm3', mediaId: 'i1', mediaType: 'image',
          mediaKey: 'k', mediaNonce: 'n', mediaLocalPath: '/tmp/i1.jpg');

      final voiceWithAudio = db.voiceMessagesWithLocalAudio();
      expect(voiceWithAudio, hasLength(1));
      expect(voiceWithAudio.single.$3, '/tmp/v1.m4a');
    });

    test('markMediaExpired clears the local path and marks expired', () {
      db.saveMediaMessage('bob',
          outgoing: false, body: 'v', msgId: 'm1', mediaId: 'v1', mediaType: 'voice',
          mediaKey: 'k', mediaNonce: 'n', mediaLocalPath: '/tmp/v1.m4a');
      final rowId = db.voiceMessagesWithLocalAudio().single.$1;
      db.markMediaExpired(rowId);

      final m = db.messages('bob').single;
      expect(m.mediaExpired, isTrue);
      expect(m.mediaLocalPath, isNull);
      expect(db.voiceMessagesWithLocalAudio(), isEmpty);
    });
  });

  group('LocalDatabase Feature D: groups', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('createGroup stores name/admin and all members, isGroup becomes true', () {
      db.createGroup('g1', name: 'Family', adminId: 'alice',
          memberIds: ['alice', 'bob', 'carol']);
      expect(db.isGroup('g1'), isTrue);
      final info = db.group('g1');
      expect(info, isNotNull);
      expect(info!.name, 'Family');
      expect(info.adminId, 'alice');
      expect(db.groupMembers('g1'), ['alice', 'bob', 'carol']);
    });

    test('a random unknown id is not a group', () {
      expect(db.isGroup('nope'), isFalse);
      expect(db.group('nope'), isNull);
    });

    test('addGroupMember/removeGroupMember update the roster', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice']);
      db.addGroupMember('g1', 'bob');
      expect(db.groupMembers('g1'), ['alice', 'bob']);
      db.removeGroupMember('g1', 'alice');
      expect(db.groupMembers('g1'), ['bob']);
    });

    test('addGroupMember is idempotent (no duplicate rows)', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice']);
      db.addGroupMember('g1', 'bob');
      db.addGroupMember('g1', 'bob');
      expect(db.groupMembers('g1'), ['alice', 'bob']);
    });

    test('renameGroup updates the name only', () {
      db.createGroup('g1', name: 'Old', adminId: 'alice', memberIds: ['alice']);
      db.renameGroup('g1', 'New');
      expect(db.group('g1')!.name, 'New');
      expect(db.group('g1')!.adminId, 'alice');
    });

    test('setGroupPhoto sets and clears the local-only photo path', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice']);
      expect(db.group('g1')!.photoPath, isNull);
      db.setGroupPhoto('g1', '/tmp/group.jpg');
      expect(db.group('g1')!.photoPath, '/tmp/group.jpg');
      db.setGroupPhoto('g1', null);
      expect(db.group('g1')!.photoPath, isNull);
    });

    test('deleteGroup removes the group and all membership rows', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice', 'bob']);
      db.deleteGroup('g1');
      expect(db.isGroup('g1'), isFalse);
      expect(db.groupMembers('g1'), isEmpty);
    });

    test('groups() lists all groups, ordered by name', () {
      db.createGroup('g2', name: 'Zebra', adminId: 'alice', memberIds: ['alice']);
      db.createGroup('g1', name: 'Apple', adminId: 'alice', memberIds: ['alice']);
      final names = db.groups().map((g) => g.name).toList();
      expect(names, ['Apple', 'Zebra']);
    });

    test('a group message stores sender_id; messages() surfaces it', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice', 'bob']);
      db.saveMessage('g1', outgoing: false, body: 'hi', msgId: 'm1', senderId: 'bob');
      final m = db.messages('g1').single;
      expect(m.senderId, 'bob');
      expect(m.outgoing, isFalse);
    });

    test('an outgoing group message has no sender_id (implied self)', () {
      db.createGroup('g1', name: 'X', adminId: 'alice', memberIds: ['alice', 'bob']);
      db.saveMessage('g1', outgoing: true, body: 'hi', msgId: 'm1');
      expect(db.messages('g1').single.senderId, isNull);
    });
  });

  group('LocalDatabase Feature D: sender key storage (ProtocolStorage)', () {
    late LocalDatabase db;

    setUp(() => db = LocalDatabase.memory());
    tearDown(() => db.close());

    test('getSenderKey returns null before anything is stored', () async {
      expect(await db.getSenderKey('g1::alice::1'), isNull);
    });

    test('putSenderKey then getSenderKey round-trips the raw bytes', () async {
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      await db.putSenderKey('g1::alice::1', bytes);
      expect(await db.getSenderKey('g1::alice::1'), bytes);
    });

    test('deleteSenderKey removes it (used by forward-secrecy rotation)', () async {
      await db.putSenderKey('g1::alice::1', Uint8List.fromList([9]));
      await db.deleteSenderKey('g1::alice::1');
      expect(await db.getSenderKey('g1::alice::1'), isNull);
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
