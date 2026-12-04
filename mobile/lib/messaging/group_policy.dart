/// Who may change what in a group. Groups exist only on members' devices
/// (the server has no concept of them), so every device has to enforce
/// this itself on what it RECEIVES — a modified app can send anything.
/// Signal guarantees `from` really is the sender; everything inside the
/// payload is only a claim.
library;

import '../storage/local_database.dart';
import 'wire_payload.dart';

/// Whether a groupInvite from [from] may be applied on [selfId]'s device.
bool mayApplyGroupInvite(LocalDatabase db,
    {required String from, required String selfId, required WirePayload invite}) {
  final groupId = invite.groupId;
  if (groupId == null) return false;
  // Only admins send invites, so the inviter is the only admin it can name.
  if (invite.adminId != null && invite.adminId != from) return false;
  if (!invite.memberIds.contains(from) || !invite.memberIds.contains(selfId)) {
    return false;
  }
  final existing = db.group(groupId);
  // Someone else's invite must not take over a group we already know.
  if (existing != null) return existing.adminId == from;
  // Nor may a "new group" reuse an id that already names a person, which
  // would turn that 1:1 chat into a group the inviter controls.
  return groupId != from && groupId != selfId && !db.contacts().contains(groupId);
}

/// Whether [from] belongs to [groupId], and so may post in it or leave it.
bool isGroupMember(LocalDatabase db, String groupId, String from) =>
    db.isGroup(groupId) && db.groupMembers(groupId).contains(from);
