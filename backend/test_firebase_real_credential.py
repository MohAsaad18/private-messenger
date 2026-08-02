"""One-off diagnostic: does the REAL Firebase service account credential
(read from backend/.env, gitignored, never committed — see .gitignore's
backend/.env entry) actually work, independent of Railway's environment
variable handling entirely?

This isolates exactly one variable: identical JSON content, two
different transports (this script reading a local file directly, vs.
Railway's env var UI). If this succeeds where Railway fails, the problem
is specifically how Railway is storing/passing the variable (truncation,
extra escaping, whitespace mangling), not the credential itself. If this
fails too, with the same error, the credential/JSON itself has a real
problem independent of Railway.

Does attempt a real messaging.send() (not just init) — but with a
placeholder token, since there's no real registered device token handy
here. That send is expected to fail even with a perfectly valid
credential: Firebase will reject a fake token with a distinct
"invalid registration token"-shaped error. That specific failure means
the CREDENTIAL is fine. Any other kind of error (auth/permission/
credential-shaped) means the credential itself is the problem — see the
printed guidance at the end for how to read the result.

Run: cd backend; .venv\\Scripts\\python.exe test_firebase_real_credential.py
"""
import json
from pathlib import Path

import firebase_admin
from firebase_admin import credentials, messaging

env_path = Path(__file__).parent / ".env"
if not env_path.exists():
    raise SystemExit(f"{env_path} doesn't exist")

# Unlike a simple one-line-per-variable .env (what _load_from_infra_env in
# main.py assumes), this value can legitimately span multiple physical
# lines — the raw downloaded service account JSON, pasted with its
# original formatting intact, has actual line breaks between top-level
# fields (only the private_key field's internal newlines are escaped as
# literal \n within its own string — both are valid JSON either way).
# So: find the line starting the key, then keep consuming lines until the
# next top-level KEY= line or end of file, joining with real newlines to
# reconstruct exactly what was pasted.
_key_start_re = __import__("re").compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
lines = env_path.read_text().splitlines()
raw = None
for i, line in enumerate(lines):
    if line.startswith("FIREBASE_SERVICE_ACCOUNT_JSON="):
        value_lines = [line.partition("=")[2]]
        for later in lines[i + 1:]:
            if _key_start_re.match(later):
                break
            value_lines.append(later)
        raw = "\n".join(value_lines).strip()
        break

if not raw:
    raise SystemExit(
        "FIREBASE_SERVICE_ACCOUNT_JSON not found in backend/.env — add it as a "
        "single line: FIREBASE_SERVICE_ACCOUNT_JSON=<minified JSON, no line breaks>"
    )

print(f"Found FIREBASE_SERVICE_ACCOUNT_JSON in backend/.env, length={len(raw)}")

try:
    parsed = json.loads(raw)
    print(f"JSON parses OK, keys={list(parsed.keys())}")
except json.JSONDecodeError as e:
    raise SystemExit(f"JSON parse FAILED: {e}")

try:
    cred = credentials.Certificate(parsed)
    app = firebase_admin.initialize_app(cred, name="local_real_cred_test")
    print(f"initialize_app() succeeded: project_id={app.project_id!r}")
except Exception as e:
    raise SystemExit(f"initialize_app() FAILED: {type(e).__name__}: {e}")

print("\nAttempting messaging.send() with a placeholder token (see module")
print("docstring for how to interpret the result)...")
message = messaging.Message(
    notification=messaging.Notification(title="test", body="test"),
    token="placeholder-not-a-real-device-token",
)
try:
    message_id = messaging.send(message, app=app)
    print(f"messaging.send() succeeded (unexpected!): {message_id}")
except Exception as e:
    print(f"messaging.send() failed: {type(e).__name__}: {e}")
    print("\nIf that error mentions the token/registration being invalid or not")
    print("found: GOOD — the credential itself authenticated fine, only the fake")
    print("token was rejected (expected).")
    print("If that error mentions auth, permission, invalid_grant, credentials,")
    print("or similar: the credential itself is the problem.")
finally:
    firebase_admin.delete_app(app)
