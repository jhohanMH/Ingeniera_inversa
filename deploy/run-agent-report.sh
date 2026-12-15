#!/usr/bin/env bash
# nexus-report: solo el generador local, sin OpenCode ni recuperación desde logs.
set -euo pipefail
umask 077
unset VENICE_API_KEY TTYD_PASS
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
exec python3 -I -B "$here/generate-report.py" "$@"
