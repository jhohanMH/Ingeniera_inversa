#!/usr/bin/env bash
# =============================================================================
#  deep-apk.sh — Análisis PROFUNDO de un APK, determinista, en bash y SIN Skills.
#
#  Amplía analyze-apk.sh con: descompilación jadx (sources + manifiesto decodificado),
#  componentes exported, búsquedas de endpoints/secretos/protecciones sobre el
#  código descompilado, soporte Unity IL2CPP (global-metadata.dat + libil2cpp.so,
#  con Il2CppDumper si está disponible, o strings como fallback) y volcado de
#  strings de las librerías nativas relevantes.
#
#  NO usa Skills de OpenCode, ni prompt.txt, ni rea_start_build_computer.
#  Idempotente. Todo comprueba existencia y nunca aborta por SIGPIPE/pipefail.
#
#  Uso:
#    bash deep-apk.sh                 # usa el estado de analyze-apk.sh (lo ejecuta si falta)
#    APK_PATH=/ruta/app.apk bash deep-apk.sh
#    bash deep-apk.sh /ruta/app.apk
#
#  Salida en /workspace/lab/reports/:
#    manifest_decoded.txt, exported.txt, endpoints_jadx.txt, secrets_jadx.txt,
#    protections_jadx.txt, il2cpp_dump.cs (si hay dumper), il2cpp_strings.txt,
#    native_strings.txt, deep_diag.txt
#  Y /workspace/lab/jadx_out/ (fuentes descompiladas), /workspace/lab/ext/il2cpp/
#
#  SOLO para APKs propios o con autorización explícita.
# =============================================================================
set -uo pipefail

[ -f /etc/profile.d/rea-lab.sh ] && . /etc/profile.d/rea-lab.sh 2>/dev/null || true
LAB="${REA_LAB:-/workspace/lab}"
[ -d "$LAB" ] || LAB="$(pwd)"
EXT="$LAB/ext"
REPORTS="$LAB/reports"
JADX_OUT="$LAB/jadx_out"
IL2="$EXT/il2cpp"
DEEP_DIAG="$REPORTS/deep_diag.txt"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

c_b(){ printf '\033[1;34m%s\033[0m\n' "$*"; }
c_g(){ printf '\033[1;32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[1;33m%s\033[0m\n' "$*"; }
ok(){   printf '  \033[1;32mOK\033[0m %s\n' "$*"; }
warn(){ printf '  \033[1;33m!!\033[0m %s\n' "$*"; }
die(){  printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }

have unzip   || die "falta 'unzip'"
have strings || die "falta 'strings'"
mkdir -p "$REPORTS"

# --------- base writable para herramientas (jadx CLI) ----------------------
pick_tooldir(){
  for d in /opt/rea-lab/tools /root/rea-lab/tools "$LAB/.tools"; do
    mkdir -p "$d" 2>/dev/null && [ -w "$d" ] && { echo "$d"; return 0; }
  done
  echo "$LAB/.tools"
}
TOOLDIR="$(pick_tooldir)"

# =============================================================================
#  0. Resolver el APK base (reutiliza analyze-apk.sh si hace falta)
# =============================================================================
APK=""; BASE_APK=""; MODE=""
STATE="$REPORTS/.analyze_state"
ARG_APK="${1:-${APK_PATH:-}}"

run_analyze(){
  local a="$SELF_DIR/analyze-apk.sh"
  [ -f "$a" ] || a="/workspace/analyze-apk.sh"
  [ -f "$a" ] || { warn "no encuentro analyze-apk.sh; sigo solo con deep-apk"; return 1; }
  c_b "==> Ejecutando analyze-apk.sh (base del análisis profundo)..."
  if [ -n "$ARG_APK" ]; then APK_PATH="$ARG_APK" bash "$a" >/dev/null 2>&1 || true
  else bash "$a" >/dev/null 2>&1 || true; fi
}

if [ -n "$ARG_APK" ]; then run_analyze; fi
if [ ! -f "$STATE" ]; then run_analyze; fi
if [ -f "$STATE" ]; then
  # shellcheck source=/dev/null
  . "$STATE" 2>/dev/null || true
fi
# fallback si no hay estado: resolver directamente
if [ -z "${BASE_APK:-}" ] && [ -z "${APK:-}" ]; then
  APK="$ARG_APK"
  [ -z "$APK" ] && APK="$(find "$LAB" -maxdepth 1 -type f \( -iname '*.apk' -o -iname '*.xapk' -o -iname '*.apks' \) 2>/dev/null | sort | head -1)"
fi
EFF_APK="${BASE_APK:-$APK}"
[ -n "${EFF_APK:-}" ] && [ -f "$EFF_APK" ] || die "no pude resolver el APK base (ejecuta antes: nexus-analyze, o pasa APK_PATH)."
c_g "    APK base: $EFF_APK  (modo: ${MODE:-?})"

{ echo "# deep-apk diagnóstico — $(date -u '+%Y-%m-%d %H:%M:%SZ')"
  echo "apk_base : $EFF_APK"
  echo "modo     : ${MODE:-?}"
  echo "tooldir  : $TOOLDIR"; } > "$DEEP_DIAG"

# =============================================================================
#  1. jadx CLI: instalar/verificar
# =============================================================================
ensure_jadx(){
  have jadx && { ok "jadx ya en PATH ($(command -v jadx))"; return 0; }
  if [ "${JADX_INSTALL:-1}" = "0" ]; then warn "jadx no está y JADX_INSTALL=0: se omite la instalación."; return 1; fi
  c_y "jadx no está en PATH; intento instalarlo..."
  if apt-get install -y -qq jadx >/dev/null 2>&1 && have jadx; then ok "jadx instalado (apt)"; return 0; fi
  local ver="${JADX_CLI_VER:-1.5.1}"
  local url="https://github.com/skylot/jadx/releases/download/v${ver}/jadx-${ver}.zip"
  local dst="$TOOLDIR/jadx-$ver"
  mkdir -p "$dst"
  if curl -fsSL -o "$dst/jadx.zip" "$url" 2>/dev/null && unzip -o -q "$dst/jadx.zip" -d "$dst" 2>/dev/null; then
    [ -x "$dst/bin/jadx" ] && chmod +x "$dst/bin/jadx" 2>/dev/null
    export PATH="$dst/bin:$PATH"
    have jadx && { ok "jadx instalado (release $ver en $dst)"; return 0; }
  fi
  warn "no pude instalar jadx CLI (sin red o sin Java); se continúa solo con strings."
  return 1
}
JADX_OK=0
ensure_jadx && JADX_OK=1
echo "jadx     : $(have jadx && command -v jadx || echo 'no disponible')" >> "$DEEP_DIAG"

# =============================================================================
#  2. Descompilar (sources con --no-res) + manifiesto decodificado (--no-src)
# =============================================================================
JADX_DID=0
if [ "$JADX_OK" = 1 ]; then
  TMO=""; have timeout && TMO="timeout ${JADX_TIMEOUT:-2400}"
  c_b "==> jadx: descompilando fuentes (--no-res) a $JADX_OUT ..."
  rm -rf "$JADX_OUT"; mkdir -p "$JADX_OUT"
  if $TMO jadx -q --no-res -d "$JADX_OUT" "$EFF_APK" >"$JADX_OUT/jadx_src.log" 2>&1; then
    ok "fuentes en $JADX_OUT/sources"
  else
    warn "jadx sources con avisos/timeout (ver $JADX_OUT/jadx_src.log)"
  fi
  [ -d "$JADX_OUT/sources" ] && JADX_DID=1

  c_b "==> jadx: decodificando manifiesto/recursos (--no-src) ..."
  JRES="$JADX_OUT"   # el manifiesto decodificado quedará en $JADX_OUT/resources/
  if $TMO jadx -q --no-src -d "$JRES" "$EFF_APK" >"$JADX_OUT/jadx_res.log" 2>&1; then
    ok "recursos/manifiesto decodificados"
  else
    warn "jadx recursos con avisos (ver $JADX_OUT/jadx_res.log)"
  fi
fi

# ---- manifest_decoded.txt --------------------------------------------------
MANI_DEC="$JADX_OUT/resources/AndroidManifest.xml"
MANI_OK=0
if [ -s "$MANI_DEC" ]; then
  cp -f "$MANI_DEC" "$REPORTS/manifest_decoded.txt"; MANI_OK=1; ok "manifest_decoded.txt generado"
elif have aapt && aapt dump xmltree "$EFF_APK" AndroidManifest.xml > "$REPORTS/manifest_decoded.txt" 2>/dev/null && [ -s "$REPORTS/manifest_decoded.txt" ]; then
  MANI_OK=1; ok "manifest_decoded.txt (aapt xmltree)"
else
  echo "(manifiesto decodificado no disponible: instala jadx o aapt)" > "$REPORTS/manifest_decoded.txt"
fi

# ---- exported.txt ----------------------------------------------------------
EXPORTED="$REPORTS/exported.txt"
: > "$EXPORTED"
if [ -s "$MANI_DEC" ]; then
  # aplana el XML (un elemento por línea) y extrae los exported="true"
  tr '\n' ' ' < "$MANI_DEC" | sed 's/>/>\n/g' \
    | grep -E '<(activity|activity-alias|service|receiver|provider)[^>]*android:exported="true"' 2>/dev/null \
    | sed -E 's/.*<([a-z-]+)[^>]*android:name="([^"]+)".*/\1  \2/' \
    | LC_ALL=C sort -u > "$EXPORTED"
  [ -s "$EXPORTED" ] || echo "(no se encontraron componentes con android:exported=\"true\")" > "$EXPORTED"
  ok "exported.txt generado"
elif grep -qiE '^E: ' "$REPORTS/manifest_decoded.txt" 2>/dev/null; then
  echo "# Revisa manifest_decoded.txt (formato aapt xmltree): busca A: android:exported(...)=true" > "$EXPORTED"
else
  echo "(no se pudo leer el manifiesto decodificado; exported no determinable en bash)" > "$EXPORTED"
fi

# ---- endpoints_jadx.txt / secrets_jadx.txt / protections_jadx.txt ----------
if [ "$JADX_DID" = 1 ] && [ -d "$JADX_OUT/sources" ]; then
  SRC="$JADX_OUT/sources"
  grep -arEo '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$SRC" 2>/dev/null \
    | sed 's#^.*\.java:##; s#^.*\.kt:##' | LC_ALL=C sort -u > "$REPORTS/endpoints_jadx.txt"
  [ -s "$REPORTS/endpoints_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/endpoints_jadx.txt"

  grep -arEo 'AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|sk-[0-9A-Za-z]{20,}|gh[pousr]_[0-9A-Za-z]{30,}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' "$SRC" 2>/dev/null \
    | sed 's#^.*:##' | LC_ALL=C sort -u > "$REPORTS/secrets_jadx.txt"
  # asignaciones sospechosas en código
  grep -arEoh '(api[_-]?key|client[_-]?secret|secret|token|password|auth[_-]?token)\s*[=:]\s*"[^"]{6,}"' "$SRC" 2>/dev/null \
    | LC_ALL=C sort -u >> "$REPORTS/secrets_jadx.txt"
  [ -s "$REPORTS/secrets_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/secrets_jadx.txt"

  : > "$REPORTS/protections_jadx.txt"
  for t in CertificatePinner X509TrustManager TrustManager SSLContext HostnameVerifier \
           SafetyNet IntegrityManager StandardIntegrity RootBeer isRooted \
           frida Xposed isDebuggerConnected; do
    n="$(grep -arl -- "$t" "$SRC" 2>/dev/null | grep -c .)"; n="${n:-0}"
    [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-24s en %s archivo(s)\n' "$t" "$n" >> "$REPORTS/protections_jadx.txt"
  done
  [ -s "$REPORTS/protections_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/protections_jadx.txt"
  ok "endpoints_jadx.txt / secrets_jadx.txt / protections_jadx.txt"
else
  for f in endpoints_jadx secrets_jadx protections_jadx; do
    echo "(jadx no disponible: sección omitida; usa strings/REA)" > "$REPORTS/$f.txt"
  done
  warn "jadx no produjo fuentes; secciones _jadx omitidas."
fi

# =============================================================================
#  3. Unity IL2CPP
# =============================================================================
c_b "==> Comprobando Unity IL2CPP..."
# índice del APK base (sin pipe)
BASE_ENTRIES="$(mktemp)"; trap 'rm -f "$BASE_ENTRIES"' EXIT
unzip -Z1 "$EFF_APK" > "$BASE_ENTRIES" 2>/dev/null || unzip -l "$EFF_APK" > "$BASE_ENTRIES" 2>/dev/null || true
IS_IL2CPP=0
if grep -qiE 'libil2cpp\.so|global-metadata\.dat' "$BASE_ENTRIES" 2>/dev/null; then IS_IL2CPP=1; fi
# también por lo ya extraído
[ "$IS_IL2CPP" = 0 ] && find "$EXT" -iname 'libil2cpp.so' 2>/dev/null | grep -q . && IS_IL2CPP=1

if [ "$IS_IL2CPP" = 1 ]; then
  ok "IL2CPP detectado"
  mkdir -p "$IL2"
  unzip -o -q "$EFF_APK" 'assets/bin/Data/Managed/Metadata/global-metadata.dat' -d "$IL2" 2>/dev/null || true
  unzip -o -q "$EFF_APK" 'lib/*/libil2cpp.so' -d "$IL2" 2>/dev/null || true
  META="$(find "$IL2" -iname 'global-metadata.dat' 2>/dev/null | head -1)"
  LIBIL="$(find "$IL2" "$EXT" -iname 'libil2cpp.so' 2>/dev/null | head -1)"
  echo "il2cpp   : sí (metadata=$([ -n "$META" ] && echo sí || echo no), libil2cpp=$([ -n "$LIBIL" ] && echo sí || echo no))" >> "$DEEP_DIAG"

  # ¿Il2CppDumper disponible? (CLI o script via env IL2CPP_DUMPER)
  DUMPER=""
  for c in Il2CppDumper il2cppdumper "${IL2CPP_DUMPER:-}"; do
    [ -n "$c" ] && have "$c" && { DUMPER="$c"; break; }
  done
  if [ -n "$DUMPER" ] && [ -n "$META" ] && [ -n "$LIBIL" ]; then
    c_b "    Ejecutando $DUMPER..."
    if "$DUMPER" "$LIBIL" "$META" "$IL2/out" >"$IL2/dumper.log" 2>&1; then
      DUMPCS="$(find "$IL2/out" -iname 'dump.cs' 2>/dev/null | head -1)"
      [ -n "$DUMPCS" ] && cp -f "$DUMPCS" "$REPORTS/il2cpp_dump.cs" && ok "il2cpp_dump.cs generado"
    else
      warn "Il2CppDumper falló (ver $IL2/dumper.log); uso strings"
    fi
  else
    warn "Il2CppDumper no disponible; fallback a strings de metadata + libil2cpp.so"
  fi

  # strings SIEMPRE (incluye nombres de clases/métodos del metadata)
  {
    [ -n "$META" ]  && { echo "### global-metadata.dat ###"; strings -n 6 "$META" 2>/dev/null; echo; }
    [ -n "$LIBIL" ] && { echo "### libil2cpp.so ###";       strings -n 6 "$LIBIL" 2>/dev/null; }
  } > "$REPORTS/il2cpp_strings.txt" 2>/dev/null || true
  [ -s "$REPORTS/il2cpp_strings.txt" ] || echo "(sin strings extraíbles)" > "$REPORTS/il2cpp_strings.txt"
  ok "il2cpp_strings.txt generado"
else
  echo "il2cpp   : no" >> "$DEEP_DIAG"
  echo "(no es una app Unity IL2CPP: no hay libil2cpp.so ni global-metadata.dat)" > "$REPORTS/il2cpp_strings.txt"
  c_y "    No IL2CPP."
fi

# =============================================================================
#  4. strings de librerías nativas relevantes
# =============================================================================
c_b "==> Extrayendo strings de librerías nativas (strings -n 6)..."
mapfile -t ALLSO < <(find "$EXT" -path "$IL2/*" -prune -o -type f -path '*/lib/*' -iname '*.so' -print 2>/dev/null | sort)
: > "$REPORTS/native_strings.txt"
REL='agora|firebase|crashlytics|flutter|reactnative|hermes|sqlcipher|conscrypt|webrtc|grpc|openssl|crypto|ssl|mono|il2cpp|unity|fmod|cocos'
WROTE=0
if [ "${#ALLSO[@]}" -gt 0 ]; then
  for f in "${ALLSO[@]}"; do
    base="$(basename "$f")"
    # relevantes por nombre; si ninguna coincide, se incluirán todas (segunda pasada)
    if printf '%s' "$base" | grep -qiE "$REL"; then
      abi="$(basename "$(dirname "$f")")"
      { echo "### $abi/$base ###"; strings -n 6 "$f" 2>/dev/null | LC_ALL=C sort -u | head -n 4000; echo; } >> "$REPORTS/native_strings.txt"
      WROTE=1
    fi
  done
  if [ "$WROTE" = 0 ]; then
    for f in "${ALLSO[@]}"; do
      abi="$(basename "$(dirname "$f")")"; base="$(basename "$f")"
      { echo "### $abi/$base ###"; strings -n 6 "$f" 2>/dev/null | LC_ALL=C sort -u | head -n 2000; echo; } >> "$REPORTS/native_strings.txt"
    done
    WROTE=1
  fi
fi
[ "$WROTE" = 1 ] || echo "(sin librerías nativas .so)" > "$REPORTS/native_strings.txt"
ok "native_strings.txt generado"

# =============================================================================
#  resumen
# =============================================================================
line_count(){ [ -f "$1" ] && grep -c . "$1" 2>/dev/null || echo 0; }
echo
c_g "============================================================"
c_g " ANÁLISIS PROFUNDO COMPLETADO"
c_g "============================================================"
echo "  APK base ....... $(basename "$EFF_APK")   modo: ${MODE:-?}"
echo "  jadx ........... $([ "$JADX_DID" = 1 ] && echo 'sí (jadx_out/sources)' || echo 'no')"
echo "  manifiesto ..... $([ "$MANI_OK" = 1 ] && echo 'decodificado' || echo 'no decodificable en bash (instala jadx/aapt)')"
echo "  exported ....... $([ "$MANI_OK" = 1 ] && echo "$(line_count "$REPORTS/exported.txt") línea(s)" || echo 'n/a (sin manifiesto decodificado)')"
echo "  endpoints jadx . $([ "$JADX_DID" = 1 ] && line_count "$REPORTS/endpoints_jadx.txt" || echo 'n/a (sin jadx)')"
echo "  secrets jadx ... $([ "$JADX_DID" = 1 ] && line_count "$REPORTS/secrets_jadx.txt" || echo 'n/a (sin jadx)')"
echo "  IL2CPP ......... $([ "$IS_IL2CPP" = 1 ] && echo 'sí (ext/il2cpp/)' || echo 'no')"
echo "------------------------------------------------------------"
echo "  Reportes en: $REPORTS/"
echo "    manifest_decoded.txt, exported.txt, endpoints_jadx.txt, secrets_jadx.txt,"
echo "    protections_jadx.txt, il2cpp_strings.txt, native_strings.txt, deep_diag.txt"
[ -f "$REPORTS/il2cpp_dump.cs" ] && echo "    il2cpp_dump.cs"
c_g "============================================================"
