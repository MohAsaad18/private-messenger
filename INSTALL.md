# Installation & Deployment Guide

This walks through three things, in order: getting the backend running
somewhere (Railway, free tier), pointing the app at it, and building a
signed Android APK you can install on a real device. TURN (for calls
across restrictive networks) and push notifications are both optional
add-ons at the end — the app works without either, just with reduced
call reliability / no background notifications.

## Prerequisites

- [Flutter SDK](https://docs.flutter.dev/get-started/install) 3.44+ (Dart
  ≥3.4, bundled with Flutter) — install it to a path **without spaces**,
  native-assets builds break on those.
- Android SDK + build-tools + a JDK (installed automatically if you use
  Android Studio; `apksigner`/`adb` below assume the standard Android
  Studio SDK layout).
- Git.
- A free [Railway](https://railway.app) account, to host the backend.
- Optional: [Metered.ca](https://metered.ca) account (TURN relay for
  calls), [Firebase](https://console.firebase.google.com) project (push
  notifications), Docker (only needed if you want to run the backend
  locally instead of/before deploying).

## 1. Clone the repo

```bash
git clone https://github.com/MohAsaad18/private-messenger.git
cd private-messenger
```

## 2. Deploy the backend to Railway

The backend is a stateless FastAPI relay — it never stores plaintext, so
there's nothing sensitive in the deployment itself beyond the two secrets
below. It needs Postgres (prekey bundles, offline message queue) and
Redis (rate limiting, presence), both provisioned as Railway add-ons in
the same project.

1. **Push this repo to your own GitHub** if you haven't already — Railway
   deploys from a GitHub repo, not a local folder.
2. Sign in to [railway.app](https://railway.app) → **New Project** →
   **Deploy from GitHub repo** → select your fork/copy of this repo.
3. Open the new service's **Settings** and set **Root Directory** to
   `backend`. This repo also contains `mobile/` and `infra/`; without
   this, Railway's build won't find `requirements.txt`/`railway.toml`.
4. In the same project: **+ New → Database → Add PostgreSQL**, then
   **+ New → Database → Add Redis**. Railway wires `DATABASE_URL` and
   `REDIS_URL` into the backend service automatically — don't set them
   yourself.
5. On the backend service → **Variables**, add TURN credentials if you
   set up Metered.ca (step 4 below): `METERED_API_KEY`, `METERED_DOMAIN`.
   Everything else is optional (see "Push notifications" below).
6. Deploy (Railway builds automatically once connected). Watch the
   build/deploy logs for `Uvicorn running on...`.
7. Service → **Settings → Networking → Generate Domain** to get a public
   `https://<something>.up.railway.app` URL. Railway terminates TLS at
   the edge — the app talks `wss://` automatically once you give it an
   `https://` URL (see step 3 below), no extra config needed.
8. Confirm it's alive:

   ```bash
   curl https://<your-app>.up.railway.app/health
   # -> {"status":"ok"}
   ```

9. **Prevent spindown**: Railway's free tier suspends inactive services,
   which drops every open WebSocket connection. Point a free uptime
   monitor (e.g. [uptimerobot.com](https://uptimerobot.com)) at
   `GET https://<your-app>.up.railway.app/health` every 5 minutes to keep
   it warm. This is a deployment convenience, not a security setting.

### Running the backend locally instead (optional, for development)

```bash
cd infra
docker compose up -d postgres redis

cd ../backend
python -m venv .venv
# Windows: .venv\Scripts\pip install -r requirements.txt
pip install -r requirements.txt
# Windows: .venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8765
uvicorn app.main:app --host 127.0.0.1 --port 8765
```

`infra/docker-compose.yml` maps Postgres/Redis to non-default host ports;
see its comments if you need to change them. `DATABASE_URL`/`REDIS_URL`
default to matching values for local dev, so nothing else needs setting.

## 3. Point the app at your backend

Edit `mobile/lib/config.dart`:

```dart
const String defaultRelayUrl = 'https://<your-app>.up.railway.app';
```

This one constant drives the Setup screen's prefilled server field, the
WebSocket URLs for messaging/signaling, and TURN credential fetching —
nothing else needs to change.

## 4. Generate a signing key (first time only)

Android requires every release build to be signed, and requires all
future updates to use the *same* signing key forever. Generate your own:

```bash
keytool -genkeypair -v \
  -keystore mobile/android/app/release.jks \
  -alias release \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -dname "CN=YourName, OU=Development, O=YourOrg, L=YourCity, ST=YourState, C=YourCountryCode"
```

You'll be prompted for a keystore password and a key password (they can
be the same). Then create `mobile/android/key.properties` (gitignored —
never commit this):

```properties
storePassword=<the keystore password you just set>
keyPassword=<the key password you just set>
keyAlias=release
storeFile=release.jks
```

**Back up `release.jks` and `key.properties` somewhere outside this repo
right now** (password manager, encrypted cloud storage). If you lose the
keystore, you can never publish an update under the same app identity
again — Android permanently ties updates to the exact certificate the
first install shipped with. Without `key.properties` present, release
builds silently fall back to debug signing, so the build won't fail —
you just won't have a real release build until you do this.

## 5. Build and install the APK

```bash
cd mobile
flutter pub get
flutter build apk --release
```

The signed APK lands at
`mobile/build/app/outputs/flutter-apk/app-release.apk`. Verify it's
actually signed with your key (not a debug fallback):

```bash
"$ANDROID_HOME/build-tools/<version>/apksigner" verify --print-certs \
  mobile/build/app/outputs/flutter-apk/app-release.apk
# Signer #1 certificate DN should read your -dname from step 4, not a debug cert.
```

Install on a connected device or emulator:

```bash
adb install mobile/build/app/outputs/flutter-apk/app-release.apk
```

Launch it, let it generate a random user ID, and share that ID with
whoever you want to message — see the README for how contacts/messaging
work.

## 6. Verify end to end

- Install the APK on two devices, both pointing at your Railway URL.
- Add each other by user ID, send a message, confirm it delivers and
  shows as read once opened.
- Send a message to an offline contact, then bring them online —
  confirm it arrives from the offline queue.
- Place a voice call between the two devices.
- `curl https://<your-app>.up.railway.app/health` → `{"status":"ok"}`.

## Optional: TURN relay (Metered.ca)

Without this, calls still work via STUN whenever both devices can reach
each other directly; TURN is what makes calls work across restrictive
NATs/firewalls (e.g. mobile carrier networks, corporate WiFi).

1. Sign up at [metered.ca](https://metered.ca) (free tier: 20 GB/month
   TURN relay at time of writing).
2. Create a TURN app in their dashboard; note the API key and the domain
   it gives you (`your-app-name.metered.live`).
3. On the Railway backend service → Variables, set `METERED_API_KEY` and
   `METERED_DOMAIN`. `/turn_credentials` returns 503 (STUN-only fallback,
   not an error) until these are set.

## Optional: Push notifications (Firebase Cloud Messaging)

Without this, the app works fully in the foreground; you just won't get
a system notification for messages received while the app is backgrounded
or closed. Every push payload this app sends is generic
(`{"title": "New message", "body": "from someone"}`) — the backend never
has your real contact names to put in a notification, by design.

1. Create a project at
   [console.firebase.google.com](https://console.firebase.google.com),
   add an Android app with package name `com.amaan.messenger` (must match
   `applicationId` in `mobile/android/app/build.gradle.kts` exactly).
2. Download `google-services.json` → place it at
   `mobile/android/app/google-services.json`. This file is safe to commit
   (it's not a secret) and the build already expects it there.
3. Project Settings → **Service Accounts** → **Generate new private key**
   → downloads a second JSON file. This one *is* a secret — don't commit
   it. Base64-encode it and set it as a Railway variable (Railway's
   editor mangles large multi-line JSON pasted directly, so base64 first):

   ```bash
   # macOS/Linux
   base64 -w0 path/to/service-account.json
   ```
   ```powershell
   # Windows PowerShell
   [Convert]::ToBase64String([IO.File]::ReadAllBytes("path\to\service-account.json"))
   ```

   Set the result as `FIREBASE_SERVICE_ACCOUNT_JSON_B64` on the backend
   service.
4. Rebuild the release APK (step 5 above) now that
   `google-services.json` is present — this is what actually activates
   push at runtime.

## Troubleshooting

- **Native-assets/build errors mentioning a path** — make sure both the
  Flutter SDK and this repo live at paths with no spaces.
- **Emulator can't reach a locally-run backend** — use
  `http://10.0.2.2:8765`, not `localhost`, from the Android emulator.
- **Calls connect on the same WiFi but not across networks** — you
  likely haven't configured TURN (see above); STUN alone can't traverse
  every NAT type.
- More detail and the original build history: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
