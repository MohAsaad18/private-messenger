import 'dart:convert';
import 'dart:math';

/// The PLAINTEXT payload carried inside every Signal-encrypted envelope.
/// Three kinds: a chat message (with a client-generated id), and
/// delivered/read receipts referencing earlier chat-message ids.
///
/// Receipts are E2E-encrypted exactly like chat messages — the relay sees
/// only opaque ciphertext either way and cannot tell a receipt from a
/// message, let alone which message was read. Receipt semantics exist
/// only on the two devices.
class WirePayload {
  WirePayload._(
    this.kind, {
    this.id,
    this.text,
    this.ids = const [],
    this.mediaId,
    this.mediaType,
    this.fileName,
    this.mimeType,
    this.keyB64,
    this.nonceB64,
    this.sizeBytes,
    this.durationMs,
    this.groupId,
    this.groupName,
    this.memberIds = const [],
    this.adminId,
    this.memberId,
    this.groupKeyDistB64,
    this.profileDisplayName,
    this.profileBio,
    this.replyToId,
  });

  /// [replyToId] (v1.1): the msg_id of the message being replied to/
  /// quoted, or null for an ordinary message. Just a reference — the
  /// quoted text itself is NOT re-sent; the recipient resolves it against
  /// their own copy of that earlier message (which they must already
  /// have, having sent or received it) when rendering.
  factory WirePayload.chat(String text, {String? replyToId}) => WirePayload._(
      WireKind.chat, id: newMessageId(), text: text, replyToId: replyToId);

  factory WirePayload.delivered(List<String> messageIds) =>
      WirePayload._(WireKind.delivered, ids: messageIds);

  factory WirePayload.read(List<String> messageIds) =>
      WirePayload._(WireKind.read, ids: messageIds);

  /// v1.1: "delete for everyone" -- tells the recipient to tombstone
  /// their copy of these msg_ids too. Only ever sent for messages you
  /// yourself sent (see AppState.deleteMessage) -- there's nothing
  /// stopping a modified client from sending one for someone else's
  /// message id, but the recipient only acts on it locally (see
  /// LocalDatabase.tombstoneMessages), so at worst a malicious peer can
  /// make their OWN messages disappear from your view, never yours.
  factory WirePayload.deleted(List<String> messageIds) =>
      WirePayload._(WireKind.deleted, ids: messageIds);

  /// Feature B: the whole payload carried through the Signal-encrypted
  /// channel is just this small key+metadata bundle — the attachment's
  /// actual (much larger) ciphertext bytes travel separately over HTTP
  /// (see MediaService), never through the Double Ratchet directly. See
  /// media_service.dart's docstring for why.
  factory WirePayload.media({
    required String mediaId,
    required String mediaType,
    required String fileName,
    required String mimeType,
    required String keyB64,
    required String nonceB64,
    required int sizeBytes,
    int? durationMs,
  }) =>
      WirePayload._(
        WireKind.media,
        id: newMessageId(),
        mediaId: mediaId,
        mediaType: mediaType,
        fileName: fileName,
        mimeType: mimeType,
        keyB64: keyB64,
        nonceB64: nonceB64,
        sizeBytes: sizeBytes,
        durationMs: durationMs,
      );

  /// Sent 1:1 (through SignalService.encrypt, same as everything else in
  /// this file except actual group chat text) whenever the sender wants
  /// the recipient to see their profile — see AppState's trigger points
  /// (adding/naming a contact, editing your own profile). The photo (if
  /// any) reuses Feature B's media pipeline exactly like WirePayload
  /// .media does: [photoMediaId]/[photoKeyB64]/[photoNonceB64] reference
  /// an encrypted blob already uploaded via MediaService, decrypted only
  /// by whoever receives this message. The server never sees a name, a
  /// bio, or photo bytes — only more opaque ciphertext, indistinguishable
  /// from any other message.
  factory WirePayload.profileShare({
    String? displayName,
    String? bio,
    String? photoMediaId,
    String? photoKeyB64,
    String? photoNonceB64,
  }) =>
      WirePayload._(
        WireKind.profileShare,
        profileDisplayName: displayName,
        profileBio: bio,
        mediaId: photoMediaId,
        keyB64: photoKeyB64,
        nonceB64: photoNonceB64,
      );

  // --- Feature D: group control messages ----------------------------------
  // All sent 1:1 (through SignalService.encrypt, the existing pairwise
  // Double Ratchet channel), never group-encrypted — see signal_service
  // .dart's group-messaging docstring for why. One factory per action;
  // AppState._onIncoming reacts to each (update local group state, and
  // for membership changes, redistribute/rotate sender keys — see that
  // method).

  /// Admin → a new member (covers both group creation and a later add):
  /// the full roster as of now, plus the admin's own sender-key
  /// distribution so the new member can decrypt the admin's messages
  /// immediately. Every OTHER existing member independently sends their
  /// own [groupKeyDistribution] once they learn (via [groupMemberAdded])
  /// that this member joined — Sender Keys are per-sender, one
  /// distribution can't cover the whole group.
  factory WirePayload.groupInvite({
    required String groupId,
    required String groupName,
    required List<String> memberIds,
    required String adminId,
    required String groupKeyDistB64,
  }) =>
      WirePayload._(
        WireKind.groupInvite,
        groupId: groupId,
        groupName: groupName,
        memberIds: memberIds,
        adminId: adminId,
        groupKeyDistB64: groupKeyDistB64,
      );

  /// Member → member: "here's my sender key for this group." Sent to a
  /// newly-added member by every existing member (triggered by receiving
  /// [groupMemberAdded]), and to the whole current roster after a
  /// [rotateGroupSenderKey]-driven forward-secrecy rotation.
  factory WirePayload.groupKeyDistribution({
    required String groupId,
    required String groupKeyDistB64,
  }) =>
      WirePayload._(WireKind.groupKeyDistribution,
          groupId: groupId, groupKeyDistB64: groupKeyDistB64);

  /// Admin → existing members: a new member joined. Recipients add
  /// [memberId] to their local roster and respond with their own
  /// [groupKeyDistribution] directly to that member.
  factory WirePayload.groupMemberAdded({
    required String groupId,
    required String memberId,
  }) =>
      WirePayload._(WireKind.groupMemberAdded, groupId: groupId, memberId: memberId);

  /// Admin → remaining members: [memberId] was removed. Recipients drop
  /// them from the roster and rotate+redistribute their own sender key
  /// (forward secrecy — see signal_service.dart's rotateGroupSenderKey).
  factory WirePayload.groupMemberRemoved({
    required String groupId,
    required String memberId,
  }) =>
      WirePayload._(WireKind.groupMemberRemoved, groupId: groupId, memberId: memberId);

  factory WirePayload.groupRenamed({required String groupId, required String groupName}) =>
      WirePayload._(WireKind.groupRenamed, groupId: groupId, groupName: groupName);

  /// A leaving member → every remaining member (self-initiated leave —
  /// same rotation treatment as [groupMemberRemoved]).
  factory WirePayload.groupLeft({required String groupId}) =>
      WirePayload._(WireKind.groupLeft, groupId: groupId);

  final WireKind kind;

  /// Chat/media: this message's id (what receipts refer back to).
  final String? id;

  /// Chat only: the message text.
  final String? text;

  /// Receipts only: the chat-message ids being acknowledged.
  final List<String> ids;

  // Media only — see WirePayload.media's docstring.
  final String? mediaId;
  final String? mediaType;
  final String? fileName;
  final String? mimeType;
  final String? keyB64;
  final String? nonceB64;
  final int? sizeBytes;
  final int? durationMs;

  // Group control only — see the factories above for which fields each
  // WireKind actually uses.
  final String? groupId;
  final String? groupName;
  final List<String> memberIds;
  final String? adminId;
  final String? memberId;
  final String? groupKeyDistB64;

  // Profile sharing only — see WirePayload.profileShare's docstring. The
  // photo (if any) rides mediaId/keyB64/nonceB64 above, shared with
  // WireKind.media's fields since it's the same kind of reference.
  final String? profileDisplayName;
  final String? profileBio;

  // v1.1 reply/quote — chat only. See WirePayload.chat's docstring.
  final String? replyToId;

  String encode() => jsonEncode(switch (kind) {
        WireKind.chat => {
            'kind': 'chat',
            'id': id,
            'text': text,
            if (replyToId != null) 'replyTo': replyToId,
          },
        WireKind.delivered => {'kind': 'delivered', 'ids': ids},
        WireKind.read => {'kind': 'read', 'ids': ids},
        WireKind.deleted => {'kind': 'deleted', 'ids': ids},
        WireKind.media => {
            'kind': 'media',
            'id': id,
            'mediaId': mediaId,
            'mediaType': mediaType,
            'fileName': fileName,
            'mimeType': mimeType,
            'key': keyB64,
            'nonce': nonceB64,
            'size': sizeBytes,
            if (durationMs != null) 'durationMs': durationMs,
          },
        WireKind.groupInvite => {
            'kind': 'groupInvite',
            'groupId': groupId,
            'groupName': groupName,
            'memberIds': memberIds,
            'adminId': adminId,
            'keyDist': groupKeyDistB64,
          },
        WireKind.groupKeyDistribution => {
            'kind': 'groupKeyDistribution',
            'groupId': groupId,
            'keyDist': groupKeyDistB64,
          },
        WireKind.groupMemberAdded => {
            'kind': 'groupMemberAdded',
            'groupId': groupId,
            'memberId': memberId,
          },
        WireKind.groupMemberRemoved => {
            'kind': 'groupMemberRemoved',
            'groupId': groupId,
            'memberId': memberId,
          },
        WireKind.groupRenamed => {
            'kind': 'groupRenamed',
            'groupId': groupId,
            'groupName': groupName,
          },
        WireKind.groupLeft => {'kind': 'groupLeft', 'groupId': groupId},
        WireKind.profileShare => {
            'kind': 'profileShare',
            if (profileDisplayName != null) 'displayName': profileDisplayName,
            if (profileBio != null) 'bio': profileBio,
            if (mediaId != null) 'photoMediaId': mediaId,
            if (keyB64 != null) 'photoKey': keyB64,
            if (nonceB64 != null) 'photoNonce': nonceB64,
          },
      });

  /// Decodes a decrypted plaintext. Anything that isn't a recognizable
  /// payload (e.g. a message from an older client that sent bare text)
  /// is treated as a chat message with no id — displayable, but not
  /// acknowledgeable.
  static WirePayload decode(String plaintext) {
    try {
      final map = jsonDecode(plaintext);
      if (map is Map<String, dynamic>) {
        switch (map['kind']) {
          case 'chat':
            return WirePayload._(WireKind.chat,
                id: map['id'] as String?,
                text: (map['text'] as String?) ?? '',
                replyToId: map['replyTo'] as String?);
          case 'delivered':
            return WirePayload._(WireKind.delivered,
                ids: (map['ids'] as List).cast<String>());
          case 'read':
            return WirePayload._(WireKind.read,
                ids: (map['ids'] as List).cast<String>());
          case 'deleted':
            return WirePayload._(WireKind.deleted,
                ids: (map['ids'] as List).cast<String>());
          case 'media':
            return WirePayload._(
              WireKind.media,
              id: map['id'] as String?,
              mediaId: map['mediaId'] as String?,
              mediaType: map['mediaType'] as String?,
              fileName: map['fileName'] as String?,
              mimeType: map['mimeType'] as String?,
              keyB64: map['key'] as String?,
              nonceB64: map['nonce'] as String?,
              sizeBytes: map['size'] as int?,
              durationMs: map['durationMs'] as int?,
            );
          case 'groupInvite':
            return WirePayload._(
              WireKind.groupInvite,
              groupId: map['groupId'] as String?,
              groupName: map['groupName'] as String?,
              memberIds: (map['memberIds'] as List).cast<String>(),
              adminId: map['adminId'] as String?,
              groupKeyDistB64: map['keyDist'] as String?,
            );
          case 'groupKeyDistribution':
            return WirePayload._(
              WireKind.groupKeyDistribution,
              groupId: map['groupId'] as String?,
              groupKeyDistB64: map['keyDist'] as String?,
            );
          case 'groupMemberAdded':
            return WirePayload._(
              WireKind.groupMemberAdded,
              groupId: map['groupId'] as String?,
              memberId: map['memberId'] as String?,
            );
          case 'groupMemberRemoved':
            return WirePayload._(
              WireKind.groupMemberRemoved,
              groupId: map['groupId'] as String?,
              memberId: map['memberId'] as String?,
            );
          case 'groupRenamed':
            return WirePayload._(
              WireKind.groupRenamed,
              groupId: map['groupId'] as String?,
              groupName: map['groupName'] as String?,
            );
          case 'groupLeft':
            return WirePayload._(WireKind.groupLeft, groupId: map['groupId'] as String?);
          case 'profileShare':
            return WirePayload._(
              WireKind.profileShare,
              profileDisplayName: map['displayName'] as String?,
              profileBio: map['bio'] as String?,
              mediaId: map['photoMediaId'] as String?,
              keyB64: map['photoKey'] as String?,
              nonceB64: map['photoNonce'] as String?,
            );
        }
      }
    } catch (_) {
      // fall through to legacy handling
    }
    return WirePayload._(WireKind.chat, text: plaintext);
  }
}

enum WireKind {
  chat,
  delivered,
  read,
  deleted,
  media,
  groupInvite,
  groupKeyDistribution,
  groupMemberAdded,
  groupMemberRemoved,
  groupRenamed,
  groupLeft,
  profileShare,
}

const String _idAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Random 16-char message id, generated client-side per chat message.
String newMessageId({Random? random}) {
  final rng = random ?? Random.secure();
  return List.generate(16, (_) => _idAlphabet[rng.nextInt(_idAlphabet.length)])
      .join();
}
