import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/messaging/group_policy.dart';
import 'package:private_messenger/messaging/wire_payload.dart';
import 'package:private_messenger/storage/local_database.dart';

void main() {
  late LocalDatabase db;

  setUp(() => db = LocalDatabase.memory());
  tearDown(() => db.close());

  WirePayload invite(String groupId, {required String admin, List<String>? members}) =>
      WirePayload.groupInvite(
        groupId: groupId,
        groupName: 'g',
        memberIds: members ?? [admin, 'me'],
        adminId: admin,
        groupKeyDistB64: 'k',
      );

  bool apply(String from, WirePayload payload) =>
      mayApplyGroupInvite(db, from: from, selfId: 'me', invite: payload);

  void existingGroup() =>
      db.createGroup('g1', name: 'g', adminId: 'alice', memberIds: ['alice', 'mallory', 'me']);

  test('an invite to a new group from its admin is accepted', () {
    expect(apply('alice', invite('g1', admin: 'alice')), isTrue);
  });

  test('the admin may re-send an invite for an existing group', () {
    existingGroup();
    expect(apply('alice', invite('g1', admin: 'alice')), isTrue);
  });

  test('another member cannot take over an existing group', () {
    existingGroup();
    expect(apply('mallory', invite('g1', admin: 'mallory')), isFalse);
  });

  test('a sender cannot name someone else as admin', () {
    expect(apply('mallory', invite('g2', admin: 'alice', members: ['alice', 'mallory', 'me'])),
        isFalse);
  });

  test('the sender and this device must both be members', () {
    expect(apply('mallory', invite('g2', admin: 'mallory', members: ['me'])), isFalse);
    expect(apply('mallory', invite('g2', admin: 'mallory', members: ['mallory'])), isFalse);
  });

  test('a group id cannot hijack an existing 1:1 chat', () {
    db.addContact('alice');
    expect(apply('mallory', invite('alice', admin: 'mallory')), isFalse);
    expect(apply('mallory', invite('mallory', admin: 'mallory')), isFalse);
    expect(apply('mallory', invite('me', admin: 'mallory')), isFalse);
  });

  test('only members count as members, including after removal', () {
    existingGroup();
    expect(isGroupMember(db, 'g1', 'mallory'), isTrue);
    expect(isGroupMember(db, 'g1', 'stranger'), isFalse);
    db.removeGroupMember('g1', 'mallory');
    expect(isGroupMember(db, 'g1', 'mallory'), isFalse);
    expect(isGroupMember(db, 'unknown', 'alice'), isFalse);
  });
}
