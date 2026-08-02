# Buyer handoff guide

This is the practical guide for a buyer taking over Amaan: how to fork
it, make it yours (name/colors/logo), stand up your own backend, and
what the included 30-day support window covers. It assumes you've
already read [PITCH.md](PITCH.md) (particularly its licensing note) and
[INSTALL.md](../INSTALL.md).

## 1. Forking and taking ownership

1. If repository ownership is being transferred on GitHub directly
   (Settings → Transfer ownership on the seller's side), you'll receive
   an invite — accept it and the repo (with full history) is yours.
   Otherwise, clone it and push to a new repository you control.
2. Because the code was published under an MIT license before the sale
   (see PITCH.md's licensing note), that historical public code remains
   freely usable by anyone who already has it — nothing to do about
   that retroactively. Going forward, once you own the repository you
   can make it private and license future commits however you like;
   what you're acquiring is the working product, brand, keys, and
   support, not retroactive exclusivity over already-public code.
3. Update `LICENSE` and the license badge/mentions in `README.md` if
   you're changing the license terms going forward.

## 2. Rebranding

Everything below is a code/config change, not a rewrite — the app is
already structured to make this straightforward.

### App name

- `mobile/pubspec.yaml`: `name:`/`description:` fields (the package
  name, not user-visible, but keep it sane if you ever publish to
  pub.dev or reference it in tooling).
- `mobile/android/app/build.gradle.kts`: `namespace` and
  `applicationId` (currently `com.amaan.messenger`). **If you change
  this, you need a fresh Firebase Android app registration under the
  new applicationId** (push notifications are tied to it) — see
  INSTALL.md's push notification section. Changing `applicationId` does
  *not* require a new signing key; those are independent.
- `mobile/android/app/src/main/res/values/strings.xml` and
  `values-ar/strings.xml`: `app_name` — this is the literal text under
  the launcher icon (native Android resource, resolved before Flutter
  even starts, which is why it's not in the ARB translation files).
- The in-app wordmark itself (`mobile/lib/theme/wordmark.dart`) renders
  "Amaan" as styled text (not an image) — edit the string directly
  there. It's deliberately pinned left-to-right regardless of app
  locale (a brand mark, not translated content) — keep that behavior if
  your new name should also read consistently regardless of locale.
- Every user-facing string that mentions "Amaan" by name (tagline,
  onboarding copy) lives in `mobile/lib/l10n/app_en.arb` and
  `app_ar.arb` — search both files for the name and swap it, then
  `flutter gen-l10n` regenerates the generated Dart from the ARB source.

### Colors

`mobile/lib/theme/app_colors.dart` — `AppColors.light` and
`AppColors.dark` are two flat structs of named hex colors (background,
surface, primary, gold, maroon, text, divider, etc.). Change the hex
values; every screen reads through this one place
(`Theme.of(context).extension<AppColors>()!`), so there's no hunting
through individual screens for hardcoded colors. Cross-reference
[assets_for_sale/design/design_tokens.json](../assets_for_sale/design/design_tokens.json)
for the current full palette before you start, so you know exactly
what you're replacing.

### Logo

The khatam mark is code (`mobile/lib/theme/khatam_logo.dart`'s
`KhatamLogoPainter`, a Flutter `CustomPainter`), not a static image —
edit the painter directly if you want to keep the geometric-star concept
with different proportions/colors, or replace it with an entirely
different painter/asset if you want a different mark altogether. Either
way:

1. Edit or replace the painter (or swap in your own image asset).
2. Re-run `mobile/tool/generate_app_icon.dart`
   (`flutter test tool/generate_app_icon.dart` from `mobile/`) to
   rasterize the new mark to the two PNGs under `mobile/assets/icon/`.
3. Run `dart run flutter_launcher_icons` to regenerate every Android
   launcher-icon density plus the adaptive-icon config from those PNGs.
4. Rebuild (`flutter build apk --release`) and reinstall to see it on a
   device's home screen/app drawer.

### Fonts

`mobile/lib/theme/app_theme.dart` calls `GoogleFonts.cairo(...)` /
`GoogleFonts.inter(...)` / `GoogleFonts.ibmPlexMono(...)` at each type
style definition. Swap the method calls to any other
[Google Fonts](https://fonts.google.com) family the `google_fonts`
package supports — no font files to source or license yourself.

## 3. Deploying your own backend

Full step-by-step: [INSTALL.md](../INSTALL.md) — clone → Railway deploy
(Postgres + Redis add-ons) → point the app at your URL → build a signed
APK. If you're taking over the seller's existing live Railway/Firebase/
Metered.ca accounts rather than standing up fresh ones, that hand-off
(credentials, billing transfer) happens directly as part of the sale,
outside this repo.

## 4. Support transition plan — 30 days included

**Included, at no additional cost, for 30 days from the date of sale:**

- Direct email support (contact used for the sale) for setup/deployment
  questions — getting your fork building, your backend deployed, your
  rebrand applied.
- A walkthrough call (one, ~1 hour) covering the codebase's structure
  and any part you want explained in more depth than the written docs
  cover.
- Fixes for genuine pre-existing bugs discovered during the transition
  window — something in the delivered code that doesn't work as
  documented, not new functionality.
- Reasonable-effort response time: within 2 business days per question/
  issue raised during the window.

**Not included** (available separately by arrangement — see PITCH.md's
"Retained-development arrangement" business model option):

- New feature development.
- Ongoing maintenance or support past the 30-day window.
- Third-party service costs (Railway/Firebase/Metered.ca usage beyond
  free tiers) — these are the buyer's accounts and billing once
  transferred.
- App Store / Play Store publishing itself (guidance can be offered
  within the support window, but store review/policy compliance and any
  store-specific rework is the buyer's responsibility — this app has
  been distributed as a direct APK install to date, not through a store
  listing).
- Design work beyond what's described in "Rebranding" above (a
  completely new visual identity, not just re-coloring/re-labeling the
  existing one, is scoped as separate paid work if wanted).

After the 30-day window, the buyer owns a fully documented, working
codebase with no further dependency on the seller — everything needed
to maintain and extend it independently is in
[README.md](../README.md), [INSTALL.md](../INSTALL.md),
[architecture.md](../architecture.md), and
[docs/DEVELOPMENT.md](DEVELOPMENT.md).
