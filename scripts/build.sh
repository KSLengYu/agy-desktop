#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_SRC="${REPO_DIR}/.build/release/AgyDesktop"
BIN_DIR="${HOME}/.agy-desktop/bin"
BIN_DST="${BIN_DIR}/AgyDesktop"

cd "${REPO_DIR}"
echo "[build] Building AgyDesktop (release)..."
swift build -c release

echo "[build] Stopping existing AgyDesktop instance (if running)..."
if pgrep -x AgyDesktop >/dev/null 2>&1; then
  pkill -x AgyDesktop || true
  for _ in $(seq 1 20); do
    pgrep -x AgyDesktop >/dev/null 2>&1 || break
    sleep 0.1
  done
  pkill -9 -x AgyDesktop >/dev/null 2>&1 || true
fi

echo "[build] Installing standalone binary to ${BIN_DST}..."
mkdir -p "${BIN_DIR}"
chmod 700 "${HOME}/.agy-desktop"
rm -f "${BIN_DST}"
cp "${BIN_SRC}" "${BIN_DST}"
chmod 755 "${BIN_DST}"

SIGNED=0
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  echo "[build] Signing with identity: ${SIGN_IDENTITY}"
  if codesign --force --sign "${SIGN_IDENTITY}" "${BIN_DST}"; then
    SIGNED=1
  else
    echo "[build] Warning: SIGN_IDENTITY '${SIGN_IDENTITY}' failed, falling back to ad-hoc (-)"
  fi
fi

if [[ "${SIGNED}" -eq 0 ]]; then
  echo "[build] Signing with ad-hoc signature (-)"
  codesign --force --sign - "${BIN_DST}"
fi

echo "[build] Verifying signature:"
codesign -dv --verbose=2 "${BIN_DST}" 2>&1 | sed 's/^/  /'
echo "[build] Done: ${BIN_DST}"
