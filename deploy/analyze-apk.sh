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
unset REA_AAPT2
if [[ -n ${HOME:-} && -x $HOME/.local/share/rea-lab/aapt2/aapt2 ]]; then
  if bash "$dir/install-aapt2.sh" --check; then
    export REA_AAPT2="$HOME/.local/share/rea-lab/aapt2/aapt2"
  else
    export REA_AAPT2=""
    echo "Aviso: no se usará la instalación local de AAPT2 sin verificar." >&2
  fi
fi
exec python3 -I -B "$dir/apk_inventory.py" "$@"
