/// Input validation + user-id generation shared by the UI and AppState.
///
/// ## Why user ids look the way they do
///
/// User ids are GENERATED, never user-chosen: a random 20-character token
/// from [a-z0-9] (~103 bits of entropy) minted at first launch. The id is
/// the anti-spam/anti-discovery boundary of the whole system — knowing
/// someone's exact id is the only way to fetch their prekey bundle or
/// address their relay queue, the server has no search/list endpoint on
/// purpose, and prekey lookups are rate-limited. Human-friendly naming is
/// handled by a separate, purely cosmetic display name that never leaves
/// the device and is never used for lookup or as the queue name.
///
/// [validateUserId] still enforces the charset/length invariant wherever
/// an id crosses a trust boundary (the add-contact field, AppState
/// .connect) as defense in depth — a stored or pasted id that violates it
/// is corrupt or hostile, not merely unusual.
library;

import 'dart:math';

import 'l10n/generated/app_localizations.dart';

const int generatedUserIdLength = 20;
const String _idAlphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Mints a new random user id. ~103 bits of entropy — unguessable, which
/// is what makes the no-discovery model above hold.
String generateUserId({Random? random}) {
  final rng = random ?? Random.secure();
  return List.generate(
      generatedUserIdLength, (_) => _idAlphabet[rng.nextInt(_idAlphabet.length)]).join();
}

/// Feature D: mints a new random group id — same shape/entropy as
/// [generateUserId] (unguessable, same alphabet/length), deliberately
/// sharing the id-space rather than having a distinct format: a group is
/// just another opaque relay-routable address as far as the wire
/// protocol and backend are concerned (see LocalDatabase.isGroup for how
/// the app itself tells the difference — a lookup, not a naming
/// convention baked into the id).
String generateGroupId({Random? random}) => generateUserId(random: random);

final _userIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$');

/// Returns an error message, or null if [id] is a valid user id.
///
/// [loc] localizes the message for UI call sites; call sites with no
/// BuildContext (AppState's defense-in-depth checks — see class doc above)
/// omit it and get the English fallback, which is fine since a real user
/// should never see it: the UI validates first, using [loc].
String? validateUserId(String id, [AppLocalizations? loc]) {
  if (id.isEmpty) return loc?.errorUserIdRequired ?? 'User id is required';
  if (id.length < 2) {
    return loc?.errorUserIdTooShort ?? 'User id must be at least 2 characters';
  }
  if (id.length > 64) {
    return loc?.errorUserIdTooLong ?? 'User id must be at most 64 characters';
  }
  if (!_userIdPattern.hasMatch(id)) {
    return loc?.errorUserIdCharset ??
        'Only letters, digits, ".", "_", "-" allowed '
            '(must start with a letter or digit)';
  }
  return null;
}

/// Display names are cosmetic only — shown locally, never sent anywhere,
/// never used for lookup. Empty is fine.
String? validateDisplayName(String name, [AppLocalizations? loc]) {
  if (name.length > 32) {
    return loc?.errorDisplayNameTooLong ?? 'Display name must be at most 32 characters';
  }
  return null;
}

/// Feature C: own-profile bio, or a private note about a contact — both
/// purely local (never transmitted, see LocalDatabase.selfProfile /
/// .setContactAnnotations), same "cosmetic only" treatment as display
/// names above, just a longer cap to fit an actual status line.
String? validateBio(String bio, [AppLocalizations? loc]) {
  if (bio.length > 160) {
    return loc?.errorBioTooLong ?? 'Bio must be at most 160 characters';
  }
  return null;
}

/// Returns an error message, or null if [url] is a usable relay base URL.
String? validateServerUrl(String url, [AppLocalizations? loc]) {
  if (url.isEmpty) return loc?.errorServerUrlRequired ?? 'Relay server URL is required';
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !(uri.scheme == 'http' || uri.scheme == 'https') ||
      uri.host.isEmpty) {
    return loc?.errorServerUrlInvalid ?? 'Enter a full URL like http://10.0.2.2:8765';
  }
  if (uri.hasQuery || uri.hasFragment || uri.path.isNotEmpty && uri.path != '/') {
    return loc?.errorServerUrlNoPathQuery ?? 'Use just scheme://host:port — no path or query';
  }
  return null;
}
