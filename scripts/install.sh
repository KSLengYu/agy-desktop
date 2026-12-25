#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_SRC="${REPO_DIR}/plugin"
PLUGIN_DST="${HOME}/.gemini/config/plugins/agy-desktop"

bash "${SCRIPT_DIR}/build.sh"

echo "[install] Installing plugin to ${PLUGIN_DST}..."
mkdir -p "${PLUGIN_DST}"
rm -rf "${PLUGIN_DST:?}/"*
cp -R "${PLUGIN_SRC}/." "${PLUGIN_DST}/"
chmod +x "${PLUGIN_DST}/scripts/mcp-server.mjs"

echo "[install] Validating JSON manifests..."
/usr/local/bin/node -e '
  const fs = require("fs");
  const p = process.argv[1];
  JSON.parse(fs.readFileSync(p + "/plugin.json", "utf8"));
  JSON.parse(fs.readFileSync(p + "/mcp_config.json", "utf8"));
  console.log("  plugin.json & mcp_config.json valid");
' "${PLUGIN_DST}"

echo "[install] Done. Plugin directory: ${PLUGIN_DST}"
