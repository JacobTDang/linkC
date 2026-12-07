#!/bin/bash
# Rebuilds the vendored Sucrase bundle that linkC mods use to strip TypeScript types:
#   Sources/LinkCKit/Mods/Resources/sucrase.js          one self-contained IIFE, global `sucrase`
#   Sources/LinkCKit/Mods/Resources/sucrase.LICENSE.txt  the licenses of everything inside it
# Inputs are pinned in scripts/vendor-sucrase/ (package.json + package-lock.json: Sucrase 3.35.1,
# esbuild 0.28.2 and every package between), so the same inputs give the same bytes.
# Usage: ./scripts/vendor-sucrase.sh           rewrite the vendored files
#        ./scripts/vendor-sucrase.sh --check   fail if the vendored files differ from a fresh build
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INPUTS="$ROOT/scripts/vendor-sucrase"
DEST="$ROOT/Sources/LinkCKit/Mods/Resources"
MODE="${1:-write}"
[[ "$MODE" == "write" || "$MODE" == "--check" ]] || { echo "usage: $(basename "$0") [--check]" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp "$INPUTS/package.json" "$INPUTS/package-lock.json" "$INPUTS/entry.js" "$WORK/"
cd "$WORK"

npm ci --ignore-scripts --no-audit --no-fund >/dev/null
npx --yes esbuild entry.js --bundle --format=iife --global-name=sucrase --platform=neutral \
    --main-fields=module,main --target=es2020 --minify --legal-comments=none \
    --metafile=meta.json --outfile=sucrase.js >/dev/null

# The licenses of every package esbuild bundled, Sucrase's first.
node -e '
const fs = require("fs");
const meta = JSON.parse(fs.readFileSync("meta.json", "utf8"));
const names = new Set();
for (const file of Object.keys(meta.inputs)) {
  const m = file.match(/node_modules\/((?:@[^\/]+\/)?[^\/]+)/);
  if (m) names.add(m[1]);
}
const ordered = ["sucrase", ...[...names].filter(n => n !== "sucrase").sort()];
let out = "Bundled into sucrase.js by scripts/vendor-sucrase.sh.\n";
for (const name of ordered) {
  const pkg = JSON.parse(fs.readFileSync(`node_modules/${name}/package.json`, "utf8"));
  const licenseFile = fs.readdirSync(`node_modules/${name}`).find(f => /^licen[sc]e(\.|$)/i.test(f));
  if (!licenseFile) throw new Error(`${name} ships no license file`);
  out += `\n${"=".repeat(72)}\n${name} ${pkg.version} (${pkg.license})\n${"=".repeat(72)}\n\n`;
  out += fs.readFileSync(`node_modules/${name}/${licenseFile}`, "utf8").trimEnd() + "\n";
}
fs.writeFileSync("sucrase.LICENSE.txt", out);
'

if [[ "$MODE" == "--check" ]]; then
    cmp -s sucrase.js "$DEST/sucrase.js" || { echo "ERROR: $DEST/sucrase.js differs from a fresh build." >&2; exit 1; }
    cmp -s sucrase.LICENSE.txt "$DEST/sucrase.LICENSE.txt" || { echo "ERROR: $DEST/sucrase.LICENSE.txt differs from a fresh build." >&2; exit 1; }
    echo "Vendored Sucrase matches a fresh build."
else
    mkdir -p "$DEST"
    cp sucrase.js sucrase.LICENSE.txt "$DEST/"
    echo "Wrote $DEST/sucrase.js and sucrase.LICENSE.txt"
fi
