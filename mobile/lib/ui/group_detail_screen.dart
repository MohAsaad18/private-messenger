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

/// Feature D: member list (with presence, polled the same way
/// ContactDetailScreen does — one GET /presence/{user_id} per member),
/// admin-only add/remove/rename, local-only group photo (same treatment
/// as a contact photo — never transmitted), and Leave Group.
class GroupDetailScreen extends StatefulWidget {
  const GroupDetailScreen({super.key, required this.groupId});

  final String groupId;

  @override
  State<GroupDetailScreen> createState() => _GroupDetailScreenState();
}

class _GroupDetailScreenState extends State<GroupDetailScreen> {
  Timer? _presenceTimer;
  final Map<String, bool> _online = {};

  @override
  void initState() {
    super.initState();
    _pollPresence();
    _presenceTimer = Timer.periodic(const Duration(seconds: 15), (_) => _pollPresence());
  }

  @override
  void dispose() {
    _presenceTimer?.cancel();
    super.dispose();
  }

  Future<void> _pollPresence() async {
    final state = context.read<AppState>();
    final serverUrl = state.serverUrl;
    final members = state.groupMembers(widget.groupId).where((m) => m != state.userId);
    for (final member in members) {
      try {
        final resp = await http
            .get(Uri.parse('$serverUrl/presence/$member'))
            .timeout(const Duration(seconds: 5));
        if (!mounted || resp.statusCode != 200) continue;
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        setState(() => _online[member] = data['online'] as bool? ?? false);
      } catch (_) {
        // Best-effort — presence for that member just stays "unknown".
      }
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
    final dest = p.join(dirPath, '${widget.groupId}${p.extension(picked.path)}');
    await File(picked.path).copy(dest);
    if (!mounted) return;
    state.setGroupPhoto(widget.groupId, dest);
  }

  Future<void> _rename(String currentName) async {
    final loc = AppLocalizations.of(context)!;
    final controller = TextEditingController(text: currentName);
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.groupDetailRenameLabel),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text.trim()),
            child: Text(loc.groupDetailSaveButton),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    final error = validateDisplayName(name, loc);
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    try {
      await context.read<AppState>().renameGroup(widget.groupId, name);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _addMember() async {
    final state = context.read<AppState>();
    final existing = state.groupMembers(widget.groupId).toSet();
    final candidates = state.contacts.where((c) => !existing.contains(c)).toList();
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _ContactPickerDialog(candidates: candidates),
    );
    if (picked == null || !mounted) return;
    try {
      await context.read<AppState>().addGroupMember(widget.groupId, picked);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _removeMember(String memberId) async {
    try {
      await context.read<AppState>().removeGroupMember(widget.groupId, memberId);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _leave() async {
    final loc = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(loc.groupDetailLeaveConfirmTitle),
        content: Text(loc.groupDetailLeaveConfirmContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(loc.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.maroon),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(loc.groupDetailLeaveConfirmButton),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await context.read<AppState>().leaveGroup(widget.groupId);
    if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
  }

  String _initials(String label) =>
      label.length >= 2 ? label.substring(0, 2).toUpperCase() : label.toUpperCase();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final state = context.watch<AppState>();
    final info = state.groupInfo(widget.groupId);
    final members = state.groupMembers(widget.groupId);
    final isAdmin = state.isGroupAdmin(widget.groupId);

    if (info == null) {
      // Group was deleted (e.g. I was just removed) while this screen
      // was open — pop back rather than render a broken detail view.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (Navigator.of(context).canPop()) Navigator.of(context).pop();
      });
      return const Scaffold(body: SizedBox.shrink());
    }

    return Scaffold(
      appBar: AppBar(title: Text(loc.groupDetailTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Center(
            child: GestureDetector(
              onTap: isAdmin ? _pickPhoto : null,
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
                      image: info.photoPath == null
                          ? null
                          : DecorationImage(
                              image: FileImage(File(info.photoPath!)), fit: BoxFit.cover),
                    ),
                    child: info.photoPath != null
                        ? null
                        : Icon(Icons.groups_outlined, size: 36, color: c.primary),
                  ),
                  if (isAdmin)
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
          const SizedBox(height: 12),
          Center(
            child: GestureDetector(
              onTap: isAdmin ? () => _rename(info.name) : null,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(info.name, style: Theme.of(context).textTheme.titleLarge),
                  if (isAdmin) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.edit_outlined, size: 16, color: c.gold),
                  ],
                ],
              ),
            ),
          ),
          if (!isAdmin) ...[
            const SizedBox(height: 4),
            Center(
              child: Text(loc.groupDetailNotAdminNotice,
                  style: TextStyle(fontSize: 11, color: c.textMuted)),
            ),
          ],
          const SizedBox(height: 24),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(loc.groupDetailMembersSection, style: Theme.of(context).textTheme.titleMedium),
              if (isAdmin)
                IconButton(
                  tooltip: loc.groupDetailAddMemberTooltip,
                  icon: Icon(Icons.person_add_alt, color: c.primary),
                  onPressed: _addMember,
                ),
            ],
          ),
          for (final member in members)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(12)),
                child: Text(
                  _initials(state.displayNameFor(member) ?? loc.contactsUnknownContact),
                  style: TextStyle(color: c.primary, fontWeight: FontWeight.w700),
                ),
              ),
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      member == state.userId
                          ? loc.setupYourId
                          : (state.displayNameFor(member) ?? loc.contactsUnknownContact),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (member == info.adminId) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration:
                          BoxDecoration(color: c.gold, borderRadius: BorderRadius.circular(999)),
                      child: Text(loc.groupDetailAdminBadge,
                          style: const TextStyle(fontSize: 10, color: Colors.white)),
                    ),
                  ],
                ],
              ),
              subtitle: member == state.userId
                  ? null
                  : Row(
                      children: [
                        Icon(Icons.circle,
                            size: 8, color: _online[member] == true ? Colors.green : c.textMuted),
                      ],
                    ),
              trailing: isAdmin && member != state.userId
                  ? TextButton(
                      onPressed: () => _removeMember(member),
                      child: Text(loc.groupDetailRemoveMemberAction),
                    )
                  : null,
            ),
          const SizedBox(height: 24),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(foregroundColor: c.maroon, side: BorderSide(color: c.maroon)),
            onPressed: _leave,
            icon: const Icon(Icons.logout),
            label: Text(loc.groupDetailLeaveButton),
          ),
        ],
      ),
    );
  }
}

/// Simple single-select contact picker used by _addMember — its own
/// widget rather than reusing something from contacts_screen.dart to
/// avoid coupling that screen to a group-specific concern.
class _ContactPickerDialog extends StatelessWidget {
  const _ContactPickerDialog({required this.candidates});

  final List<String> candidates;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final state = context.watch<AppState>();
    return AlertDialog(
      title: Text(loc.groupDetailAddMemberTooltip),
      content: SizedBox(
        width: double.maxFinite,
        child: candidates.isEmpty
            ? Text(loc.createGroupNoContacts)
            : ListView.builder(
                shrinkWrap: true,
                itemCount: candidates.length,
                itemBuilder: (context, i) {
                  final peer = candidates[i];
                  return ListTile(
                    title: Text(state.displayNameFor(peer) ?? loc.contactsUnknownContact),
                    onTap: () => Navigator.of(context).pop(peer),
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(loc.commonCancel),
        ),
      ],
    );
  }
}
