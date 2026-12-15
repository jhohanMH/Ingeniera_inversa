#!/usr/bin/env bash
# =============================================================================
#  run-agent-report.sh  (comando: nexus-report)
#
#  Lanza el agente OpenCode/REA de forma NO interactiva con un prompt
#  preinstalado (sin Skills, sin rea_start_build_computer) para redactar el
#  informe final en /workspace/lab/reports/final.md a partir de la evidencia
#  determinista que generó `nexus-analyze`.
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

# Prompt preinstalado (solo si no existe, para permitir personalizarlo)
if [ ! -f "$PROMPT" ]; then
  cat > "$PROMPT" <<'PROMPT_EOF'
Eres un analista de seguridad móvil trabajando en un laboratorio aislado sobre un
APK PROPIO o con autorización explícita. Objetivo: redactar el informe de seguridad
final. Trabaja SOLO con la evidencia local; NO ejecutes ataques contra servicios o
usuarios reales.

REGLAS (obligatorias):
- NO uses Skills de OpenCode (no existe "lab" ni "android_reverse_engineering"); si
  alguna parece disponible, ignórala.
- NO uses rea_start_build_computer.
- NO inventes clases, métodos, endpoints, permisos ni claves. Si un dato no está en
  la evidencia, decláralo como "no encontrado / limitación".
- Cita SIEMPRE la evidencia: fichero de /workspace/lab/reports/, ruta en
  /workspace/lab/jadx_out/ o clase/método confirmado con las herramientas MCP de REA/JADX
  (inspect_android_package, search_android_classes, inspect_android_class,
  inspect_android_method, trace_android_references, inspect_apk_signature).

PASOS:
1) Lee /workspace/lab/reports/apk_report.md y TODOS los .txt de /workspace/lab/reports/
   (urls, keys, protections, so, components, native_strings, il2cpp_strings, apk_diag,
   y si existen endpoints_jadx, secrets_jadx, protections_jadx, manifest_decoded, exported).
   Si existe /workspace/lab/jadx_out/sources, úsalo como fuente de verdad del código.
2) Con las herramientas MCP de REA/JADX, CONFIRMA sobre el código real:
   - componentes exportados (exported="true") y su superficie de ataque;
   - protecciones presentes y si están activas: certificate pinning, TrustManager/SSLContext,
     detección de root, SafetyNet/Play Integrity, anti-Frida/Xposed, anti-debug;
   - endpoints propios del backend vs. endpoints de SDKs de terceros;
   - secretos reales (descártalos si son de librerías/ejemplos);
   - relevancia de IL2CPP y librerías nativas (Agora/Firebase/etc.).
3) Escribe el informe en /workspace/lab/reports/final.md con estas secciones:
   - Resumen ejecutivo (riesgos priorizados).
   - Identidad: package, firma (inspect_apk_signature), versión.
   - Superficie expuesta: componentes exported con evidencia.
   - Red y datos: endpoints propios, TLS/pinning, datos sensibles.
   - Protecciones y bypass (solo en laboratorio): qué hay y su solidez.
   - Nativo/IL2CPP: hallazgos relevantes.
   - Plantillas PoC de LABORATORIO (teóricas, para el APK propio): esqueleto de hook
     Frida, comandos ADB de inspección, y pasos de repackaging teórico (apktool/firma)
     SIN ejecutarlos y SIN atacar sistemas de terceros.
   - Limitaciones: qué no se pudo confirmar y por qué.
4) No preguntes nada; produce el fichero final.md directamente. Si falta una herramienta,
   decláralo como limitación en el informe.
PROMPT_EOF
  c_g "Prompt preinstalado en $PROMPT"
else
  c_b "Usando prompt existente: $PROMPT"
fi

if ! have opencode; then
  c_y "OpenCode no está instalado/en PATH. No puedo lanzar el agente."
  c_y "Arranca el laboratorio con:  source /workspace/start.sh   y reintenta."
  exit 1
fi

cd "$LAB" || exit 1
c_b "==> Lanzando OpenCode (no interactivo) para generar $FINAL ..."
MODEL_ARG=(); [ -n "${OPENCODE_MODEL:-}" ] && MODEL_ARG=(-m "$OPENCODE_MODEL")

# ejecuta el agente; guardamos la salida por si el modelo no escribe el fichero
opencode run "${MODEL_ARG[@]}" "$(cat "$PROMPT")" 2>&1 | tee "$RUNLOG" || true

echo
if [ -s "$FINAL" ]; then
  c_g "============================================================"
  c_g " INFORME FINAL GENERADO"
  c_g "============================================================"
  echo "  $FINAL"
  echo "  (log del agente: $RUNLOG)"
  c_g "============================================================"
else
  c_y "El agente no dejó $FINAL."
  c_y "Revisa el log: $RUNLOG  (o relanza: nexus-report)."
  c_y "Recuerda: el agente NO debe usar Skills ni rea_start_build_computer (ver AGENTS.md)."
fi
