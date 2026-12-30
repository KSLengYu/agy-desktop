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

NODE_BIN="$(command -v node || true)"
if [[ -z "${NODE_BIN}" ]]; then
  for candidate in /opt/homebrew/bin/node /usr/local/bin/node; do
    if [[ -x "${candidate}" ]]; then
      NODE_BIN="${candidate}"
      break
    fi
  done
fi
if [[ -z "${NODE_BIN}" ]]; then
  echo "[install] Error: node binary not found in PATH, /opt/homebrew/bin, or /usr/local/bin" >&2
  exit 1
fi

echo "[install] Validating JSON manifests and setting node command (${NODE_BIN})..."
"${NODE_BIN}" -e '
  const fs = require("fs");
  const [p, nodeBin] = process.argv.slice(1);
  JSON.parse(fs.readFileSync(p + "/plugin.json", "utf8"));
  const mcpPath = p + "/mcp_config.json";
  const mcp = JSON.parse(fs.readFileSync(mcpPath, "utf8"));
  if (mcp?.mcpServers?.desktop) {
    mcp.mcpServers.desktop.command = nodeBin;
    fs.writeFileSync(mcpPath, JSON.stringify(mcp, null, 2) + "\n", "utf8");
  }
  console.log("  plugin.json & mcp_config.json valid");
' "${PLUGIN_DST}" "${NODE_BIN}"

echo "[install] Done. Plugin directory: ${PLUGIN_DST}"
