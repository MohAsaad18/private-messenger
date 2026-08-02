# Signing key transfer — process, not the key itself

**The Android release keystore, its passwords, and `key.properties` are
deliberately NOT included anywhere in this repository or this asset
pack.** Committing a private signing key to git — even in a "private"
repo, even to a repo that's about to change hands — is a bad practice
this project won't make an exception for: git history is effectively
permanent, a repo's visibility can change, and a leaked signing key is
unrecoverable (unlike a leaked password, it can't be rotated without
losing the ability to update the existing app install base). This
document describes how the transfer actually happens instead.

## What exists today

- `mobile/android/app/*.jks` — the release keystore. Gitignored, exists
  only on the seller's machine.
- `mobile/android/key.properties` — keystore path + both passwords +
  key alias. Also gitignored, also seller-machine-only.
- Signer certificate currently shipping:
  `CN=Amaan, OU=Development, O=Amaan Messenger, L=Muscat, ST=Muscat, C=OM`,
  SHA-256 `bca36ba31d35d130957a897b98dd569eb62f0a2bc8e083619854215e20c11c9f`
  — verify this matches what you receive with:

  ```bash
  apksigner verify --print-certs app-release.apk
  ```

## Why this matters to a buyer

Android permanently ties every future update of an installed app to the
exact certificate its first version shipped with. Whoever holds this
keystore is the only party who can ever publish an update that existing
installs will accept — losing it, or not receiving it in a sale, means
the buyer can never update the app for users who already installed it;
their only path forward would be shipping a brand-new, differently-signed
app that nobody's existing install can upgrade to. **Confirm receipt of
the actual keystore file (not just the APK) before finalizing a sale
where continuity of updates for existing users matters to you.**

## Recommended transfer process

1. **Agree on a delivery channel out of band from git/GitHub** — e.g. an
   encrypted archive (age, 7-Zip AES-256, or similar) sent via a channel
   both parties already trust, or a password manager's secure-sharing
   feature (1Password, Bitwarden). Do not email the keystore or
   passwords in plaintext.
2. **Send the keystore file and `key.properties` together, but the
   decryption password separately** — a different channel than the
   archive itself (e.g. archive via file transfer, password read aloud
   on a call or sent via a disappearing-message channel). This way no
   single intercepted channel exposes both.
3. **Buyer verifies immediately upon receipt**: run the `apksigner`
   command above against a freshly-built APK using the received keystore
   and confirm the certificate fingerprint matches the one printed
   above, before completing payment/finalizing the sale.
4. **Seller deletes their copy after confirmed handoff.** Once the buyer
   confirms receipt and verification, the seller should securely delete
   the keystore and passwords from their own machine — continued
   possession by the seller after a sale is itself a liability for the
   buyer (the seller could technically still sign updates).
5. **If key continuity doesn't matter to the buyer** (e.g. they intend
   to ship this as a distinct, newly-branded app rather than continuing
   updates to the exact existing build), they can instead generate a
   fresh keystore of their own following
   [INSTALL.md](../../INSTALL.md)'s "Generate a signing key" section and
   skip this transfer entirely — simpler, but breaks update continuity
   for anyone who already has the seller's build installed.

## What IS included in this repo/asset pack

- The already-built, already-signed APK (delivered directly to the
  buyer outside git — see the note in `assets_for_sale/README.md`; a
  ~100MB+ binary exceeds GitHub's per-file limit and doesn't belong in
  git history regardless).
- Full instructions to generate a **new** keystore and build a fresh
  signed release, if the buyer prefers that path
  ([INSTALL.md](../../INSTALL.md)).
- This transfer process document.
