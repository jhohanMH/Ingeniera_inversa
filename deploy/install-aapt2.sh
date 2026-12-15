#!/usr/bin/env bash
# Compilación estable para Linux x86-64 de Google Maven. No se necesita Java.
set -euo pipefail
umask 077
unset UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT
version=9.5.3-16666295
archive_sha=fa1014cb1431622d292ef55ba870e75882ea19987bec541698b912f446a2d08f
binary_sha=d0c30c343c61bfdc837abd02e195741dba7407bcb61ca34e037bcc1dc26ea06c
target="$HOME/.local/share/rea-lab/aapt2"
verified(){
  [[ -s $1 && -f $1 && ! -L $1 ]] && [[ $(sha256sum < "$1") == "$2  -" ]]
}
ready(){
  [[ ! -L $target && -x $target/aapt2 && -s $target/NOTICE ]] &&
    verified "$target/aapt2" "$binary_sha" && "$target/aapt2" version >/dev/null 2>&1
}
if [[ ${1:-} == --check ]]; then
  ready
  exit
fi
[[ $# == 0 && $(uname -sm) == "Linux x86_64" ]] ||
  { echo "Se requiere Linux x86-64 para esta distribución de AAPT2." >&2; exit 1; }
if ready; then
  echo "AAPT2 $version verificado."
  exit 0
fi
[[ ! -L $target ]] || exit 1
mkdir -p -- "$target"
work=$(mktemp -d "$target/.stage.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
url="https://dl.google.com/dl/android/maven2/com/android/tools/build/aapt2/$version"
curl -qfsSL --proto '=https' --proto-redir '=https' --max-time 90 --retry 2 \
  "$url/aapt2-$version-linux.jar" -o "$work/aapt2.jar"
verified "$work/aapt2.jar" "$archive_sha" || { echo "SHA-256 de AAPT2 incorrecto." >&2; exit 1; }
unzip -q "$work/aapt2.jar" aapt2 NOTICE -d "$work"
verified "$work/aapt2" "$binary_sha" || exit 1
chmod 700 "$work/aapt2"
"$work/aapt2" version >/dev/null
mv -Tf -- "$work/NOTICE" "$target/NOTICE"
mv -Tf -- "$work/aapt2" "$target/aapt2"
ready
echo "AAPT2 $version instalado y verificado."
