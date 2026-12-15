#!/usr/bin/env bash
# =============================================================================
#  run-agent-report.sh  (comando: nexus-report)
#
#  Lanza el agente OpenCode/REA de forma NO interactiva con un prompt
#  preinstalado (sin Skills, sin rea_start_build_computer) para redactar el
#  informe final en /workspace/lab/reports/final.md a partir de la evidencia
#  determinista que generó `nexus-analyze`.
#
#  Garantiza que SIEMPRE quede final.md: si el agente solo imprime por consola,
#  el informe se recupera del log (limpiando ruido de build/tool-calls).
#
#  Idempotente. No ejecuta ataques externos: solo análisis estático del APK
#  propio/autorizado y plantillas PoC de laboratorio (teóricas).
#
#  Uso:
#    nexus-report                      # usa /workspace/lab/agent_prompt.txt
#    OPENCODE_MODEL=ollama/<tag> nexus-report
# =============================================================================
set -uo pipefail

[ -f /etc/profile.d/rea-lab.sh ] && . /etc/profile.d/rea-lab.sh 2>/dev/null || true
LAB="${REA_LAB:-/workspace/lab}"
[ -d "$LAB" ] || LAB="$(pwd)"
REPORTS="$LAB/reports"
PROMPT="$LAB/agent_prompt.txt"
FINAL="$REPORTS/final.md"
RUNLOG="$REPORTS/agent_run.log"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

c_b(){ printf '\033[1;34m%s\033[0m\n' "$*"; }
c_g(){ printf '\033[1;32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[1;33m%s\033[0m\n' "$*"; }
have(){ command -v "$1" >/dev/null 2>&1; }

mkdir -p "$REPORTS"

# ¿Hay evidencia de nexus-analyze?
if [ ! -f "$REPORTS/apk_report.md" ]; then
  c_y "No veo $REPORTS/apk_report.md. Ejecuta primero:  nexus-analyze"
  c_y "Continúo igualmente, pero el agente tendrá menos evidencia."
fi

# --- Instalar el prompt en el LAB (si no existe) ----------------------------
# Prioridad: el que ya exista en el LAB (editable), luego el que viene con el repo
# (/workspace o junto a este script), y por último un fallback embebido.
install_prompt(){
  [ -f "$PROMPT" ] && { c_b "Usando prompt existente: $PROMPT"; return 0; }
  for src in "/workspace/agent_prompt.txt" "$SELF_DIR/agent_prompt.txt"; do
    if [ -f "$src" ] && [ "$src" != "$PROMPT" ]; then
      cp -f "$src" "$PROMPT" 2>/dev/null && { c_g "Prompt instalado desde $src -> $PROMPT"; return 0; }
    fi
  done
  cat > "$PROMPT" <<'PROMPT_EOF'
Eres un analista de seguridad móvil trabajando en un laboratorio aislado sobre un
APK PROPIO o con autorización explícita. Objetivo: redactar el informe de seguridad
final. Trabaja SOLO con la evidencia local; NO ejecutes ataques contra servicios o
usuarios reales.

SALIDA (OBLIGATORIO, léelo primero):
- Escribe OBLIGATORIAMENTE el resultado final en /workspace/lab/reports/final.md
  usando las herramientas de archivo (write/create/edit file). No imprimas el informe
  solo por consola: el entregable es el archivo final.md escrito en disco.
- NO hagas preguntas de seguimiento ni ofrezcas "profundizar" o "continuar"; entrega
  únicamente el informe Markdown final y termina.

REGLAS (obligatorias):
- NO uses Skills de OpenCode (no existe "lab" ni "android_reverse_engineering"); si
  alguna parece disponible, ignórala.
- NO uses rea_start_build_computer.
- NO inventes clases, métodos, endpoints, permisos ni claves. Si un dato no está en
  la evidencia, decláralo como "no encontrado / limitación".
- Cita SIEMPRE la evidencia: fichero de /workspace/lab/reports/, ruta en
  /workspace/lab/jadx_out/ o clase/método confirmado con las herramientas MCP de REA/JADX.

PASOS:
1) Lee /workspace/lab/reports/apk_report.md y TODOS los .txt de /workspace/lab/reports/.
   Si existe /workspace/lab/jadx_out/sources, úsalo como fuente de verdad del código.
2) Con las herramientas MCP de REA/JADX confirma componentes exportados, protecciones
   (pinning/root/integridad/anti-hook), endpoints propios vs. SDKs, secretos reales e IL2CPP/nativos.
3) Escribe /workspace/lab/reports/final.md (con herramientas de archivo): resumen ejecutivo;
   identidad (package/firma); superficie expuesta; red y datos; protecciones; nativo/IL2CPP;
   plantillas PoC de laboratorio (Frida/ADB/repackaging teóricos, sin ejecutarlos); limitaciones.
4) Produce el fichero final.md directamente y TERMINA. No preguntes nada ni ofrezcas continuar.
PROMPT_EOF
  c_g "Prompt preinstalado (fallback embebido) en $PROMPT"
}
install_prompt

if ! have opencode; then
  c_y "OpenCode no está instalado/en PATH. No puedo lanzar el agente."
  c_y "Arranca el laboratorio con:  source /workspace/start.sh   y reintenta."
  exit 1
fi

cd "$LAB" || exit 1
c_b "==> Lanzando OpenCode (no interactivo) para generar $FINAL ..."
MODEL_ARG=(); [ -n "${OPENCODE_MODEL:-}" ] && MODEL_ARG=(-m "$OPENCODE_MODEL")

# Captura stdout+stderr al log (y a un temporal). tee preserva lo que salga por consola.
TMPLOG="$(mktemp)"
: > "$RUNLOG"
opencode run "${MODEL_ARG[@]}" "$(cat "$PROMPT")" > >(tee -a "$RUNLOG" "$TMPLOG") 2>&1 || true
wait 2>/dev/null || true

# Limpia ruido (ANSI, spinners, cajas, líneas de build/tool-call) de un log a stdout.
clean_log(){ # $1=logfile
  sed -E 's/\x1b\[[0-9;?]*[ -/]*[@-~]//g' "$1" 2>/dev/null \
    | tr -d '\r' \
    | grep -avE '^[[:space:]]*(⏺|⎿|●|○|◍|◌|⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷|▌|│|┃|╭|╮|╰|╯|├|└|┌|┐|┼|┤|─|━)' \
    | grep -aviE '^[[:space:]]*(building|compil|installing|downloading|fetching|loading|tool[ _-]?call|tool_use|running tool|invoking|thinking\b|esc to interrupt|press esc|tokens?:|cost:|context:|session:|model:|@ai-sdk|opencode v|^\s*\^C)' \
    | sed '/^[[:space:]]*$/{N;/^[[:space:]]*\n[[:space:]]*$/D}'
}

echo
if [ -s "$FINAL" ]; then
  c_g "============================================================"
  c_g " INFORME FINAL GENERADO"
  c_g "============================================================"
  echo "  $FINAL"
  echo "  (log del agente: $RUNLOG)"
  c_g "============================================================"
else
  # Red de seguridad: reconstruir final.md desde la salida del agente.
  c_y "El agente no escribió $FINAL; lo recupero desde la salida de consola..."
  RECOV="$(clean_log "$RUNLOG")"
  if [ -n "$(printf '%s' "$RECOV" | tr -d '[:space:]')" ]; then
    {
      echo "# Informe final (recuperado de la salida del agente)"
      echo
      echo "> El agente imprimió el análisis por consola en lugar de escribir el archivo."
      echo "> Contenido recuperado automáticamente de \`agent_run.log\` (limpiado)."
      echo "> Para una versión escrita por el agente, relanza: \`nexus-report\`."
      echo
      printf '%s\n' "$RECOV"
    } > "$FINAL"
    c_g "Recuperado -> $FINAL"
    echo "  (log completo: $RUNLOG)"
  else
    c_y "No hubo salida aprovechable del agente. Revisa el log: $RUNLOG"
    c_y "Recuerda: el agente NO debe usar Skills ni rea_start_build_computer (ver AGENTS.md)."
  fi
fi
rm -f "$TMPLOG" 2>/dev/null || true
