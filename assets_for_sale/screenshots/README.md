# Screenshots

**These 10 images are UI mockups, not live device screenshots.** No
Android device or emulator was available in the environment these were
produced in (the project's local AVDs had been removed earlier to free
disk space), so instead of faking captures from the running app, each
SVG here is built directly from the app's real, shipped design tokens —
the exact hex colors in `mobile/lib/theme/app_colors.dart`, the exact
font families (`Cairo`/`Inter`/`IBM Plex Mono`) the app actually uses,
and layouts that match the real screens in `mobile/lib/ui/`. Every file
carries a visible "UI MOCKUP" watermark for exactly this reason — so
nobody downstream mistakes them for genuine captures.

**Before showing these to a buyer, replace them with real screenshots**
if at all possible — `adb shell screencap` or Android Studio's screenshot
button against a running emulator/device takes minutes once one is
available, and real screenshots are meaningfully more convincing in a
sales context than mockups, however accurate. Build/run instructions:
[INSTALL.md](../../INSTALL.md).

## Contents

| File | Screen |
|---|---|
| `01_setup.svg` | First-launch setup — generated ID, server URL, connect |
| `02_chats_list.svg` | Chats/contacts list with unread badges, presence rings |
| `03_chat_1to1.svg` | 1:1 chat with Signal-Protocol-encrypted bubbles, read ticks |
| `04_media_voice.svg` | Group chat with a photo bubble and a voice-message bubble |
| `05_contact_profile.svg` | Contact profile — message/call actions, block |
| `06_incoming_call.svg` | Incoming call screen |
| `07_in_call.svg` | Active call — timer, mute, hang up |
| `08_settings.svg` | Settings — appearance, language, backup, troubleshooting |
| `09_recovery_phrase.svg` | 39-word BIP39 recovery phrase display |
| `10_arabic_rtl.svg` | Full Arabic/RTL localization |

All are plain SVG — open directly in a browser, or convert to PNG with
any vector tool (`rsvg-convert`, Inkscape, or a browser's screenshot) if
a raster format is needed for a listing.
