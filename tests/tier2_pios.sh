#!/usr/bin/env bash
# Backwards-compatible wrapper for Tier 2 Raspberry Pi OS Lite arm64 test.
# Delegates to tests/tier2_distros.sh with PISHRINK_DISTRO defaulting to "pios".

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PISHRINK_DISTRO="${PISHRINK_DISTRO:-pios}"
exec bash "$SCRIPT_DIR/tier2_distros.sh" "$@"
