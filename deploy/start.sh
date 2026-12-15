#!/usr/bin/env bash
# Cargar con source para conservar el PATH y REA_LAB en esta terminal.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  echo "Usa: source start.sh [--local|--android]" >&2
  exit 2
fi

_rea_start_session() {
  local dir profile bin tool tmp script
  dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 1
  for script in install-aapt2.sh analiza.sh analyze-apk.sh apk_inventory.py lab_reports.py run-agent-report.sh generate-report.py AGENTS.md; do
    [[ -s "$dir/$script" ]] || { echo "Falta $script. Instala deploy/ completo." >&2; return 1; }
  done

  if (( $# > 1 )); then echo "Se admite un solo modo de arranque." >&2; return 2; fi
  case ${1:-} in
    --local|--android) export REA_LAB="${REA_LAB:-/workspace/lab}" ;;
    "")
      profile=${REA_PROFILE:-/etc/profile.d/rea-lab.sh}
      [[ $profile == /*/rea-lab.sh ]] || { echo "Ruta de perfil no válida." >&2; return 1; }
      REA_PROFILE="$profile" bash "$dir/rea-lab.sh" || return 1
      [[ -s "$profile" && ! -L "$profile" ]] || { echo "Falta el perfil de REA." >&2; return 1; }
      # shellcheck source=/dev/null
      source "$profile" || return 1
      ;;
    *) echo "Uso: source start.sh [--local|--android]" >&2; return 2 ;;
  esac

  for tool in python3 unzip grep strings flock; do
    command -v "$tool" >/dev/null || { echo "Falta $tool." >&2; return 1; }
  done
  python3 -I -c 'import sys; sys.exit(sys.version_info < (3,10))' ||
    { echo "Se requiere Python 3.10 o posterior." >&2; return 1; }
  if [[ ${1:-} == --android ]]; then
    bash "$dir/install-aapt2.sh" || return 1
  elif [[ -z ${1:-} ]] && ! command -v aapt2 >/dev/null; then
    bash "$dir/install-aapt2.sh" || echo "Aviso: AAPT2 opcional no disponible." >&2
  fi
  [[ ${REA_LAB:-} == /* && $REA_LAB != / && ! -L $REA_LAB ]] ||
    { echo "REA_LAB debe ser un directorio absoluto del laboratorio." >&2; return 1; }
  bin="$HOME/.local/share/rea-lab/bin"
  mkdir -p -- "$REA_LAB" "$bin" || return 1
  if [[ ! -e "$REA_LAB/AGENTS.md" && ! -L "$REA_LAB/AGENTS.md" ]]; then
    cp -n -- "$dir/AGENTS.md" "$REA_LAB/AGENTS.md" || return 1
  fi
  # Instalar lanzadores cortos también para procesos de fondo. Los propios
  # scripts pueden residir en un volumen sin permiso de ejecución.
  for tool in nexus-analyze nexus-report nexus-run; do
    case $tool in
      nexus-analyze) script=analyze-apk.sh ;;
      nexus-report) script=run-agent-report.sh ;;
      nexus-run) script=analiza.sh ;;
    esac
    tmp=$(mktemp "$bin/.cmd.XXXXXXXX") || return 1
    if ! printf '#!/usr/bin/env bash\nexec bash %q "$@"\n' "$dir/$script" > "$tmp" ||
       ! chmod 700 "$tmp" || ! mv -Tf -- "$tmp" "$bin/$tool"; then
      rm -f -- "$tmp"
      return 1
    fi
    # Quitar alias obsoletos de versiones anteriores del laboratorio.
    unalias "$tool" 2>/dev/null || true
  done
  case ":$PATH:" in *":$bin:"*) ;; *) export PATH="$bin:$PATH" ;; esac
  hash -r
  cd -- "$REA_LAB" || return 1
  echo "Listo. Con el APK en esta carpeta ejecuta: nexus-run"
}
_rea_start_session "$@"
