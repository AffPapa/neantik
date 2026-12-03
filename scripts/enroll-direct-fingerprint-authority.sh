#!/bin/zsh

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 /absolute/path/to/NeAntik.app /absolute/path/to/fingerprint-enrollment.json" >&2
  exit 64
fi

APP_PATH="$1"
OUTPUT_PATH="$2"
EXECUTABLE="$APP_PATH/Contents/MacOS/NeAntik"
RETAINED_LOG_PATH="${OUTPUT_PATH}.log"

if [[ "$APP_PATH" != /* || ! -d "$APP_PATH" || -L "$APP_PATH" ]]; then
  echo "Fingerprint enrollment requires one absolute regular app bundle." >&2
  exit 66
fi
if [[ "$OUTPUT_PATH" != /* || -e "$OUTPUT_PATH" || -L "$OUTPUT_PATH" ]]; then
  echo "Fingerprint enrollment output must be one new absolute file." >&2
  exit 65
fi
if [[ ! -x "$EXECUTABLE" || -L "$EXECUTABLE" ]]; then
  echo "Fingerprint enrollment requires the exact regular app executable." >&2
  exit 66
fi
if [[ "${NEANTIK_LOCAL_ADHOC:-0}" == "1" ]]; then
  echo "Ad-hoc builds cannot enroll a public Direct release authority." >&2
  exit 65
fi
if [[ "$(/usr/bin/stat -f '%u' /dev/console)" != "$EUID" ]]; then
  echo "Run fingerprint enrollment from the signed-in user's Terminal session." >&2
  exit 69
fi
if ! /bin/launchctl print "gui/$EUID" >/dev/null 2>&1; then
  echo "The signed-in macOS user session is unavailable." >&2
  exit 69
fi

/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"
SIGNATURE_DETAILS="$(/usr/bin/codesign -dvvv "$APP_PATH" 2>&1)"
if ! /usr/bin/grep -Fq "Authority=Developer ID Application:" \
    <<<"$SIGNATURE_DETAILS"; then
  echo "Fingerprint enrollment requires a Developer ID Application signature." >&2
  exit 65
fi
if ! /usr/bin/grep -Fq "Timestamp=" <<<"$SIGNATURE_DETAILS"; then
  echo "Fingerprint enrollment requires a trusted signing timestamp." >&2
  exit 65
fi

if [[ -e "$RETAINED_LOG_PATH" || -L "$RETAINED_LOG_PATH" ]]; then
  echo "Fingerprint enrollment log already exists; refusing overwrite." >&2
  exit 65
fi

LOG_DIRECTORY="$(/usr/bin/mktemp -d /private/tmp/neantik-fingerprint-enrollment-log-XXXXXXXX)"
LOG_PATH="$LOG_DIRECTORY/stderr.log"
(umask 077; : > "$LOG_PATH")

enrollment_status=0
# Launch through Launch Services so Keychain/Secure Enclave operations run in
# the signed-in GUI application context. Running the GUI executable as a child
# of a shell can return errSecInteractionNotAllowed even when the user session
# and signing identity are valid.
# launchd opens stderr before starting the app. Use a private directory on the
# system volume so an external candidate path cannot stop that initialization.
if /usr/bin/env \
  -u DYLD_INSERT_LIBRARIES \
  -u DYLD_LIBRARY_PATH \
  -u DYLD_FRAMEWORK_PATH \
  -u DYLD_FALLBACK_LIBRARY_PATH \
  /usr/bin/open -n -W -a "$APP_PATH" \
    --stdout /dev/null \
    --stderr "$LOG_PATH" \
    --args \
    --neantik-enroll-fingerprint-evidence \
    --output "$OUTPUT_PATH"; then
  enrollment_status=0
else
  enrollment_status=$?
fi

# Retain diagnostics next to the result after launchd closes the file. Failure
# to retain a log must not cause an already successful enrollment to be retried.
if python3 -B - "$LOG_PATH" "$RETAINED_LOG_PATH" <<'PY'
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile

source, destination = map(Path, sys.argv[1:])
with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as log:
    info = os.fstat(log.fileno())
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise ValueError("Unsafe enrollment log")
    with tempfile.NamedTemporaryFile(prefix=".neantik-enrollment-", dir=destination.parent) as output:
        shutil.copyfileobj(log, output)
        output.flush()
        os.fsync(output.fileno())
        os.link(output.name, destination, follow_symlinks=False)
PY
then
  /bin/rm -f "$LOG_PATH" && /bin/rmdir "$LOG_DIRECTORY" || true
else
  printf 'Fingerprint enrollment diagnostic log retained at %s\n' "$LOG_PATH" >&2
fi

if (( enrollment_status != 0 )); then
  echo "Secure Enclave enrollment failed; Direct release preparation stopped." >&2
  exit "$enrollment_status"
fi
if [[ ! -f "$OUTPUT_PATH" || -L "$OUTPUT_PATH" ]]; then
  echo "Secure Enclave enrollment did not create a safe public binding." >&2
  exit 65
fi

/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"
