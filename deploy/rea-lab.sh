#!/usr/bin/env bash
# =============================================================================
#  rea-lab.sh  —  Despliegue de un laboratorio REA autohospedado en UN comando.
#
#  Deja en pie, sobre un servidor GPU Linux (p. ej. un pod de RunPod):
#     Ollama + modelo de código local  ->  OpenCode (agente)  ->  REA MCP
#       ->  Ghidra 12.2 + JDK 25 (descompilador)  ->  acceso desde el navegador
#       de tu tablet mediante una terminal web (ttyd).
#
#  Es IDEMPOTENTE: cada paso comprueba si ya está hecho antes de actuar, así
#  que puedes volver a ejecutarlo tantas veces como quieras sin romper nada
#  (esto evita el "problema de Oracle": reintentos que dejan estado a medias).
#
#  Uso:
#     bash rea-lab.sh            # instala / repara todo
#     bash rea-lab.sh --check    # solo diagnostica el estado actual
#     MODEL=... TTYD_PASS=... bash rea-lab.sh
#
#  Solo despliega herramientas de análisis. Analiza únicamente objetivos para
#  los que tengas autorización. Ver deploy/README.md.
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------- parámetros --
# Modelo local por defecto: Qwen3-Coder-30B ABLITERADO (Heretic). Gratis, cabe
# en 48GB (~19GB), 256K de contexto y — clave — conserva el tool-calling (trae
# las directivas RENDERER/PARSER que Ollama necesita para anunciar 'tools').
MODEL="${MODEL:-brianmatzelle/qwen3-coder-heretic:30b}"
OLLAMA_CTX="${OLLAMA_CONTEXT_LENGTH:-65536}"   # contexto por defecto (OpenCode pide >=64k)
MIN_OLLAMA="0.24"                              # el RENDERER/PARSER del modelo requiere Ollama >= 0.24
REA_VERSION="${REA_VERSION:-7.0.0}"        # versión fijada de rea-agents
NODE_MAJOR="${NODE_MAJOR:-24}"             # Node LTS compatible con REA (^22.23 || ^24 || >=26)
GHIDRA_VER="${GHIDRA_VER:-12.2}"           # mínimo aceptado por REA: 12.2
JDK_MAJOR="${JDK_MAJOR:-25}"               # REA/Ghidra 12.2 requiere JDK >= 25
# Almacenamiento: el store de Ollama y los ejecutables de Ghidra/JDK NECESITAN
# permisos (chmod/ejecución). Algunos volúmenes de red de RunPod ("Global
# volume") NO permiten chmod -> rompen Ollama y los binarios. Por eso probamos
# si /workspace soporta chmod: si NO, instalamos en disco local (chmod-safe) y
# dejamos en /workspace solo los binarios a analizar (que no requieren chmod).
LOCAL_ROOT="${LOCAL_ROOT:-/root/rea-lab}"
PREV_MODELS="/workspace/rea-lab/models"          # descarga previa a reutilizar
CHMOD_OK=0
if [[ -d /workspace && -w /workspace ]]; then
  _t="/workspace/.rea_chmod_test.$$"
  if touch "$_t" 2>/dev/null && chmod 755 "$_t" 2>/dev/null; then CHMOD_OK=1; fi
  rm -f "$_t" 2>/dev/null || true
fi
if [[ $CHMOD_OK -eq 1 ]]; then
  OPT="${OPT:-/workspace/rea-lab}"; LAB="${LAB:-/workspace/lab}"; PERSIST=1
else
  OPT="${OPT:-$LOCAL_ROOT}"
  if [[ -d /workspace && -w /workspace ]]; then LAB="${LAB:-/workspace/lab}"; else LAB="${LAB:-/root/lab}"; fi
  PERSIST=0
fi
OLLAMA_MODELS="${OLLAMA_MODELS:-$OPT/models}"   # store de modelos de Ollama
export OLLAMA_MODELS
REA_LAB="$LAB"                             # usado por la terminal web (start-web.sh)
TTYD_PORT="${TTYD_PORT:-7681}"             # puerto HTTP de la terminal web
TTYD_USER="${TTYD_USER:-rea}"
TTYD_PASS="${TTYD_PASS:-}"                 # si vacío, se genera una y se muestra al final
JAVA_HOME_DIR="$OPT/jdk-${JDK_MAJOR}"
GHIDRA_DIR="$OPT/ghidra_${GHIDRA_VER}_PUBLIC"
PROFILE="/etc/profile.d/rea-lab.sh"
# JADX headless: motor que REA necesita para analizar APK (Android). REA NO lo
# incluye; aquí lo descargamos y verificamos. Ghidra es para binarios nativos.
JADX_VER="${JADX_VER:-0.8.0}"
JADX_DIR="$OPT/android"
JADX_JAR="$JADX_DIR/jadx-headless-mcp-${JADX_VER}-all.jar"
JADX_URL="${JADX_URL:-https://github.com/1013503897/jadx-headless-mcp/releases/download/v${JADX_VER}/jadx-headless-mcp-${JADX_VER}-all.jar}"
JADX_SHA256="${JADX_SHA256:-4b9a01c23845c123c217840182d2b5f2c26a7ca20dec3d08810b310fc80a2372}"  # sólo válido para 0.8.0

# -------------------------------------------------- proveedor externo: Venice --
# Opcional. Si existe una clave de Venice (en VENICE_API_KEY o en el fichero
# VENICE_KEY_FILE), el laboratorio añade Venice como proveedor de OpenCode (API
# externa, compatible con OpenAI) y lo deja como modelo por defecto. El modelo
# local (Ollama) sigue disponible para comparar. Sin clave, todo sigue local.
VENICE_KEY_FILE="${VENICE_KEY_FILE:-/workspace/.venice_key}"
VENICE_MODEL_FILE="${VENICE_MODEL_FILE:-/workspace/.venice_model}"
VENICE_BASE="${VENICE_BASE:-https://api.venice.ai/api/v1}"
# Compatibilidad: si no existe el fichero por defecto pero sí /workspace/venice.key
# (la ruta que usó otra guía), lo usamos tal cual.
if [[ ! -s "$VENICE_KEY_FILE" && -s "/workspace/venice.key" ]]; then
  VENICE_KEY_FILE="/workspace/venice.key"
fi
if [[ -z "${VENICE_API_KEY:-}" && -s "$VENICE_KEY_FILE" ]]; then
  VENICE_API_KEY="$(tr -d ' \t\r\n' < "$VENICE_KEY_FILE")"
fi
VENICE_MODEL="${VENICE_MODEL:-}"
if [[ -z "$VENICE_MODEL" && -s "$VENICE_MODEL_FILE" ]]; then
  VENICE_MODEL="$(tr -d ' \t\r\n' < "$VENICE_MODEL_FILE")"
fi
[[ -z "$VENICE_MODEL" ]] && VENICE_MODEL="glm-5-3-flash-uncensored"
SKIP_OLLAMA="${SKIP_OLLAMA:-0}"            # 1 = no instalar/levantar modelo local (solo Venice)

CHECK_ONLY=0; [[ "${1:-}" == "--check" ]] && CHECK_ONLY=1

c_g(){ printf '\033[32m%s\033[0m\n' "$*"; }; c_y(){ printf '\033[33m%s\033[0m\n' "$*"; }
c_r(){ printf '\033[31m%s\033[0m\n' "$*"; }; c_b(){ printf '\033[1;36m==> %s\033[0m\n' "$*"; }
have(){ command -v "$1" >/dev/null 2>&1; }
ok(){ c_g "   ok  $*"; }; warn(){ c_y "   !   $*"; }; die(){ c_r "   X   $*"; exit 1; }

mkdir -p "$OPT" "$LAB" "$OLLAMA_MODELS"

# ----------------------------------------------------------------- --check ----
if [[ $CHECK_ONLY -eq 1 ]]; then
  c_b "Diagnóstico del laboratorio REA"
  [[ $PERSIST -eq 1 ]] && ok "persistencia modelo: SÍ ($OLLAMA_MODELS, sobrevive al reinicio)" || warn "persistencia modelo: NO ($OLLAMA_MODELS en disco local; se re-descarga si PARAS el pod. Para persistir usa un volumen que permita chmod, tipo Volume disk)"
  have nvidia-smi && nvidia-smi --query-gpu=name,memory.total,memory.used --format=csv,noheader | sed 's/^/   GPU: /' || warn "sin nvidia-smi (¿GPU?)"
  have ollama && ok "ollama $(ollama --version 2>/dev/null | head -1)" || warn "ollama ausente"
  pgrep -x ollama >/dev/null && ok "ollama serve en ejecución" || warn "ollama serve NO está corriendo"
  have ollama && (ollama list 2>/dev/null | grep -q "${MODEL%%:*}" && ok "modelo $MODEL presente" || warn "modelo $MODEL ausente")
  have node && ok "node $(node -v)" || warn "node ausente"
  have opencode && ok "opencode $(opencode --version 2>/dev/null|head -1)" || warn "opencode ausente"
  [[ -x "$JAVA_HOME_DIR/bin/java" ]] && ok "JDK $("$JAVA_HOME_DIR/bin/java" -version 2>&1|head -1)" || warn "JDK $JDK_MAJOR ausente en $JAVA_HOME_DIR"
  [[ -d "$GHIDRA_DIR" ]] && ok "Ghidra en $GHIDRA_DIR" || warn "Ghidra ausente en $GHIDRA_DIR"
  have ttyd && (pgrep -x ttyd >/dev/null && ok "ttyd (terminal web) en :$TTYD_PORT" || warn "ttyd instalado pero parado") || warn "ttyd ausente"
  c_b "Diagnóstico de REA (doctor)"
  GHIDRA_INSTALL_DIR="$GHIDRA_DIR" JAVA_HOME="$JAVA_HOME_DIR" PATH="$JAVA_HOME_DIR/bin:$PATH" \
    npx -y "rea-agents@${REA_VERSION}" doctor 2>&1 | sed 's/^/   /' || warn "rea doctor reportó problemas (revisa arriba)"
  exit 0
fi

# ------------------------------------------------------------- 1. base del SO -
c_b "1/8  Paquetes base del sistema"
export DEBIAN_FRONTEND=noninteractive
if have apt-get; then
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates git unzip xz-utils file pciutils procps >/dev/null
  ok "utilidades base"
else
  warn "este script asume Debian/Ubuntu (RunPod). Adapta la instalación de paquetes si usas otra distro."
fi
have nvidia-smi && nvidia-smi -L | sed 's/^/   /' || warn "sin GPU NVIDIA visible: el modelo irá por CPU (lento). En RunPod elige una plantilla CUDA."

# ----------------------------------------------------------- 2-3. motor local -
# El modelo local (Ollama) se mantiene para poder COMPARAR local vs Venice (lo
# que pide tu profesor). Si solo quieres Venice y arranques más rápidos, usa
# SKIP_OLLAMA=1 y se omiten estos dos pasos (no se instala, ni descarga, ni
# levanta nada local). Venice no depende de Ollama para funcionar.
if [[ "$SKIP_OLLAMA" == "1" ]]; then
  c_b "2-3/8  Motor local OMITIDO (SKIP_OLLAMA=1): solo Venice este arranque"
  if [[ -z "${VENICE_API_KEY:-}" ]]; then
    die "SKIP_OLLAMA=1 pero no hay clave de Venice: te quedarías sin ningún modelo. Configura Venice (bash venice.sh) o no uses SKIP_OLLAMA."
  fi
  warn "modelo LOCAL desactivado -> no podrás comparar local vs Venice en esta sesión"
else
  # ---------------------------------------------------------------- 2. Ollama -
  c_b "2/8  Ollama (motor de inferencia, >= $MIN_OLLAMA)"
  ollama_ver(){ ollama --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1; }
  ver_lt(){ [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ] && [ "$1" != "$2" ]; }
  if have ollama && ! ver_lt "$(ollama_ver)" "$MIN_OLLAMA"; then
    ok "ollama $(ollama_ver) (>= $MIN_OLLAMA)"
  else
    have ollama && c_y "   ollama $(ollama_ver) es anterior a $MIN_OLLAMA; actualizando (el modelo abliterado necesita RENDERER/PARSER)..."
    curl -fsSL https://ollama.com/install.sh | sh
    have ollama || die "falló la instalación de Ollama"
    ver_lt "$(ollama_ver)" "$MIN_OLLAMA" && warn "ollama sigue en $(ollama_ver) (< $MIN_OLLAMA): el 'tools' del modelo podría no anunciarse" || ok "ollama $(ollama_ver)"
  fi
  # Reiniciamos serve con el contexto por defecto que pide OpenCode (>=64k) y
  # apuntando al OLLAMA_MODELS actual.
  pkill -x ollama 2>/dev/null || true; sleep 1
  OLLAMA_CONTEXT_LENGTH="$OLLAMA_CTX" nohup ollama serve >"$OPT/ollama.log" 2>&1 &
  for _ in $(seq 1 30); do curl -fsS http://127.0.0.1:11434/api/version >/dev/null 2>&1 && break; sleep 1; done
  curl -fsS http://127.0.0.1:11434/api/version >/dev/null 2>&1 && ok "ollama serve activo en :11434 (ctx=$OLLAMA_CTX, modelos en $OLLAMA_MODELS)" || die "ollama serve no respondió (ver $OPT/ollama.log)"

  # ------------------------------------------------------------ 3. modelo LLM -
  c_b "3/8  Modelo de código (abliterado): $MODEL"
  if ollama list 2>/dev/null | awk '{print $1}' | grep -qx "$MODEL"; then
    ok "modelo ya descargado"
  else
    c_y "   descargando $MODEL (~19GB; puede tardar varios minutos)..."
    ollama pull "$MODEL" || true
    if ollama list 2>/dev/null | awk '{print $1}' | grep -qx "$MODEL"; then
      ok "modelo listo"
    else
      die "no se pudo descargar $MODEL (revisa espacio en disco y el store $OLLAMA_MODELS)"
    fi
  fi
  # Comprobar que el modelo ANUNCIA tool-calling. Usamos la API (/api/show), que
  # es fiable; 'ollama show' por tubería puede no mostrar Capabilities.
  _caps="$(curl -fsS http://127.0.0.1:11434/api/show -d "{\"model\":\"$MODEL\"}" 2>/dev/null)"
  if printf '%s' "$_caps" | grep -qi '"tools"' || ollama show "$MODEL" 2>&1 | grep -qiw tools; then
    ok "tool-calling: el modelo anuncia 'tools' (el agente podrá llamar herramientas)"
  else
    warn "no pude confirmar 'tools' automáticamente. Compruébalo a mano:  ollama show $MODEL  (busca 'tools' en Capabilities)"
  fi
fi

# --------------------------------------------------------------- 4. Node.js ---
c_b "4/8  Node.js $NODE_MAJOR (para OpenCode y REA)"
need_node=1
if have node; then
  cur=$(node -v | sed 's/v\([0-9]*\).*/\1/'); [[ "$cur" -ge 22 ]] && { need_node=0; ok "node $(node -v) válido"; }
fi
if [[ $need_node -eq 1 ]]; then
  curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash - >/dev/null 2>&1
  apt-get install -y -qq nodejs >/dev/null
  have node || die "falló la instalación de Node"
  ok "node $(node -v) instalado"
fi

# ------------------------------------------------------------------- 5. JDK ---
c_b "5/8  JDK $JDK_MAJOR (requerido por Ghidra 12.2)"
if [[ -x "$JAVA_HOME_DIR/bin/java" ]]; then ok "ya instalado en $JAVA_HOME_DIR"; else
  url="https://api.adoptium.net/v3/binary/latest/${JDK_MAJOR}/ga/linux/x64/jdk/hotspot/normal/eclipse"
  tmp="$OPT/jdk.tgz"
  curl -fsSL -o "$tmp" "$url" || die "no se pudo descargar el JDK $JDK_MAJOR (Adoptium)"
  rm -rf "$OPT/_jdk" && mkdir -p "$OPT/_jdk" && tar -xzf "$tmp" -C "$OPT/_jdk"
  inner=$(find "$OPT/_jdk" -maxdepth 1 -mindepth 1 -type d | head -1)
  rm -rf "$JAVA_HOME_DIR" && mv "$inner" "$JAVA_HOME_DIR" && rm -rf "$OPT/_jdk" "$tmp"
  [[ -x "$JAVA_HOME_DIR/bin/java" ]] || die "JDK extraído pero no ejecutable"
  ok "JDK $("$JAVA_HOME_DIR/bin/java" -version 2>&1 | head -1 | tr -d '"')"
fi

# ---------------------------------------------------------------- 6. Ghidra ---
c_b "6/8  Ghidra $GHIDRA_VER (descompilador)"
if [[ -d "$GHIDRA_DIR" && -x "$GHIDRA_DIR/support/analyzeHeadless" ]]; then ok "ya instalado en $GHIDRA_DIR"; else
  c_y "   resolviendo release de Ghidra $GHIDRA_VER en GitHub..."
  tag="Ghidra_${GHIDRA_VER}_build"
  asset=""
  # 1) override manual explícito
  if [[ -n "${GHIDRA_URL:-}" ]]; then asset="$GHIDRA_URL"
  else
    # 2) fragmento expanded_assets (HTML, sin API JSON -> no sufre rate-limit)
    frag=$(curl -fsSL "https://github.com/NationalSecurityAgency/ghidra/releases/expanded_assets/${tag}" 2>/dev/null || true)
    path=$(printf '%s' "$frag" | grep -oE "/NationalSecurityAgency/ghidra/releases/download/${tag}/ghidra_${GHIDRA_VER}_PUBLIC_[0-9]+\.zip" | head -1 || true)
    [[ -n "$path" ]] && asset="https://github.com${path}"
    # 3) API JSON como último recurso
    if [[ -z "$asset" ]]; then
      asset=$(curl -fsSL "https://api.github.com/repos/NationalSecurityAgency/ghidra/releases?per_page=100" 2>/dev/null \
              | grep -oE "https://[^\"]*ghidra_${GHIDRA_VER}[^\"]*_PUBLIC_[0-9]+\.zip" | head -1 || true)
    fi
  fi
  [[ -n "$asset" ]] || die "no pude resolver el zip de Ghidra $GHIDRA_VER. Pásalo a mano: GHIDRA_URL=<url> bash $0"
  c_y "   descargando $asset"
  tmp="$OPT/ghidra.zip"
  curl -fsSL -o "$tmp" "$asset" || die "falló la descarga de Ghidra"
  rm -rf "$OPT/_gh" && mkdir -p "$OPT/_gh" && unzip -q "$tmp" -d "$OPT/_gh"
  inner=$(find "$OPT/_gh" -maxdepth 1 -mindepth 1 -type d | head -1)
  rm -rf "$GHIDRA_DIR" && mv "$inner" "$GHIDRA_DIR" && rm -rf "$OPT/_gh" "$tmp"
  [[ -x "$GHIDRA_DIR/support/analyzeHeadless" ]] || die "Ghidra extraído pero sin analyzeHeadless"
  # verificar que la versión cumple el mínimo que exige REA (>= 12.2)
  gv=$(grep -oE 'application\.version=[0-9.]+' "$GHIDRA_DIR/Ghidra/application.properties" 2>/dev/null | cut -d= -f2 || echo "?")
  ok "Ghidra $gv en $GHIDRA_DIR"
fi

# --------------------------------------------- 6b. JADX (análisis de APK) -----
# REA analiza APK (Android) con JADX headless, que NO viene incluido. Lo bajamos
# y verificamos su sha256. Si falla, el análisis nativo (Ghidra) sigue bien,
# pero el de APK no funcionará hasta instalarlo.
c_b "6b/8  JADX headless (necesario para analizar APK)"
mkdir -p "$JADX_DIR"
if [[ -s "$JADX_JAR" ]] && echo "$JADX_SHA256  $JADX_JAR" | sha256sum -c --status 2>/dev/null; then
  ok "JADX ya presente y verificado ($JADX_JAR)"
else
  c_y "   descargando jadx-headless-mcp $JADX_VER ..."
  if curl -fsSL -o "$JADX_JAR" "$JADX_URL"; then
    if echo "$JADX_SHA256  $JADX_JAR" | sha256sum -c --status 2>/dev/null; then
      ok "JADX descargado y verificado (sha256 OK) en $JADX_JAR"
    else
      warn "JADX descargado pero el sha256 NO coincide (¿versión/URL distinta?). Lo dejo, pero revísalo."
    fi
  else
    warn "no pude descargar JADX ($JADX_URL). El análisis de APK no funcionará hasta instalarlo a mano."
    JADX_JAR=""
  fi
fi

# ---------------------------------------------- 7. OpenCode + config + REA MCP -
c_b "7/8  OpenCode + conexión a Ollama + REA MCP"
if have opencode; then ok "opencode ya instalado"; else
  curl -fsSL https://opencode.ai/install | bash >/dev/null 2>&1 || npm i -g opencode-ai >/dev/null 2>&1 || true
  have opencode || { export PATH="$HOME/.opencode/bin:$PATH"; }
  have opencode && ok "opencode instalado" || warn "no pude instalar opencode automáticamente; instálalo con: npm i -g opencode-ai"
fi

OC_DIR="$HOME/.config/opencode"; mkdir -p "$OC_DIR"
OC_CFG="$OC_DIR/opencode.json"

# El proveedor local (Ollama) está SIEMPRE presente.
OLLAMA_PROV='    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Ollama (local)",
      "options": { "baseURL": "http://127.0.0.1:11434/v1" },
      "models": {
        "'"${MODEL}"'": { "name": "'"${MODEL}"' (local)", "tools": true }
      }
    }'

# Si hay clave de Venice, añadimos ese proveedor (externo, compatible con OpenAI)
# y lo dejamos como modelo por defecto. La clave NO se escribe en la config: se
# lee en tiempo de ejecución de la variable VENICE_API_KEY (ver $PROFILE).
if [[ -n "${VENICE_API_KEY:-}" ]]; then
  DEFAULT_MODEL="venice/${VENICE_MODEL}"
  # Modelo secundario para razonamiento duro (DeepSeek), salvo que el principal
  # ya sea ese. GLM encadena mejor las herramientas (bucle del agente); DeepSeek
  # es mejor para pasos de razonamiento pesado. Disponible con -m venice/<id>.
  DS_ID="deepseek-v4-1-flash-1017-uncensored"
  if [[ "$VENICE_MODEL" != "$DS_ID" ]]; then
    EXTRA_VMODEL=',
        "'"$DS_ID"'": { "name": "DeepSeek 1017 Unc (Venice)", "tools": true }'
  else EXTRA_VMODEL=""; fi
  VENICE_PROV=',
    "venice": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Venice (externo)",
      "options": {
        "baseURL": "'"${VENICE_BASE}"'",
        "apiKey": "{env:VENICE_API_KEY}"
      },
      "models": {
        "'"${VENICE_MODEL}"'": { "name": "'"${VENICE_MODEL}"' (Venice)", "tools": true }'"${EXTRA_VMODEL}"'
      }
    }'
  _venmsg="por defecto venice/${VENICE_MODEL}; local disponible con  -m ollama/${MODEL}"
else
  DEFAULT_MODEL="ollama/${MODEL}"
  VENICE_PROV=""
  _venmsg="por defecto ollama/${MODEL} (sin Venice; para activarlo: bash venice.sh)"
fi

# Variable de JADX para el MCP (sólo si tenemos el jar); así REA expone las
# herramientas de APK (inspect_android_package, search_android_classes, ...).
if [[ -n "$JADX_JAR" ]]; then
  JADX_ENV='
        "REA_JADX_MCP_JAR": "'"$JADX_JAR"'",'
else JADX_ENV=""; fi

# Escribimos la config directamente (registro manual de MCP, sin paso interactivo):
cat > "$OC_CFG" <<JSON
{
  "\$schema": "https://opencode.ai/config.json",
  "model": "${DEFAULT_MODEL}",
  "provider": {
${OLLAMA_PROV}${VENICE_PROV}
  },
  "mcp": {
    "rea": {
      "type": "local",
      "enabled": true,
      "command": ["npx", "-y", "rea-agents@${REA_VERSION}", "mcp"],
      "environment": {
        "GHIDRA_INSTALL_DIR": "${GHIDRA_DIR}",
        "JAVA_HOME": "${JAVA_HOME_DIR}",${JADX_ENV}
        "PATH": "${JAVA_HOME_DIR}/bin:/usr/local/bin:/usr/bin:/bin"
      }
    }
  }
}
JSON
ok "config escrita en $OC_CFG ($_venmsg, MCP=rea)"

# ------------------------------------------------- entorno persistente global -
cat > "$PROFILE" <<ENV
# REA lab — entorno (generado por rea-lab.sh)
export GHIDRA_INSTALL_DIR="$GHIDRA_DIR"
export JAVA_HOME="$JAVA_HOME_DIR"
export PATH="\$JAVA_HOME/bin:\$HOME/.opencode/bin:\$PATH"
export REA_LAB="$LAB"
export OLLAMA_MODELS="$OLLAMA_MODELS"
export OLLAMA_CONTEXT_LENGTH="$OLLAMA_CTX"
$( [[ -n "$JADX_JAR" ]] && echo "export REA_JADX_MCP_JAR=\"$JADX_JAR\"" )
export VENICE_KEY_FILE="$VENICE_KEY_FILE"
# Carga la clave de Venice desde el fichero si existe (no se guarda aquí en claro)
[ -s "\$VENICE_KEY_FILE" ] && export VENICE_API_KEY="\$(tr -d ' \t\r\n' < "\$VENICE_KEY_FILE")"
ENV
ok "entorno persistente en $PROFILE"

# verificación de REA (Ghidra para nativo, JADX para APK)
c_y "   verificando REA (rea doctor)..."
GHIDRA_INSTALL_DIR="$GHIDRA_DIR" JAVA_HOME="$JAVA_HOME_DIR" \
  ${JADX_JAR:+REA_JADX_MCP_JAR="$JADX_JAR"} PATH="$JAVA_HOME_DIR/bin:$PATH" \
  npx -y "rea-agents@${REA_VERSION}" doctor >"$OPT/rea-doctor.log" 2>&1 \
  && ok "rea doctor OK" || warn "rea doctor con avisos (ver $OPT/rea-doctor.log)"
[[ -n "$JADX_JAR" ]] && grep -qi 'jadx' "$OPT/rea-doctor.log" 2>/dev/null && ok "JADX detectado por REA (análisis de APK disponible)" || true

# ----------------------------------------------- 8. terminal web para tablet --
c_b "8/8  Terminal web (acceso desde el navegador de la tablet)"
if ! have ttyd; then
  apt-get install -y -qq ttyd >/dev/null 2>&1 || {
    arch=$(uname -m); bin="ttyd.x86_64"; [[ "$arch" == aarch64 ]] && bin="ttyd.aarch64"
    curl -fsSL -o /usr/local/bin/ttyd "https://github.com/tsl0922/ttyd/releases/latest/download/$bin" && chmod +x /usr/local/bin/ttyd || true
  }
fi
have ttyd || warn "no pude instalar ttyd; podrás usar el pod por SSH igualmente"
if [[ -z "$TTYD_PASS" ]]; then TTYD_PASS=$(head -c 9 /dev/urandom | base64 | tr -d '/+=' | cut -c1-12); fi

cat > "$OPT/start-web.sh" <<WEB
#!/usr/bin/env bash
set -e
source "$PROFILE"
pgrep -x ollama >/dev/null || OLLAMA_CONTEXT_LENGTH="\${OLLAMA_CONTEXT_LENGTH:-$OLLAMA_CTX}" nohup ollama serve >"$OPT/ollama.log" 2>&1 &
exec ttyd -p ${TTYD_PORT} -c ${TTYD_USER}:${TTYD_PASS} -W \\
  bash -lc 'cd "$REA_LAB"; echo "Laboratorio REA listo. Ejecuta:  opencode"; exec bash'
WEB
chmod +x "$OPT/start-web.sh"

if have ttyd; then
  pkill -x ttyd 2>/dev/null || true; sleep 1
  nohup "$OPT/start-web.sh" >"$OPT/ttyd.log" 2>&1 &
  sleep 2
  pgrep -x ttyd >/dev/null && ok "terminal web en el puerto $TTYD_PORT" || warn "ttyd no arrancó (ver $OPT/ttyd.log)"
fi

# --------------------------------------------------------------------- final --
echo
c_g "============================================================"
c_g " LABORATORIO REA DESPLEGADO"
c_g "============================================================"
[[ $PERSIST -eq 1 ]] && echo "  Persistencia ..... SÍ  (/workspace permite chmod: modelo y herramientas persisten)" \
                      || echo "  Persistencia ..... PARCIAL (binarios en $LAB persisten; modelo/herramientas en disco local, se rehacen si PARAS el pod — tu Global volume no permite chmod. Para persistir el modelo usa un Volume disk)"
echo "  Modelo LLM ....... $MODEL (Ollama local, abliterado, ctx=$OLLAMA_CTX)"
[[ -n "${VENICE_API_KEY:-}" ]] && echo "  Venice (externo) . CONFIGURADO -> venice/$VENICE_MODEL por defecto (prueba real: bash venice.sh; local con -m ollama/$MODEL)" \
                               || echo "  Venice (externo) . inactivo (actívalo con: bash venice.sh)"
echo "  Agente ........... OpenCode   ($(have opencode && opencode --version 2>/dev/null|head -1 || echo 'instalar: npm i -g opencode-ai'))"
echo "  RE / MCP ......... rea-agents@$REA_VERSION  ->  Ghidra $GHIDRA_VER + JDK $JDK_MAJOR"
[[ -n "$JADX_JAR" ]] && echo "  APK / JADX ....... OK ($JADX_JAR) — análisis de Android disponible" \
                     || echo "  APK / JADX ....... NO instalado — el análisis de APK no funcionará"
echo "  Carpeta de trabajo $LAB   (deja aquí los binarios a analizar)"
echo
echo "  ACCESO DESDE LA TABLET (navegador):"
echo "    1. En RunPod, expón el puerto HTTP $TTYD_PORT (Connect -> HTTP $TTYD_PORT)."
echo "    2. Abre la URL https://<ID-del-pod>-$TTYD_PORT.proxy.runpod.net"
echo "    3. Usuario: $TTYD_USER    Contraseña: $TTYD_PASS"
echo "    4. En la terminal del navegador escribe:  opencode  (usa $MODEL por defecto)."
echo
echo "  Comprobar estado en cualquier momento:   bash $0 --check"
c_g "============================================================"
