#!/usr/bin/env bash
# =============================================================================
#  start.sh — Arranque diario del laboratorio REA (un solo comando).
#
#  Re-arma las herramientas (reutilizando el modelo, sin re-descargarlo),
#  carga el entorno en tu terminal y te deja listo para analizar.
#
#  IMPORTANTE: úsalo con 'source', NO con 'bash':
#      source /workspace/start.sh
#  (así el entorno queda cargado en la terminal donde estás)
# =============================================================================

# Modelo que tienes desplegado (abliterado, con tool-calling). Cambia la línea
# solo si usas otro. Si tienes clave de Venice, ésta manda sobre el local.
REA_MODEL="${MODEL:-brianmatzelle/qwen3-coder-heretic:30b}"

# Carpeta donde viven estos scripts (para localizar analyze-apk.sh y AGENTS.md).
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

echo "==> Armando el laboratorio REA (reutiliza el modelo; no lo vuelve a bajar)..."
echo "    Si el pod venía DETENIDO, esto tarda ~5 min. Si ya estaba armado, pocos segundos."
MODEL="$REA_MODEL" bash /workspace/rea-lab.sh

if [ -f /etc/profile.d/rea-lab.sh ]; then
  # shellcheck source=/dev/null
  source /etc/profile.d/rea-lab.sh
  [ -n "$REA_LAB" ] && cd "$REA_LAB"

  # --- Instalar scripts del pipeline de APK (SIN Skills de OpenCode) ----------
  # Copia los scripts a /workspace (si se ejecuta desde el repo) y AGENTS.md al LAB.
  for f in AGENTS.md analyze-apk.sh run-agent-report.sh agent_prompt.txt generate-report.py; do
    src="$SELF_DIR/$f"; dst="/workspace/$f"
    [ -f "$src" ] && [ "$src" != "$dst" ] && [ -w /workspace ] && cp -f "$src" "$dst" 2>/dev/null || true
  done
  chmod +x /workspace/analyze-apk.sh /workspace/run-agent-report.sh /workspace/generate-report.py 2>/dev/null || true
  # AGENTS.md donde OpenCode lo lee (el LAB), para que NUNCA use Skills ni build_computer.
  for a in /workspace/AGENTS.md "$SELF_DIR/AGENTS.md"; do
    [ -f "$a" ] && [ -n "${REA_LAB:-}" ] && [ -w "${REA_LAB:-/nonexistent}" ] && { cp -f "$a" "$REA_LAB/AGENTS.md" 2>/dev/null; break; }
  done

  # Comandos cortos: nexus-analyze (bash determinista) y nexus-report (agente -> final.md)
  _install_cmd(){  # $1=comando  $2=script.sh
    local found=""
    for c in "/workspace/$2" "$SELF_DIR/$2" "${REA_LAB:-/workspace/lab}/$2"; do
      [ -f "$c" ] && { found="$c"; break; }
    done
    [ -n "$found" ] || return 0
    if [ -w /usr/local/bin ] 2>/dev/null; then
      printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$found" > "/usr/local/bin/$1"
      chmod +x "/usr/local/bin/$1"
    fi
    alias "$1=bash '$found'"   # también en esta sesión, por si /usr/local/bin no es escribible
  }
  _install_cmd nexus-analyze analyze-apk.sh
  _install_cmd nexus-report  run-agent-report.sh

  echo
  echo "============================================================"
  echo "  LABORATORIO REA LISTO"
  echo "  Modelo ..... $REA_MODEL"
  echo "  Carpeta .... ${REA_LAB:-/workspace/lab}  (deja aquí tus binarios)"
  echo "------------------------------------------------------------"
  echo "  Analizar un APK (SIN Skills de OpenCode):"
  echo "    1) Pon el .apk/.xapk/.apks en ${REA_LAB:-/workspace/lab}"
  echo "    2) nexus-analyze            # bash determinista -> reports/apk_report.md + *.txt"
  echo "    3) nexus-report             # agente -> reports/final.md (informe final)"
  echo "    4) cat ${REA_LAB:-/workspace/lab}/reports/final.md"
  echo
  echo "  Analizar un binario nativo con el agente:"
  echo "    opencode run \"Analiza 'archivo' con REA: formato, entry point"
  echo "     y qué hace, con la evidencia.\""
  echo
  echo "  Al terminar, para DEJAR DE PAGAR:  RunPod -> Stop"
  echo "============================================================"
else
  echo "!! No se cargó el entorno (/etc/profile.d/rea-lab.sh no existe)."
  echo "   Revisa que el armado terminara bien:  bash /workspace/rea-lab.sh --check"
fi
