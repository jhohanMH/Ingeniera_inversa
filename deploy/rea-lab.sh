#!/usr/bin/env bash
# Arranque del laboratorio REA en RunPod. Usa la terminal autenticada del pod.
#   bash rea-lab.sh          instala o reutiliza las herramientas
#   bash rea-lab.sh --check  comprueba el estado local sin instalar ni descargar
# Solo para objetivos propios o autorizados. Ver deploy/README.md.
set +x
set -euo pipefail
umask 077

have(){ command -v "$1" >/dev/null 2>&1; }
ok(){ printf '   ok  %s\n' "$*"; }
warn(){ printf '   !   %s\n' "$*" >&2; }
die(){ warn "$*"; exit 1; }
step(){ printf '\n==> %s\n' "$*"; }
CHECK_ONLY=0
if [[ $# == 1 && $1 == --check ]]; then
  CHECK_ONLY=1
elif [[ $# != 0 ]]; then
  die "Uso: bash rea-lab.sh [--check]"
fi

MODEL="${MODEL:-${OLLAMA_MODEL:-brianmatzelle/qwen3-coder-heretic:30b}}"
OLLAMA_CTX="${OLLAMA_CONTEXT_LENGTH:-65536}"
MIN_OLLAMA="0.24"
REA_VERSION="${REA_VERSION:-7.0.0}"
NODE_MAJOR="${NODE_MAJOR:-24}"
GHIDRA_VER="${GHIDRA_VER:-12.2}"
JDK_MAJOR="${JDK_MAJOR:-25}"
JADX_VER="${JADX_VER:-0.8.1}"
SKIP_OLLAMA="${SKIP_OLLAMA:-0}"
PROFILE="${REA_PROFILE:-/etc/profile.d/rea-lab.sh}"
# El proveedor externo es opcional. Solo OpenCode, al ejecutarse, necesita la
# variable del entorno. No transmitirla a instaladores, servicios ni diagnósticos.
VENICE_ENABLED=0
[[ -z "${VENICE_API_KEY:-}" ]] || VENICE_ENABLED=1
unset VENICE_API_KEY TTYD_PASS REA_JADX_MCP_JAR
VENICE_MODEL="${VENICE_MODEL:-glm-5-3-flash-uncensored}"
[[ $SKIP_OLLAMA == 0 || $SKIP_OLLAMA == 1 ]] || die "SKIP_OLLAMA debe valer 0 o 1"
[[ $SKIP_OLLAMA == 0 || $VENICE_ENABLED == 1 ]] || die "SKIP_OLLAMA=1 requiere VENICE_API_KEY en el entorno"
for version in "$JDK_MAJOR" "$NODE_MAJOR" "$OLLAMA_CTX"; do
  [[ $version =~ ^[1-9][0-9]*$ ]] || die "Se esperaba una versión o contexto numérico"
done
for version in "$REA_VERSION" "$GHIDRA_VER" "$JADX_VER"; do
  [[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "Versión no válida"
done
for model in "$MODEL" "$VENICE_MODEL"; do
  [[ $model =~ ^[[:alnum:]][[:alnum:]_.:/-]*$ ]] || die "Identificador de modelo no válido"
done

# Algunos volúmenes de red de RunPod no permiten chmod. La comprobación
# de diagnóstico no crea ni siquiera un archivo de prueba.
LOCAL_ROOT="${LOCAL_ROOT:-/root/rea-lab}"
OPT="${OPT:-${REA_OPT:-}}"
if [[ -z $OPT ]]; then
  OPT="$LOCAL_ROOT"
  if [[ $CHECK_ONLY == 1 ]]; then
    [[ ! -d /workspace/rea-lab ]] || OPT=/workspace/rea-lab
  elif [[ -d /workspace && -w /workspace ]] && probe=$(mktemp /workspace/.rea-test.XXXXXXXX); then
    if chmod 700 "$probe" 2>/dev/null && [[ -x $probe ]]; then OPT=/workspace/rea-lab; fi
    rm -f -- "$probe"
  fi
fi
LAB="${REA_LAB:-${LAB:-/workspace/lab}}"
OLLAMA_MODELS="${OLLAMA_MODELS:-$OPT/models}"
for dir in "$LAB" "$OPT" "$PROFILE" "$OLLAMA_MODELS"; do
  [[ $dir == /* && $dir != / && $dir != *$'\n'* && $dir != *$'\r'* ]] || die "Se requiere una ruta absoluta válida"
done
[[ $PROFILE == */rea-lab.sh && ! "$PROFILE" -ef "$0" ]] || die "El perfil debe llamarse rea-lab.sh y ser distinto del instalador"
export OLLAMA_MODELS OLLAMA_HOST=127.0.0.1:11434
export PATH="$HOME/.opencode/bin:$PATH"
JAVA_HOME_DIR="$OPT/jdk-${JDK_MAJOR}"
GHIDRA_DIR="$OPT/ghidra_${GHIDRA_VER}_PUBLIC"
OC_CFG="$OPT/opencode-rea.json"
JADX_DIR="$OPT/android"
JADX_JAR="$JADX_DIR/jadx-headless-mcp-${JADX_VER}-all.jar"
JADX_URL="${JADX_URL:-https://github.com/1013503897/jadx-headless-mcp/releases/download/v${JADX_VER}/jadx-headless-mcp-${JADX_VER}-all.jar}"
# SHA-256 de los artefactos all.jar publicados en los releases oficiales.
case "$JADX_VER" in
  0.8.1) jar_sha=1348266d3a49df95b1547a244711b5dd19108a931e8da62271d8b60389096b10 ;;
  0.8.0) jar_sha=4b9a01c23845c123c217840182d2b5f2c26a7ca20dec3d08810b310fc80a2372 ;;
  *) jar_sha="" ;;
esac
JADX_SHA256="${JADX_SHA256:-$jar_sha}"
jar_ok(){
  [[ -f "$1" && ! -L "$1" && -s "$1" && $JADX_SHA256 =~ ^[[:xdigit:]]{64}$ ]] &&
    printf '%s  %s\n' "$JADX_SHA256" "$1" | sha256sum -c --status 2>/dev/null
}
node_ok(){
  # engines.node en los metadatos publicados de rea-agents 7.0.0 y 7.1.0.
  local version major minor patch
  version=$(node -v 2>/dev/null) || return 1
  [[ $version =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  patch=${BASH_REMATCH[3]}
  (( (major == 22 && (minor > 23 || (minor == 23 && patch >= 4))) ||
     (major == 24 && (minor > 22 || (minor == 22 && patch >= 1))) ||
     (major == 26 && (minor > 12 || (minor == 12 && patch >= 1))) || major > 26 ))
}
ollama_api(){
  curl -qfsS --noproxy '*' --max-time 5 "http://127.0.0.1:11434/api/$1" 2>/dev/null
}
ollama_ready(){
  ollama_api version | python3 -I -c 'import json,sys; sys.exit(not json.load(sys.stdin).get("version"))' 2>/dev/null
}
model_present(){
  # Consumir toda la respuesta. Evita SIGPIPE y coincidencias parciales.
  ollama_api tags | python3 -I -c '
import json, sys
model = sys.argv[1]
if ":" not in model.rsplit("/", 1)[-1]:
    model += ":latest"
sys.exit(not any(m.get("name") == model for m in json.load(sys.stdin)["models"]))
' "$MODEL" 2>/dev/null
}

if [[ $CHECK_ONLY == 1 ]]; then
  step "Diagnóstico local del laboratorio REA"
  status=0
  check(){
    local item=$1
    shift
    if "$@"; then ok "$item"; else warn "Falta o falla: $item"; status=1; fi
  }
  for cmd in python3 unzip strings flock curl opencode npx; do check "$cmd" have "$cmd"; done
  check "Node compatible" node_ok
  check "JDK" test -x "$JAVA_HOME_DIR/bin/java"
  check "Ghidra" test -x "$GHIDRA_DIR/support/analyzeHeadless"
  check "Perfil" test -s "$PROFILE"
  check "Configuración de OpenCode" test -s "$OC_CFG"
  check "Carpeta de trabajo" test -d "$LAB"
  if [[ $SKIP_OLLAMA == 0 ]]; then
    check "Ollama" have ollama
    check "API local" ollama_ready
    check "Modelo local" model_present
  fi
  if jar_ok "$JADX_JAR"; then
    ok "JADX headless verificado"
  else
    warn "JADX headless opcional ausente o sin verificar"
  fi
  exit "$status"
fi

step "Paquetes base del sistema"
export DEBIAN_FRONTEND=noninteractive
for cmd in curl git unzip xz tar file lspci python3 strings flock sha256sum zstd; do
  if ! have "$cmd"; then
    have apt-get || die "Falta $cmd. Se requiere una imagen Debian/Ubuntu con apt-get"
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates git unzip xz-utils tar file pciutils procps \
      python3 binutils util-linux coreutils zstd >/dev/null
    break
  fi
done
for cmd in curl unzip python3 strings flock sha256sum; do have "$cmd" || die "Falta $cmd"; done
have nvidia-smi || warn "Sin nvidia-smi. Comprueba que el pod dispone de GPU."
mkdir -p "$OPT" "$LAB" "$OLLAMA_MODELS"
stage=$(mktemp -d "$OPT/.install.XXXXXXXX")
profile_tmp=""
cleanup(){
  rm -rf -- "$stage"
  if [[ -n $profile_tmp ]]; then rm -f -- "$profile_tmp"; fi
}
trap cleanup EXIT
fetch(){
  curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --retry 2 -o "$2" "$1" 2>/dev/null
}

if [[ $SKIP_OLLAMA == 1 ]]; then
  warn "Ollama omitido. El informe solo dispondrá del respaldo si no hay servicio local."
else
  step "Motor Ollama local"
  ollama_supported(){
    # Sin servidor activo, algunas versiones escriben la versión del cliente
    # en stderr junto a un aviso de conexión y devuelven estado no nulo.
    local info
    have ollama || return 1
    info=$(ollama --version 2>&1 || true)
    [[ $info =~ version[[:space:]]+(is[[:space:]]+)?v?([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || return 1
    printf '%s\n%s\n' "$MIN_OLLAMA" "${BASH_REMATCH[2]}" | sort -VC
  }
  if ! ollama_supported; then
    fetch https://ollama.com/install.sh "$stage/ollama.sh" || die "No se pudo descargar el instalador de Ollama"
    sh "$stage/ollama.sh"
    ollama_supported || die "No se detectó una versión de Ollama compatible"
  fi
  if ! ollama_ready; then
    OLLAMA_CONTEXT_LENGTH="$OLLAMA_CTX" nohup ollama serve </dev/null >/dev/null 2>&1 &
    for _ in {1..30}; do
      if ollama_ready; then break; fi
      sleep 1
    done
    ollama_ready || die "La API local de Ollama no respondió"
  fi
  if ! model_present; then
    ollama pull "$MODEL" || die "No se pudo descargar el modelo"
    model_present || die "El modelo no figura en la API local"
  fi
  ok "API y modelo de Ollama disponibles"
fi

step "Node.js para OpenCode y REA"
if ! node_ok; then
  fetch "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" "$stage/node.sh" || die "No se pudo descargar el instalador de Node"
  bash "$stage/node.sh"
  apt-get install -y -qq nodejs >/dev/null
  node_ok || die "Se requiere Node ^22.23.4, ^24.22.1 o >=26.12.1"
fi
have npx || die "Falta npx"

step "JDK $JDK_MAJOR"
if [[ ! -x "$JAVA_HOME_DIR/bin/java" ]]; then
  [[ ! -e "$JAVA_HOME_DIR" && ! -L "$JAVA_HOME_DIR" ]] || die "JDK incompleto. Revisa el directorio antes de reinstalar."
  case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64) arch=aarch64 ;;
    *) die "Arquitectura no reconocida para el JDK" ;;
  esac
  url="https://api.adoptium.net/v3/binary/latest/${JDK_MAJOR}/ga/linux/${arch}/jdk/hotspot/normal/eclipse"
  fetch "$url" "$stage/jdk.tgz" || die "No se pudo descargar el JDK"
  mkdir "$stage/jdk"
  tar -xzf "$stage/jdk.tgz" -C "$stage/jdk" --strip-components=1
  [[ -x "$stage/jdk/bin/java" ]] || die "JDK extraído sin ejecutable"
  mv -T "$stage/jdk" "$JAVA_HOME_DIR"
fi
"$JAVA_HOME_DIR/bin/java" -version >/dev/null 2>&1 || die "No se pudo ejecutar java"

step "Ghidra $GHIDRA_VER"
if [[ ! -x "$GHIDRA_DIR/support/analyzeHeadless" ]]; then
  [[ ! -e "$GHIDRA_DIR" && ! -L "$GHIDRA_DIR" ]] || die "Ghidra incompleto. Revisa el directorio antes de reinstalar."
  tag="Ghidra_${GHIDRA_VER}_build"
  asset="${GHIDRA_URL:-}"
  if [[ -z "$asset" ]]; then
    # HTML de la versión y, como respaldo, metadatos de la API oficial.
    if fetch "https://github.com/NationalSecurityAgency/ghidra/releases/expanded_assets/$tag" "$stage/assets"; then
      path=$(grep -oE "/NationalSecurityAgency/ghidra/releases/download/${tag}/ghidra_${GHIDRA_VER}_PUBLIC_[0-9]+\.zip" "$stage/assets" | sed -n '1p' || true)
      [[ -z "$path" ]] || asset="https://github.com${path}"
    fi
    if [[ -z "$asset" ]] && fetch "https://api.github.com/repos/NationalSecurityAgency/ghidra/releases/tags/$tag" "$stage/release"; then
      asset=$(grep -oE "https://github.com/NationalSecurityAgency/ghidra/releases/download/${tag}/ghidra_${GHIDRA_VER}_PUBLIC_[0-9]+\.zip" "$stage/release" | sed -n '1p' || true)
    fi
  fi
  [[ -n "$asset" ]] || die "No se pudo resolver la versión de Ghidra. Revisa GHIDRA_URL."
  fetch "$asset" "$stage/ghidra.zip" || die "No se pudo descargar Ghidra"
  unzip -q "$stage/ghidra.zip" -d "$stage/ghidra"
  inner="$stage/ghidra/${GHIDRA_DIR##*/}"
  [[ -x "$inner/support/analyzeHeadless" ]] || die "Versión de Ghidra inesperada o incompleta"
  mv -T "$inner" "$GHIDRA_DIR"
fi

step "JADX headless opcional"
mkdir -p "$JADX_DIR"
if jar_ok "$JADX_JAR"; then
  ok "JADX ya presente y verificado"
elif fetch "$JADX_URL" "$stage/jadx.jar" && jar_ok "$stage/jadx.jar"; then
  mv -T "$stage/jadx.jar" "$JADX_JAR"
  ok "JADX descargado y verificado"
else
  warn "Fallo de descarga o de SHA-256. Se omite el JAR de JADX."
  JADX_JAR=""
fi

step "OpenCode y configuración local"
if ! have opencode; then
  npm install -g opencode-ai >/dev/null
  have opencode || die "No se pudo instalar OpenCode"
fi

# Serializar los datos de forma segura. Mantener intacta la configuración
# personal del usuario y publicar únicamente archivos completos.
[[ ! -L "$PROFILE" && ! -L "$OC_CFG" ]] || die "No se escribirá sobre un enlace simbólico"
profile_tmp=$(mktemp "${PROFILE}.XXXXXXXX")
export GHIDRA_INSTALL_DIR="$GHIDRA_DIR" JAVA_HOME="$JAVA_HOME_DIR"
export REA_LAB="$LAB" REA_OPT="$OPT" OLLAMA_CONTEXT_LENGTH="$OLLAMA_CTX" OLLAMA_MODEL="$MODEL"
export OPENCODE_CONFIG="$OC_CFG"
if [[ -n "$JADX_JAR" ]]; then export REA_JADX_MCP_JAR="$JADX_JAR"; fi
python3 -I - "$stage/config.json" "$profile_tmp" "$REA_VERSION" "$SKIP_OLLAMA" "$VENICE_ENABLED" "$VENICE_MODEL" <<'PY'
import json
import os
import shlex
import sys

config, profile, version, skip_local, venice, external = sys.argv[1:]
local = os.environ["OLLAMA_MODEL"]
provider = {}
if skip_local == "0":
    provider["ollama"] = {
        "npm": "@ai-sdk/openai-compatible",
        "name": "Ollama (local)",
        "options": {"baseURL": "http://127.0.0.1:11434/v1"},
        "models": {local: {"name": local, "tool_call": True}},
    }
if venice == "1":
    provider["venice"] = {
        "npm": "@ai-sdk/openai-compatible",
        "name": "Venice (externo)",
        "options": {"baseURL": "https://api.venice.ai/api/v1", "apiKey": "{env:VENICE_API_KEY}"},
        "models": {external: {"name": external, "tool_call": True}},
    }
variables = ["GHIDRA_INSTALL_DIR", "JAVA_HOME"]
if "REA_JADX_MCP_JAR" in os.environ:
    variables.append("REA_JADX_MCP_JAR")
rea = {
    "type": "local",
    "enabled": True,
    "command": ["npx", "-y", "rea-agents@" + version, "mcp"],
    "environment": {k: os.environ[k] for k in variables},
}
with open(config, "w", encoding="utf-8") as out:
    json.dump({
        "$schema": "https://opencode.ai/config.json",
        "model": "ollama/" + local if skip_local == "0" else "venice/" + external,
        "provider": provider,
        "mcp": {"rea": rea},
    }, out, indent=2)
with open(profile, "w", encoding="utf-8") as out:
    print("# REA lab — entorno generado por rea-lab.sh", file=out)
    print("unset REA_JADX_MCP_JAR", file=out)
    for k in variables + ["REA_LAB", "REA_OPT", "OLLAMA_MODELS", "OLLAMA_CONTEXT_LENGTH",
                          "OLLAMA_MODEL", "OLLAMA_HOST", "OPENCODE_CONFIG"]:
        print("export " + k + "=" + shlex.quote(os.environ[k]), file=out)
    print('case ":$PATH:" in *":$HOME/.opencode/bin:"*) ;; *) export PATH="$HOME/.opencode/bin:$PATH" ;; esac', file=out)
    print('case ":$PATH:" in *":$JAVA_HOME/bin:"*) ;; *) export PATH="$JAVA_HOME/bin:$PATH" ;; esac', file=out)
PY
mv -T "$stage/config.json" "$OC_CFG"
mv -T "$profile_tmp" "$PROFILE"
profile_tmp=""
# Usar las variables ya exportadas. Una expansión condicional antes de npx
# se trataría como nombre de comando cuando el JAR está presente.
if PATH="$JAVA_HOME_DIR/bin:$PATH" npx -y "rea-agents@${REA_VERSION}" doctor >/dev/null 2>&1; then
  ok "REA doctor"
else
  warn "Falló REA doctor. La integración MCP queda sin verificar."
fi
ok "Configuración del laboratorio guardada. Usa la terminal web autenticada de RunPod."
