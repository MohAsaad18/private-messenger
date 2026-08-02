# Sale asset pack

Supporting material for selling Amaan — referenced from
[docs/PITCH.md](../docs/PITCH.md)'s "What's included in the sale"
section.

| Folder | Contents |
|---|---|
| [`screenshots/`](screenshots/) | 10 UI mockups built from the app's real design tokens — **not live device captures**, see that folder's README for why and how to replace them with real ones before a listing goes out. |
| [`design/`](design/) | Real logo PNGs (1024×1024, both variants), the full design-system reference HTML, and a machine-readable color/typography token file. |
| [`signing/`](signing/) | The *process* for transferring the Android release signing key — not the key itself (see below for why). |

## APK

The signed release APK is **not committed to this repository** — it's
~100MB+, which exceeds GitHub's per-file limit outright, and a binary
that size doesn't belong in git history even where it would fit.
It's delivered directly to whoever needs it (buyer, evaluator) as a
file transfer outside git. To build a fresh one yourself at any time:
see [INSTALL.md](../INSTALL.md)'s "Build and install the APK" section —
reproducible from source in a few commands.

## Signing key

Same reasoning, stronger consequence: the release keystore is a private
key, not a build artifact, and private keys must never enter git history
— see [`signing/TRANSFER_INSTRUCTIONS.md`](signing/TRANSFER_INSTRUCTIONS.md)
for how it actually changes hands as part of a sale, and why a buyer
should insist on receiving it (not just the APK) if update continuity
for existing installs matters to them.
