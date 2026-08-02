# Design assets

Everything here is real, shipped design material pulled directly from
the codebase — not recreated for this pack.

- **`logo_full_1024.png`** — the khatam mark on its solid teal
  (`#0E4B45`) background, 1024×1024. Used for legacy/mipmap Android
  launcher icons. Copied verbatim from
  `mobile/assets/icon/app_icon.png`.
- **`logo_mark_transparent_1024.png`** — the khatam mark alone,
  transparent background, 1024×1024, padded for Android's adaptive-icon
  safe zone. Copied verbatim from
  `mobile/assets/icon/app_icon_foreground.png`.
- **`design_tokens.json`** — every brand color (light + dark theme),
  font family, and shape token, machine-readable, extracted verbatim
  from `mobile/lib/theme/app_colors.dart` and
  `design/amaan-design-system.html`.
- **`amaan-design-system.html`** — the full interactive design system
  reference (open in a browser) the app's screens were built against:
  color tokens, typography scale, component patterns, light/dark
  toggle.

## Regenerating or modifying the logo

The logo isn't a static asset originally — it's code:
`mobile/lib/theme/khatam_logo.dart`'s `KhatamLogoPainter`, a Flutter
`CustomPainter`, is what actually renders on-screen. The two PNGs above
were rasterized from that same painter via
`mobile/tool/generate_app_icon.dart` (run with
`flutter test tool/generate_app_icon.dart` from `mobile/`). A buyer who
wants to tweak the mark's proportions, stroke width, or colors should
edit the painter and re-run that tool, then
`dart run flutter_launcher_icons` to regenerate all Android
launcher-icon densities from the new PNGs — see
[BUYER_HANDOFF.md](../../docs/BUYER_HANDOFF.md) for the full rebranding
walkthrough.

## Fonts

Cairo, Inter, and IBM Plex Mono are all open-source Google Fonts,
loaded at runtime via the `google_fonts` package (already a pubspec
dependency) — no font files to license, transfer, or bundle separately.
