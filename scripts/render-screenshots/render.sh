#!/bin/bash
# Render the README screenshots and diagrams (docs/images/*.png) offline from the real VSplitUI views.
# Uses synthetic display data only — never reads real displays or user config.
# Usage: scripts/render-screenshots/render.sh [OUTDIR]   (default: docs/images)
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT=${1:-docs/images}
mkdir -p "$OUT"
swift run -c release render-screenshots "$OUT"
