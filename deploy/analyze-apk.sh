#!/usr/bin/env bash
# Entrada de nexus-analyze. No cargues perfiles ni código desde el directorio del APK.
set -euo pipefail
umask 077
unset VENICE_API_KEY TTYD_PASS
dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
for cmd in python3 unzip grep strings; do
  command -v "$cmd" >/dev/null || { echo "Falta $cmd." >&2; exit 1; }
done
export LC_ALL=C
unset UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT
exec python3 -I -B "$dir/apk_inventory.py" "$@"
