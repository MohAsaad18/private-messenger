import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';

import '../l10n/generated/app_localizations.dart';
import '../media/media_service.dart';
import '../state/app_state.dart';
import '../storage/local_database.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../theme/lattice_painter.dart';
import 'contact_detail_screen.dart';
import 'media_bubble.dart';
import 'status_ticks.dart';

/// Best-effort mime type from a file extension — good enough for the
/// WireKind.media metadata field (informational only, never used to
/// decide how bytes are decrypted). Falls back to a generic binary type
/// for anything unrecognized, which is exactly what file_picker lets
/// through unfiltered (spec: "Support PDFs, docs, spreadsheets, etc.").
String _guessMimeType(String fileName) {
  const map = {
    '.pdf': 'application/pdf',
    '.doc': 'application/msword',
    '.docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    '.xls': 'application/vnd.ms-excel',
    '.xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    '.ppt': 'application/vnd.ms-powerpoint',
    '.pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    '.txt': 'text/plain',
    '.csv': 'text/csv',
    '.zip': 'application/zip',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.png': 'image/png',
  };
  return map[p.extension(fileName).toLowerCase()] ?? 'application/octet-stream';
}

/// 1:1 chat. Text goes plaintext -> SignalService.encrypt -> relay;
/// nothing readable ever crosses the wire. Delivery/read receipts ride
/// the same encrypted channel (see lib/messaging/wire_payload.dart) —
/// the server never learns anything about receipt state either.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.peer});

  final String peer;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _inputController = TextEditingController();
  bool _sending = false;

  // Feature B: voice recording state. AudioRecorder (record package) does
  // its own permission prompt on start() — no separate ask-first step
  // needed, RECORD_AUDIO is already in the manifest for calling.
  final _recorder = AudioRecorder();
  bool _recording = false;
  Duration _recordElapsed = Duration.zero;
  Timer? _recordTicker;
  String? _recordPath;

  static const _maxRecordDuration = Duration(seconds: 60);

  // v1.1: reply/quote — the message (if any) the next sent message will
  // reference. Cleared once sent, or if the user dismisses the bar.
  ChatMessage? _replyingTo;

  @override
  void initState() {
    super.initState();
    // Marks any already-received messages read and puts us in "read
    // immediately" mode for anything that arrives while this screen is up.
    context.read<AppState>().openChat(widget.peer);
  }

  @override
  void dispose() {
    context.read<AppState>().closeChat(widget.peer);
    _recordTicker?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    final replyToId = _replyingTo?.msgId;
    try {
      await context.read<AppState>().sendMessage(widget.peer, text, replyToId: replyToId);
      _inputController.clear();
      if (mounted) setState(() => _replyingTo = null);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(AppLocalizations.of(context)!.chatSendFailed(e.toString()))));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _showAttachmentSheet() async {
    final loc = AppLocalizations.of(context)!;
    final choice = await showModalBottomSheet<_AttachmentChoice>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(loc.chatAttachSheetTitle,
                  style: Theme.of(context).textTheme.titleMedium),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: Text(loc.chatAttachCamera),
              onTap: () => Navigator.of(sheetContext).pop(_AttachmentChoice.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(loc.chatAttachGallery),
              onTap: () => Navigator.of(sheetContext).pop(_AttachmentChoice.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: Text(loc.chatAttachFile),
              onTap: () => Navigator.of(sheetContext).pop(_AttachmentChoice.file),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case _AttachmentChoice.camera:
        await _pickAndSendImage(ImageSource.camera);
      case _AttachmentChoice.gallery:
        await _pickAndSendImage(ImageSource.gallery);
      case _AttachmentChoice.file:
        await _pickAndSendFile();
    }
  }

  Future<void> _pickAndSendImage(ImageSource source) async {
    final picked = await ImagePicker().pickImage(source: source);
    if (picked == null || !mounted) return;
    final rawBytes = await picked.readAsBytes();
    final compressed = await MediaService.compressImage(rawBytes);
    await _sendMediaBytes(compressed, mediaType: 'image', fileName: p.basename(picked.path),
        mimeType: 'image/jpeg');
  }

  Future<void> _pickAndSendFile() async {
    final result = await FilePicker.platform.pickFiles(withData: false);
    final picked = result?.files.single;
    if (picked?.path == null || !mounted) return;
    final bytes = await File(picked!.path!).readAsBytes();
    await _sendMediaBytes(bytes,
        mediaType: 'file', fileName: picked.name, mimeType: _guessMimeType(picked.name));
  }

  Future<void> _sendMediaBytes(
    List<int> bytes, {
    required String mediaType,
    required String fileName,
    required String mimeType,
    int? durationMs,
  }) async {
    setState(() => _sending = true);
    try {
      await context.read<AppState>().sendMedia(
            widget.peer,
            Uint8List.fromList(bytes),
            mediaType: mediaType,
            fileName: fileName,
            mimeType: mimeType,
            durationMs: durationMs,
          );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(AppLocalizations.of(context)!.chatSendFailed(e.toString()))));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _startRecording() async {
    final loc = AppLocalizations.of(context)!;
    if (!await _recorder.hasPermission()) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(loc.chatVoiceMicPermissionDenied)));
      }
      return;
    }
    final dir = await getTemporaryDirectory();
    final path = p.join(dir.path, 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a');
    await _recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
    setState(() {
      _recording = true;
      _recordElapsed = Duration.zero;
      _recordPath = path;
    });
    _recordTicker = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!mounted) return;
      setState(() => _recordElapsed += const Duration(milliseconds: 200));
      if (_recordElapsed >= _maxRecordDuration) _stopRecordingAndSend();
    });
  }

  Future<void> _stopRecordingAndSend() async {
    if (!_recording) return;
    _recordTicker?.cancel();
    final path = await _recorder.stop();
    final duration = _recordElapsed;
    setState(() {
      _recording = false;
      _recordPath = null;
    });
    if (path == null || duration.inMilliseconds < 300) return; // too short to be real
    final bytes = await File(path).readAsBytes();
    await _sendMediaBytes(bytes,
        mediaType: 'voice',
        fileName: p.basename(path),
        mimeType: 'audio/m4a',
        durationMs: duration.inMilliseconds);
  }

  Future<void> _cancelRecording() async {
    if (!_recording) return;
    final loc = AppLocalizations.of(context)!;
    // Pause the timer (not stop the recorder) while the confirm dialog is
    // up, so a "keep recording" answer resumes exactly where it left off
    // rather than losing however many seconds the dialog was open.
    _recordTicker?.cancel();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.chatVoiceDiscardConfirmTitle),
        content: Text(loc.chatVoiceDiscardConfirmContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(loc.chatVoiceDiscardConfirmButton),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      // Resume the elapsed-time ticker; the recorder itself was never
      // stopped, so recording continued uninterrupted under the dialog.
      if (mounted && _recording) {
        _recordTicker = Timer.periodic(const Duration(milliseconds: 200), (_) {
          if (!mounted) return;
          setState(() => _recordElapsed += const Duration(milliseconds: 200));
          if (_recordElapsed >= _maxRecordDuration) _stopRecordingAndSend();
        });
      }
      return;
    }
    await _recorder.stop();
    final path = _recordPath;
    if (path != null) {
      final f = File(path);
      if (await f.exists()) await f.delete();
    }
    if (mounted) {
      setState(() {
        _recording = false;
        _recordPath = null;
      });
    }
  }

  /// v1.1: long-press a bubble to reply, delete (own messages only), or
  /// save an image to the gallery. A deleted/tombstoned bubble offers
  /// nothing (nothing left to act on).
  Future<void> _showMessageActions(ChatMessage m) async {
    if (m.deleted) return;
    final loc = AppLocalizations.of(context)!;
    final canReply = m.msgId != null;
    final canDelete = m.outgoing && m.msgId != null;
    final canSaveImage = m.isMedia && m.mediaType == 'image';
    if (!canReply && !canDelete && !canSaveImage) return;

    final choice = await showModalBottomSheet<_MessageAction>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            if (canReply)
              ListTile(
                leading: const Icon(Icons.reply),
                title: Text(loc.chatReplyAction),
                onTap: () => Navigator.of(sheetContext).pop(_MessageAction.reply),
              ),
            if (canSaveImage)
              ListTile(
                leading: const Icon(Icons.download_outlined),
                title: Text(loc.chatSaveToGalleryAction),
                onTap: () => Navigator.of(sheetContext).pop(_MessageAction.saveImage),
              ),
            if (canDelete)
              ListTile(
                leading: Icon(Icons.delete_outline, color: context.colors.maroon),
                title:
                    Text(loc.chatDeleteAction, style: TextStyle(color: context.colors.maroon)),
                onTap: () => Navigator.of(sheetContext).pop(_MessageAction.delete),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case _MessageAction.reply:
        setState(() => _replyingTo = m);
      case _MessageAction.saveImage:
        await _saveImageToGallery(m);
      case _MessageAction.delete:
        await _confirmAndDelete(m);
    }
  }

  Future<void> _confirmAndDelete(ChatMessage m) async {
    final loc = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.chatDeleteConfirmTitle),
        content: Text(loc.chatDeleteConfirmContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(loc.chatDeleteConfirmButton),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await context.read<AppState>().deleteMessage(widget.peer, m);
      // If the deleted message was the pending reply target, clear it --
      // replying to a now-tombstoned message would send a dangling
      // reference the recipient can't resolve to anything meaningful.
      if (_replyingTo?.rowId == m.rowId && mounted) {
        setState(() => _replyingTo = null);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(AppLocalizations.of(context)!.chatSendFailed(e.toString()))));
      }
    }
  }

  /// v1.1: downloads+decrypts [m] if needed (same path ChatScreen already
  /// uses to display it), then copies those already-decrypted bytes into
  /// the device gallery. Works for sent images too (the local plaintext
  /// copy AppState kept when it was sent still resolves the same way).
  Future<void> _saveImageToGallery(ChatMessage m) async {
    final loc = AppLocalizations.of(context)!;
    try {
      final path = await context.read<AppState>().ensureMediaDownloaded(m);
      await Gal.putImage(path, album: 'Amaan');
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(loc.chatSavedToGallery)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(loc.chatSaveToGalleryFailed(e.toString()))));
      }
    }
  }

  String _initials(String id) =>
      id.length >= 2 ? id.substring(0, 2).toUpperCase() : id.toUpperCase();

  String _formatTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final messages = state.messagesWith(widget.peer);
    final name = state.displayNameFor(widget.peer);
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    // v1.1 reply/quote: resolves a message's replyToMsgId back to the
    // quoted message's content when rendering a bubble — built once per
    // build from the same in-memory list ChatScreen already has, no
    // extra DB query.
    final byMsgId = <String, ChatMessage>{
      for (final msg in messages)
        if (msg.msgId != null) msg.msgId!: msg,
    };
    // This is a 1:1 chat — every incoming bubble in it is from widget.peer,
    // so the header showing their display name (never the raw id, per
    // ContactsScreen's same rule) is what covers "who sent this" for the
    // whole screen; there's no per-bubble sender label to fix separately
    // since this app has no group chats.
    final label = name ?? loc.contactsUnknownContact;

    return Scaffold(
      appBar: AppBar(
        flexibleSpace: const LatticeBackground(child: SizedBox.expand()),
        title: InkWell(
          // Feature C: tap the header to view/edit this contact's local
          // photo/nickname/note, presence, and block status.
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => ContactDetailScreen(peer: widget.peer)),
          ),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c.surfaceAlt,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.gold, width: 2),
                  image: state.contactPhotoPath(widget.peer) == null
                      ? null
                      : DecorationImage(
                          image: FileImage(File(state.contactPhotoPath(widget.peer)!)),
                          fit: BoxFit.cover),
                ),
                child: state.contactPhotoPath(widget.peer) != null
                    ? null
                    : Text(
                        _initials(label),
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                              color: c.primary,
                              fontWeight: FontWeight.w700,
                            ),
                      ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: name == null
                        ? const TextStyle(fontStyle: FontStyle.italic)
                        : null),
              ),
            ],
          ),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: c.surfaceAlt,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  loc.chatEncryptionNotice,
                  style: TextStyle(fontSize: 11, color: c.textMuted),
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              reverse: true,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              itemCount: messages.length,
              itemBuilder: (context, i) {
                final m = messages[messages.length - 1 - i];
                final quoted = m.replyToMsgId == null ? null : byMsgId[m.replyToMsgId];
                return GestureDetector(
                  onLongPress: () => _showMessageActions(m),
                  child: Align(
                    // Directional, not left/right: outgoing always sits on
                    // the "end" side of the reading direction — right in
                    // LTR, left in RTL — matching how chat apps mirror in
                    // Arabic (own messages flip sides along with everything
                    // else, rather than staying visually pinned to one edge).
                    alignment: m.outgoing
                        ? AlignmentDirectional.centerEnd
                        : AlignmentDirectional.centerStart,
                    child: Column(
                      crossAxisAlignment: m.outgoing
                          ? CrossAxisAlignment.end
                          : CrossAxisAlignment.start,
                      children: [
                        Container(
                          margin: const EdgeInsets.symmetric(vertical: 2),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          constraints: BoxConstraints(
                              maxWidth: MediaQuery.of(context).size.width * 0.75),
                          decoration: BoxDecoration(
                            color: m.outgoing ? c.primary : c.surface,
                            border: m.outgoing
                                ? null
                                : Border.all(color: c.divider),
                            // Directional so the "sharp corner" tail stays on
                            // the same logical (end-for-outgoing,
                            // start-for-incoming) side after mirroring, not
                            // pinned to a physical left/right that would look
                            // wrong once the bubble itself has flipped sides.
                            borderRadius: BorderRadiusDirectional.only(
                              topStart: Radius.circular(m.outgoing ? 16 : 4),
                              topEnd: Radius.circular(m.outgoing ? 4 : 16),
                              bottomStart: const Radius.circular(16),
                              bottomEnd: const Radius.circular(16),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // v1.1: quoted-message block, shown above the
                              // reply's own content — indented/highlighted
                              // per spec, resolved from `quoted` above.
                              // Silently omitted (not an error state) if the
                              // quoted message can no longer be resolved,
                              // e.g. very old local history predating this
                              // feature.
                              if (quoted != null)
                                _QuoteBlock(quoted: quoted, outgoing: m.outgoing, peer: widget.peer),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Flexible(
                                    child: DefaultTextStyle(
                                      style:
                                          TextStyle(color: m.outgoing ? c.background : c.text),
                                      child: m.deleted
                                          ? Text(loc.chatDeletedMessage,
                                              style: TextStyle(
                                                  fontStyle: FontStyle.italic,
                                                  color: m.outgoing
                                                      ? c.background.withValues(alpha: 0.7)
                                                      : c.textMuted))
                                          : (m.isMedia
                                              ? MediaBubbleContent(message: m)
                                              : Text(m.body)),
                                    ),
                                  ),
                                  if (m.outgoing) ...[
                                    const SizedBox(width: 6),
                                    MessageStatusTicks(status: m.status),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            _formatTime(m.timestamp),
                            style: AppText.mono(context, fontSize: 9, color: c.textMuted),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_replyingTo != null && !_recording)
                    _ReplyComposeBar(
                      replyingTo: _replyingTo!,
                      peer: widget.peer,
                      onCancel: () => setState(() => _replyingTo = null),
                    ),
                  _recording
                      ? _RecordingBar(
                          elapsed: _recordElapsed,
                          max: _maxRecordDuration,
                          onCancel: _cancelRecording,
                          onStop: _stopRecordingAndSend,
                        )
                      : state.isBlocked(widget.peer)
                      ? Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                          decoration: BoxDecoration(
                            color: c.surfaceAlt,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            loc.chatBlockedNotice,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: c.textMuted, fontSize: 12),
                          ),
                        )
                      : Row(
                          children: [
                            IconButton(
                              tooltip: loc.chatAttachTooltip,
                              icon: Icon(Icons.attach_file, color: c.textMuted),
                              onPressed: _sending ? null : _showAttachmentSheet,
                            ),
                            Expanded(
                              child: TextField(
                                controller: _inputController,
                                decoration: InputDecoration(
                                  hintText: loc.chatMessageHint,
                                  fillColor: c.surfaceAlt,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(999),
                                    borderSide: BorderSide.none,
                                  ),
                                ),
                                onSubmitted: (_) => _send(),
                              ),
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              tooltip: loc.chatAttachVoice,
                              icon: Icon(Icons.mic_none, color: c.textMuted),
                              onPressed: _sending ? null : _startRecording,
                            ),
                            Container(
                              decoration: BoxDecoration(
                                color: c.primary,
                                shape: BoxShape.circle,
                              ),
                              child: IconButton(
                                onPressed: _sending ? null : _send,
                                icon: Icon(Icons.send, color: c.background),
                              ),
                            ),
                          ],
                        ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _AttachmentChoice { camera, gallery, file }

/// v1.1: long-press bottom-sheet actions offered for a message bubble —
/// see _ChatScreenState._showMessageActions.
enum _MessageAction { reply, delete, saveImage }

/// v1.1: the small quoted-message block shown above a reply's own
/// content inside its bubble — resolved from [quoted]'s (the original
/// message's) content, not re-sent over the wire (see WirePayload.chat's
/// docstring). [outgoing] is the REPLY bubble's own direction (controls
/// which side/contrast the quote block renders in, not the quoted
/// message's own direction).
class _QuoteBlock extends StatelessWidget {
  const _QuoteBlock({required this.quoted, required this.outgoing, required this.peer});

  final ChatMessage quoted;
  final bool outgoing;
  final String peer;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.read<AppState>();
    final accent = outgoing ? c.background : c.primary;
    final quotedLabel =
        quoted.outgoing ? loc.chatYou : (state.displayNameFor(peer) ?? loc.contactsUnknownContact);
    final quotedText = quoted.deleted ? loc.chatDeletedMessage : quoted.body;
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: BorderDirectional(start: BorderSide(color: accent, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(quotedLabel,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: accent)),
          Text(
            quotedText,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 12,
                fontStyle: quoted.deleted ? FontStyle.italic : FontStyle.normal,
                color: outgoing ? c.background.withValues(alpha: 0.85) : c.textMuted),
          ),
        ],
      ),
    );
  }
}

/// v1.1: shown above the input row while composing a reply — mirrors
/// [_QuoteBlock]'s content resolution but as a dismissible bar rather
/// than baked into a sent bubble.
class _ReplyComposeBar extends StatelessWidget {
  const _ReplyComposeBar({
    required this.replyingTo,
    required this.peer,
    required this.onCancel,
  });

  final ChatMessage replyingTo;
  final String peer;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.read<AppState>();
    final label = replyingTo.outgoing
        ? loc.chatYou
        : (state.displayNameFor(peer) ?? loc.contactsUnknownContact);
    final text = replyingTo.deleted ? loc.chatDeletedMessage : replyingTo.body;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: c.surfaceAlt,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Container(width: 3, height: 32, color: c.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(loc.chatReplyingToLabel(label),
                    style: TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w700, color: c.primary)),
                Text(text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: c.textMuted)),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, size: 18, color: c.textMuted),
            onPressed: onCancel,
            tooltip: loc.commonCancel,
          ),
        ],
      ),
    );
  }
}

/// Feature B: shown in place of the input row while recording a voice
/// message — elapsed time, a progress bar toward the 60s cap, cancel
/// (discard) and stop-and-send actions.
class _RecordingBar extends StatelessWidget {
  const _RecordingBar({
    required this.elapsed,
    required this.max,
    required this.onCancel,
    required this.onStop,
  });

  final Duration elapsed;
  final Duration max;
  final VoidCallback onCancel;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final seconds = elapsed.inSeconds;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: c.surfaceAlt,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: loc.chatVoiceCancelTooltip,
            icon: Icon(Icons.delete_outline, color: c.maroon),
            onPressed: onCancel,
          ),
          Icon(Icons.fiber_manual_record, color: c.maroon, size: 14),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${loc.chatVoiceRecording} 0:${seconds.toString().padLeft(2, '0')}',
              style: TextStyle(color: c.text, fontSize: 13),
            ),
          ),
          IconButton(
            tooltip: loc.chatVoiceStopTooltip,
            icon: Icon(Icons.stop_circle, color: c.primary),
            onPressed: onStop,
          ),
        ],
      ),
    );
  }
}
