#!/usr/bin/env bash
# Atajo para el móvil. Solo acepta un paquete local, nunca un archivo de instrucciones.
set -euo pipefail
dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# Conservar el mismo bloqueo entre los dos procesos. Una segunda sesión
# no puede sustituir el inventario justo antes de generar el informe.
lab=${REA_LAB:-/workspace/lab}
[[ -d "$lab" && ! -L "$lab" && "$lab/" != */private/* ]] ||
  { echo "Directorio del laboratorio no válido." >&2; exit 1; }
exec 9< "$lab"
flock -n 9 || { echo "No se pudo bloquear el laboratorio." >&2; exit 1; }
export REA_SESSION_LOCK=9
bash "$dir/analyze-apk.sh" "$@"
exec bash "$dir/run-agent-report.sh"
