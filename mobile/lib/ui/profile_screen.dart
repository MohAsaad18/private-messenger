import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/app_colors.dart';
import '../validation.dart';

/// View/edit your own profile (Feature C). Everything here — name, photo,
/// bio — is stored purely locally (see LocalDatabase.selfProfile) and is
/// NEVER sent to the server or any contact: this app's contacts only ever
/// see the local nickname *they* set for you, same as before this feature
/// existed. This screen is a private mirror, not a broadcast.
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  late final TextEditingController _nameController;
  late final TextEditingController _bioController;
  String? _photoPath;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final profile = context.read<AppState>().selfProfile;
    _nameController = TextEditingController(text: profile.displayName ?? '');
    _bioController = TextEditingController(text: profile.bio ?? '');
    _photoPath = profile.photoPath;
  }

  @override
  void dispose() {
    _nameController.dispose();
    _bioController.dispose();
    super.dispose();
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
    final dest = p.join(dirPath, 'self${p.extension(picked.path)}');
    await File(picked.path).copy(dest);
    if (!mounted) return;
    setState(() => _photoPath = dest);
  }

  Future<void> _save() async {
    final loc = AppLocalizations.of(context)!;
    final name = _nameController.text.trim();
    final bio = _bioController.text.trim();
    final error = validateDisplayName(name, loc) ?? validateBio(bio, loc);
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    setState(() => _saving = true);
    context.read<AppState>().setSelfProfile(
          displayName: name.isEmpty ? null : name,
          photoPath: _photoPath,
          bio: bio.isEmpty ? null : bio,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    Navigator.of(context).pop();
  }

  String _initials(String name) =>
      name.isEmpty ? '?' : (name.length >= 2 ? name.substring(0, 2).toUpperCase() : name.toUpperCase());

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final loc = AppLocalizations.of(context)!;
    final photoPath = _photoPath;

    return Scaffold(
      appBar: AppBar(title: Text(loc.profileTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Center(
            child: GestureDetector(
              onTap: _pickPhoto,
              child: Stack(
                children: [
                  Container(
                    width: 96,
                    height: 96,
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
                        : Text(
                            _initials(_nameController.text.trim()),
                            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                                  color: c.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                  ),
                  Positioned(
                    bottom: 0,
                    right: 0,
                    child: Tooltip(
                      message: loc.profilePhotoChangeTooltip,
                      child: Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
                        child: Icon(Icons.edit, size: 16, color: c.background),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          TextField(
            controller: _nameController,
            decoration: InputDecoration(labelText: loc.profileDisplayNameLabel),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _bioController,
            maxLength: 160,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: loc.profileBioLabel,
              hintText: loc.profileBioHint,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            loc.profileLocalOnlyNotice,
            style: TextStyle(fontSize: 12, color: c.textMuted),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(loc.profileSaveButton),
          ),
        ],
      ),
    );
  }
}
