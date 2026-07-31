import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../validation.dart';

/// Contact detail / profile view. Shows two distinct things, clearly
/// separated: [peer]'s own self-reported profile (name/photo/bio, received
/// peer-to-peer over the Signal-encrypted channel — see WirePayload
/// .profileShare — never fetched from or stored by the server), and your
/// own private local nickname/photo/note for them (never transmitted
/// anywhere, same as before — see ProfileScreen's docstring). Also shows
/// presence data the backend actually tracks (online/last-seen — see
/// GET /presence/{user_id} in main.py).
class ContactDetailScreen extends StatefulWidget {
  const ContactDetailScreen({super.key, required this.peer});

  final String peer;

  @override
  State<ContactDetailScreen> createState() => _ContactDetailScreenState();
}

class _ContactDetailScreenState extends State<ContactDetailScreen> {
  late final TextEditingController _nameController;
  late final TextEditingController _noteController;
  String? _photoPath;

  bool? _online;
  String? _lastSeenIso;
  Timer? _presenceTimer;

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    _nameController = TextEditingController(text: state.displayNameFor(widget.peer) ?? '');
    _noteController = TextEditingController(text: state.contactNote(widget.peer) ?? '');
    _photoPath = state.contactPhotoPath(widget.peer);
    _pollPresence();
    _presenceTimer = Timer.periodic(const Duration(seconds: 15), (_) => _pollPresence());
    // Once per screen-open, not on the presence timer's 15s cadence —
    // unlike presence this can involve downloading+decrypting a photo,
    // too heavy to repeat that often. See AppState.fetchContactProfile.
    unawaited(state.fetchContactProfile(widget.peer));
  }

  @override
  void dispose() {
    _presenceTimer?.cancel();
    _nameController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _pollPresence() async {
    final serverUrl = context.read<AppState>().serverUrl;
    try {
      final resp = await http
          .get(Uri.parse('$serverUrl/presence/${widget.peer}'))
          .timeout(const Duration(seconds: 5));
      if (!mounted || resp.statusCode != 200) return;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      setState(() {
        _online = data['online'] as bool?;
        _lastSeenIso = data['last_seen'] as String?;
      });
    } catch (_) {
      // Best-effort — presence just stays "unknown" (see build()) on any
      // network hiccup, never an error shown to the user.
    }
  }

  Future<void> _pickPhoto() async {
    final loc = AppLocalizations.of(context)!;
    final source = await showDialog<ImageSource>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.profilePhotoPickTitle),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(loc.commonCancel),
          ),
        ],
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: Text(loc.profilePhotoPickCamera),
              onTap: () => Navigator.of(dialogContext).pop(ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(loc.profilePhotoPickGallery),
              onTap: () => Navigator.of(dialogContext).pop(ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    final picked = await ImagePicker().pickImage(source: source, imageQuality: 85);
    if (picked == null || !mounted) return;

    final state = context.read<AppState>();
    final dirPath = await state.profilePhotosDir();
    final dir = Directory(dirPath);
    if (!await dir.exists()) await dir.create(recursive: true);
    final dest = p.join(dirPath, '${widget.peer}${p.extension(picked.path)}');
    await File(picked.path).copy(dest);
    if (!mounted) return;
    setState(() => _photoPath = dest);
  }

  void _save() {
    final loc = AppLocalizations.of(context)!;
    final name = _nameController.text.trim();
    final error = validateDisplayName(name, loc) ?? validateBio(_noteController.text.trim(), loc);
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    final state = context.read<AppState>();
    state.addContact(widget.peer, displayName: name.isEmpty ? null : name);
    state.setContactAnnotations(
      widget.peer,
      photoPath: _photoPath,
      note: _noteController.text.trim().isEmpty ? null : _noteController.text.trim(),
    );
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(loc.contactDetailSaveButton)));
  }

  Future<void> _toggleBlock() async {
    final loc = AppLocalizations.of(context)!;
    final state = context.read<AppState>();
    final blocked = state.isBlocked(widget.peer);
    if (!blocked) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(loc.contactDetailBlockConfirmTitle),
          content: Text(loc.contactDetailBlockConfirmContent),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(loc.commonCancel),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(loc.contactDetailBlockButton),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    state.setBlocked(widget.peer, !blocked);
    if (mounted) setState(() {});
  }

  String _formatLastSeen(AppLocalizations loc) {
    if (_online == true) return loc.contactDetailOnlineNow;
    final iso = _lastSeenIso;
    if (iso == null) return loc.contactDetailLastSeenUnknown;
    final seen = DateTime.tryParse(iso);
    if (seen == null) return loc.contactDetailLastSeenUnknown;
    final diff = DateTime.now().toUtc().difference(seen.toUtc());
    final String relative;
    if (diff.inMinutes < 1) {
      relative = '<1m';
    } else if (diff.inHours < 1) {
      relative = '${diff.inMinutes}m';
    } else if (diff.inDays < 1) {
      relative = '${diff.inHours}h';
    } else {
      relative = '${diff.inDays}d';
    }
    return loc.contactDetailLastSeen(relative);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.watch<AppState>();
    final blocked = state.isBlocked(widget.peer);
    final photoPath = _photoPath;
    final theirs = state.theirProfile(widget.peer);
    final theyShared =
        theirs.displayName != null || theirs.bio != null || theirs.photoPath != null;

    return Scaffold(
      appBar: AppBar(title: Text(loc.contactDetailTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(loc.contactDetailTheirProfileTitle,
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.divider),
            ),
            child: theyShared
                ? Row(
                    children: [
                      Container(
                        width: 56,
                        height: 56,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: c.surfaceAlt,
                          shape: BoxShape.circle,
                          image: theirs.photoPath == null
                              ? null
                              : DecorationImage(
                                  image: FileImage(File(theirs.photoPath!)), fit: BoxFit.cover),
                        ),
                        child: theirs.photoPath != null
                            ? null
                            : Icon(Icons.person_outline, color: c.primary),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (theirs.displayName != null)
                              Text(theirs.displayName!,
                                  style: Theme.of(context).textTheme.titleSmall),
                            if (theirs.bio != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: Text(theirs.bio!,
                                    style: TextStyle(fontSize: 12, color: c.textMuted)),
                              ),
                          ],
                        ),
                      ),
                    ],
                  )
                : Text(
                    loc.contactDetailTheirProfileNotShared,
                    style: TextStyle(fontSize: 12, color: c.textMuted),
                  ),
          ),
          const SizedBox(height: 24),
          Center(
            child: GestureDetector(
              onTap: _pickPhoto,
              child: Stack(
                children: [
                  Container(
                    width: 88,
                    height: 88,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: c.surfaceAlt,
                      shape: BoxShape.circle,
                      border: Border.all(color: c.gold, width: 2),
                      image: photoPath == null
                          ? null
                          : DecorationImage(
                              image: FileImage(File(photoPath)), fit: BoxFit.cover),
                    ),
                    child: photoPath != null
                        ? null
                        : Icon(Icons.person_outline, size: 36, color: c.primary),
                  ),
                  Positioned(
                    bottom: 0,
                    right: 0,
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
                      child: Icon(Icons.edit, size: 16, color: c.background),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.circle, size: 10,
                    color: _online == true ? Colors.green : c.textMuted),
                const SizedBox(width: 6),
                Text(_formatLastSeen(loc), style: TextStyle(color: c.textMuted, fontSize: 12)),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Text(
            loc.contactDetailLocalOnlyNotice,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: c.textMuted),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _nameController,
            decoration: InputDecoration(labelText: loc.contactDetailYourNicknameLabel),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _noteController,
            maxLength: 160,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: loc.contactDetailNoteLabel,
              hintText: loc.contactDetailNoteHint,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(onPressed: _save, child: Text(loc.contactDetailSaveButton)),
          const SizedBox(height: 24),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: blocked ? c.primary : c.maroon,
              side: BorderSide(color: blocked ? c.primary : c.maroon),
            ),
            onPressed: _toggleBlock,
            icon: Icon(blocked ? Icons.check_circle_outline : Icons.block),
            label: Text(blocked ? loc.contactDetailUnblockButton : loc.contactDetailBlockButton),
          ),
        ],
      ),
    );
  }
}
