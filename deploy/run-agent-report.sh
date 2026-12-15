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

cd "$LAB" || exit 1

# Quita bloques de tool-call filtrados como texto (python3 si está; si no, pasa igual).
strip_tools(){
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,re;d=sys.stdin.read();d=re.sub(r"<function=.*?</function>","",d,flags=re.S);d=re.sub(r"<tool_call>.*?</tool_call>","",d,flags=re.S);d=re.sub(r"<function=[^>]*>","",d);d=re.sub(r"</?tool_call>","",d);d=re.sub(r"</?function[^>]*>","",d);d=re.sub(r"<\|[^>]*\|>","",d);sys.stdout.write(d)' 2>/dev/null
  else
    cat
  fi
}
# Limpia ruido (ANSI, spinners, cajas, build, y tool-calls filtrados como texto).
clean_log(){ # $1=logfile  -> stdout
  sed -E 's/\x1b\[[0-9;?]*[ -/]*[@-~]//g' "$1" 2>/dev/null \
    | tr -d '\r' \
    | strip_tools \
    | grep -avE '^[[:space:]]*(⏺|⎿|●|○|◍|◌|⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷|▌|│|┃|╭|╮|╰|╯|├|└|┌|┐|┼|┤|─|━)' \
    | grep -aviE '^[[:space:]]*(building|compil|installing|downloading|fetching|loading|tool[ _-]?call|tool_use|running tool|invoking|thinking\b|esc to interrupt|press esc|tokens?:|cost:|context:|session:|model:|@ai-sdk|opencode v)' \
    | sed '/^[[:space:]]*$/{N;/^[[:space:]]*\n[[:space:]]*$/D}'
}

# ---------------------------------------------------------------------------
# MÉTODO PRINCIPAL: generate-report.py (Ollama directo, SIN tool-calling)
# ---------------------------------------------------------------------------
GENPY=""
for c in "$SELF_DIR/generate-report.py" "/workspace/generate-report.py" "$LAB/generate-report.py"; do
  [ -f "$c" ] && { GENPY="$c"; break; }
done
PYBIN="$(command -v python3 || command -v python || true)"

if [ -n "$GENPY" ] && [ -n "$PYBIN" ]; then
  c_b "==> Generando informe con Ollama directo (sin tool-calling): $GENPY"
  REA_LAB="$LAB" "$PYBIN" "$GENPY" 2>&1 | tee "$RUNLOG" || true
else
  c_y "No encuentro generate-report.py o python3; paso al método de respaldo (OpenCode)."
fi

# ---------------------------------------------------------------------------
# FALLBACK 1: OpenCode no interactivo (solo si el método principal no dejó final.md)
# ---------------------------------------------------------------------------
if [ ! -s "$FINAL" ] && have opencode; then
  c_y "==> Respaldo: lanzando OpenCode (no interactivo)..."
  MODEL_ARG=(); [ -n "${OPENCODE_MODEL:-}" ] && MODEL_ARG=(-m "$OPENCODE_MODEL")
  opencode run "${MODEL_ARG[@]}" "$(cat "$PROMPT")" >>"$RUNLOG" 2>&1 || true
fi

# ---------------------------------------------------------------------------
# FALLBACK 2: recuperar desde el log (descartando bloques <function=...>/</tool_call>)
# ---------------------------------------------------------------------------
echo
if [ -s "$FINAL" ]; then
  c_g "============================================================"
  c_g " INFORME FINAL GENERADO"
  c_g "============================================================"
  echo "  $FINAL"
  echo "  (log: $RUNLOG)"
  c_g "============================================================"
else
  c_y "No se escribió $FINAL; intento recuperarlo desde el log (limpiando tool-calls)..."
  RECOV="$(clean_log "$RUNLOG")"
  if [ -n "$(printf '%s' "$RECOV" | tr -d '[:space:]')" ]; then
    { echo "# Informe final (recuperado de la salida del agente)"; echo
      echo "> Recuperado de \`agent_run.log\` tras descartar llamadas a herramientas filtradas."
      echo "> Para regenerar limpio, revisa que Ollama responda y relanza: \`nexus-report\`."; echo
      printf '%s\n' "$RECOV"; } > "$FINAL"
    c_g "Recuperado -> $FINAL  (log: $RUNLOG)"
  else
    c_y "No hubo salida aprovechable. Revisa el log: $RUNLOG"
    c_y "Comprueba que Ollama responde:  curl -s http://localhost:11434/api/tags | head"
  fi
fi
