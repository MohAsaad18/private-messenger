# Amaan on iOS

Status: **experimental.** The project builds on GitHub's macOS runners.
It has not been run on a physical iPhone yet.

## Getting a build

Every push that touches `mobile/` runs the **iOS build** workflow
(Actions tab). Its artifact, `amaan-ios-unsigned`, contains
`amaan-unsigned.ipa`. Artifacts require a signed-in GitHub user to
download.

## Installing it on an iPhone

iPhones only run signed apps. Options:

| Route | Cost | Needs a Mac | Catch |
|---|---|---|---|
| Sideload with Sideloadly or AltStore (both run on Windows) using your own Apple ID | Free | No | Expires after 7 days and must be re-signed; no push notifications |
| Build and run from Xcode with a free Apple ID | Free | Yes | Same 7-day limit |
| Apple Developer Program → TestFlight / App Store | USD 99/year | No, if signing is added to CI | App Review; encryption export-compliance questions |

Sideloading tools ask for your Apple ID. Consider a separate Apple ID
made for this.

## What differs from Android

| Feature | iOS today |
|---|---|
| Messages, groups, media, voice messages | Expected to work; untested on device |
| Voice calls while the app is open | Expected to work; untested on device |
| Push notifications | Not set up. Needs a paid developer account, an APNs key uploaded to Firebase, `ios/Runner/GoogleService-Info.plist` and the Push Notifications capability |
| Ringing for calls while the app is closed | **Not supported.** iOS requires PushKit + CallKit, which this app does not implement |

## Bundle id

`com.amaan.messenger`, the same as Android's application id.
