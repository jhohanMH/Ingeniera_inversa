#!/usr/bin/env bash
# =============================================================================
#  analyze-apk.sh — Análisis estático de un APK (o contenedor XAPK/APKS) SIN
#  Skills de OpenCode.
#
#  Todo es bash + unzip + strings (+ jadx como fallback si está en el PATH). No
#  invoca Skills de OpenCode, ni prompt.txt, ni rea_start_build_computer. Es
#  determinista e idempotente: lo puedes volver a ejecutar sin dejar basura.
#
#  Robustez clave: la validación NO usa `unzip -l | grep -q` (eso, bajo
#  `pipefail`, provoca SIGPIPE 141 en unzip y un FALSO negativo). En su lugar se
#  lista el índice del ZIP a un fichero (`unzip -Z1`) y se valida con grep -Fxq.
#
#  Uso:
#    bash analyze-apk.sh                 # autodetecta el 1er contenedor válido en /workspace/lab
#    APK_PATH=/ruta/app.apk bash analyze-apk.sh
#    bash analyze-apk.sh /ruta/app.apk   # también acepta la ruta como argumento
#
#  Salida:
#    /workspace/lab/ext/        -> AndroidManifest.xml, classes*.dex, lib/*/*.so
#    /workspace/lab/reports/    -> apk_report.md, urls.txt, keys.txt,
#                                  protections.txt, so.txt, components.txt, apk_diag.txt
#    /workspace/lab/jadx_out/   -> fuentes descompiladas (si existe 'jadx' CLI)
#
#  SOLO para APKs propios o con autorización explícita de análisis.
# =============================================================================
set -uo pipefail

# ------------------------------------------------------------------ entorno ---
[ -f /etc/profile.d/rea-lab.sh ] && . /etc/profile.d/rea-lab.sh 2>/dev/null || true
LAB="${REA_LAB:-/workspace/lab}"
[ -d "$LAB" ] || LAB="$(pwd)"
EXT="$LAB/ext"
REPORTS="$LAB/reports"
JADX_OUT="$LAB/jadx_out"
MD="$REPORTS/apk_report.md"
DIAG="$REPORTS/apk_diag.txt"
F_URLS="$REPORTS/urls.txt"
F_KEYS="$REPORTS/keys.txt"
F_PROT="$REPORTS/protections.txt"
F_SO="$REPORTS/so.txt"
F_COMP="$REPORTS/components.txt"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ------------------------------------------------------------- utilidades -----
c_b(){ printf '\033[1;34m%s\033[0m\n' "$*"; }
c_g(){ printf '\033[1;32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[1;33m%s\033[0m\n' "$*"; }
die(){ printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }

have unzip   || die "falta 'unzip' (apt-get install -y unzip)"
have strings || die "falta 'strings' (apt-get install -y binutils)"

# Lista el índice del ZIP a un fichero SIN pipe (evita SIGPIPE/pipefail). 0 si ok.
zip_entries(){ # $1=zip  $2=outfile
  if unzip -Z1 "$1" > "$2" 2>/dev/null && [ -s "$2" ]; then return 0; fi
  # fallback para unzip sin modo zipinfo: parsea 'unzip -l'
  unzip -l "$1" 2>/dev/null | awk 'NR>3 && $0 !~ /^[- ]+$/ && NF>=4 { $1=$2=$3=""; sub(/^ +/,""); if ($0!="") print }' > "$2"
  [ -s "$2" ]
}
# ¿hay AndroidManifest.xml en la raíz del índice? (exacto y case-insensitive)
has_root_manifest(){ # $1=entries_file
  grep -Fxq "AndroidManifest.xml" "$1" 2>/dev/null && return 0
  grep -ixq "AndroidManifest.xml" "$1" 2>/dev/null
}
# ¿hay classes*.dex o lib/*.so en el índice?
has_code(){ grep -qiE '(^|/)classes[0-9]*\.dex$|(^|/)lib/.+\.so$' "$1" 2>/dev/null; }
# strings robusto: ASCII (8-bit) + UTF-16LE (típico en recursos Android)
STR(){ strings -a "$1" 2>/dev/null; strings -a -e l "$1" 2>/dev/null; }
# comprobación suave de integridad: NO aborta nunca
soft_integrity(){ # $1=zip  $2=outfile
  { echo "# unzip -t (prueba de integridad; informativa, no aborta):"
    unzip -t "$1" 2>&1 | tail -n 4
  } > "$2" 2>&1 || true
}

# --------------------------------------------------- 1. resolver el archivo ---
APK="${1:-${APK_PATH:-}}"
if [ -z "${APK}" ]; then
  # autodetección: primer *.apk/*.xapk/*.apks VÁLIDO (ZIP) en $LAB, ignorando temporales
  while IFS= read -r cand; do
    case "$(basename "$cand")" in
      *.part|*.tmp|*.crdownload|*.download|*.filepart|.*) continue;;
    esac
    if unzip -l "$cand" >/dev/null 2>&1; then APK="$cand"; break; fi
  done < <(find "$LAB" -maxdepth 1 -type f \( -iname '*.apk' -o -iname '*.xapk' -o -iname '*.apks' \) 2>/dev/null | sort)
fi
[ -n "${APK}" ] || die "no encontré ningún *.apk/*.xapk/*.apks válido en $LAB (pon el archivo ahí o usa APK_PATH=/ruta/app.apk)"
[ -f "${APK}" ] || die "no existe el archivo: $APK"
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"   # ruta absoluta

c_b "==> Archivo: $APK"
APK_SIZE_H="$(du -h "$APK" 2>/dev/null | cut -f1)"
APK_SHA="$( (sha256sum "$APK" 2>/dev/null || echo 'n/a') | awk '{print $1}')"

# --------------------------------------------- 2. validar que es ZIP ---------
unzip -l "$APK" >/dev/null 2>&1 || die "el archivo no es un ZIP válido (¿descarga cortada o incompleta?)."
ENTRIES="$WORK/entries.txt"
zip_entries "$APK" "$ENTRIES" || die "no pude leer el índice del ZIP (¿archivo corrupto?)."
c_g "    ZIP legible ($(grep -c . "$ENTRIES" 2>/dev/null || echo 0) entradas)."

# comprobación suave de integridad (no aborta)
mkdir -p "$REPORTS"
soft_integrity "$APK" "$DIAG"

# ------------------------------- 3. decidir modo (APK directo / contenedor) --
# MODE: direct | container | partial   ;  BASE_APK aporta el AndroidManifest.xml
MODE=""; BASE_APK=""; TARGETS=()
INNER_LIST=""
if has_root_manifest "$ENTRIES"; then
  MODE="direct"; BASE_APK="$APK"; TARGETS=( "$APK" )
elif grep -qiE '\.apk$' "$ENTRIES"; then
  # contenedor con APKs anidados (XAPK / APKS / ZIP con base + splits)
  MODE="container"
  mkdir -p "$WORK/inner"
  unzip -o -q "$APK" '*.apk' -d "$WORK/inner" 2>/dev/null || true
  mapfile -t TARGETS < <(find "$WORK/inner" -type f -iname '*.apk' 2>/dev/null | sort)
  INNER_LIST="$(printf '%s\n' "${TARGETS[@]:-}" | sed 's#.*/##' | sed '/^$/d')"
  # elegir base: primer APK interno con AndroidManifest.xml en la raíz (preferir 'base')
  if [ "${#TARGETS[@]}" -gt 0 ]; then
    for cand in "${TARGETS[@]}"; do
      ie="$WORK/ie_$(basename "$cand").txt"
      if zip_entries "$cand" "$ie" && has_root_manifest "$ie"; then
        BASE_APK="$cand"
        case "$(basename "$cand")" in base*|*base*|*universal*) break;; esac
      fi
    done
    [ -z "$BASE_APK" ] && BASE_APK="${TARGETS[0]}"
  fi
elif has_code "$ENTRIES"; then
  # sin manifiesto pero con código: NO abortar; análisis parcial
  MODE="partial"; BASE_APK=""; TARGETS=( "$APK" )
else
  die "el ZIP no tiene AndroidManifest.xml, ni APK anidado, ni classes*.dex/.so: no parece un APK/contenedor Android."
fi
c_g "    Modo de análisis: $MODE$([ -n "$BASE_APK" ] && echo "  (base: $(basename "$BASE_APK"))")"

# ------------------------------- 4. extraer piezas de cada APK objetivo ------
rm -rf "$EXT"; mkdir -p "$EXT"
BASE_DIR=""
idx=0
if [ "${#TARGETS[@]}" -gt 0 ]; then
  for t in "${TARGETS[@]}"; do
    [ -f "$t" ] || continue
    d="$EXT/t${idx}_$(basename "$t")"; idx=$((idx+1)); mkdir -p "$d"
    unzip -o -q "$t" 'AndroidManifest.xml' -d "$d" 2>/dev/null || true
    unzip -o -q "$t" 'classes*.dex'        -d "$d" 2>/dev/null || true
    unzip -o -q "$t" 'lib/*'               -d "$d" 2>/dev/null || true
    [ "$t" = "$BASE_APK" ] && BASE_DIR="$d"
  done
fi
MANIFEST=""
[ -n "$BASE_DIR" ] && [ -f "$BASE_DIR/AndroidManifest.xml" ] && MANIFEST="$BASE_DIR/AndroidManifest.xml"

mapfile -t DEX_FILES < <(find "$EXT" -type f -iname 'classes*.dex' 2>/dev/null | sort)
mapfile -t SO_FILES  < <(find "$EXT" -type f -path '*/lib/*' -iname '*.so' 2>/dev/null | sort)

c_b "==> Extraído a: $EXT  (DEX: ${#DEX_FILES[@]}, .so: ${#SO_FILES[@]}, manifiesto: $([ -n "$MANIFEST" ] && echo sí || echo no))"

# corpus de strings (manifiesto + dex + so) para búsquedas de contenido
CORPUS="$WORK/corpus.txt"; MANIFEST_STR="$WORK/manifest_str.txt"
: > "$CORPUS"; : > "$MANIFEST_STR"
[ -n "$MANIFEST" ] && STR "$MANIFEST" >"$MANIFEST_STR" 2>/dev/null
cat "$MANIFEST_STR" >>"$CORPUS" 2>/dev/null || true
if [ "${#DEX_FILES[@]}" -gt 0 ]; then for f in "${DEX_FILES[@]}"; do STR "$f" >>"$CORPUS" 2>/dev/null; done; fi
if [ "${#SO_FILES[@]}"  -gt 0 ]; then for f in "${SO_FILES[@]}";  do STR "$f" >>"$CORPUS" 2>/dev/null; done; fi

# --------------------------------------- 5. (opcional) descompilar con jadx ---
JADX_DID=0; JADX_NOTE="jadx CLI no disponible (la descompilación completa la hace OpenCode+REA por MCP)."
if have jadx; then
  EFF_APK="${BASE_APK:-$APK}"
  c_b "==> jadx CLI detectado: descompilando $(basename "$EFF_APK") a $JADX_OUT (puede tardar)..."
  rm -rf "$JADX_OUT"; mkdir -p "$JADX_OUT"
  TMO=""; have timeout && TMO="timeout ${JADX_TIMEOUT:-1800}"
  if $TMO jadx -q -d "$JADX_OUT" "$EFF_APK" >"$JADX_OUT/jadx.log" 2>&1; then
    JADX_DID=1; JADX_NOTE="jadx OK (fuentes en $JADX_OUT/sources)."
  else
    [ -d "$JADX_OUT/sources" ] && JADX_DID=1
    JADX_NOTE="jadx terminó con avisos/timeout (ver $JADX_OUT/jadx.log)$([ "$JADX_DID" = 1 ] && echo '; uso lo generado')."
    c_y "    $JADX_NOTE"
  fi
fi

# =============================================================================
#  Búsquedas (devuelven únicos, limitadas)
# =============================================================================
hits(){ grep -aEo "$1" "$2" 2>/dev/null | LC_ALL=C sort -u | head -n "${3:-500}"; }
count_present(){ # $1=fichero ; resto=términos -> "término (N)" si N>0
  local f="$1"; shift; local t n
  for t in "$@"; do
    n="$(grep -aic -- "$t" "$f" 2>/dev/null)"; n="${n:-0}"
    [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-28s %s coincidencia(s)\n' "$t" "$n"
  done
}

# ---- (a) paquete / permisos / componentes --------------------------------
EFF_APK="${BASE_APK:-$APK}"
PKG=""
if have aapt;  then PKG="$(aapt  dump badging "$EFF_APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"; fi
if [ -z "$PKG" ] && have aapt2; then PKG="$(aapt2 dump badging "$EFF_APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"; fi
if [ -z "$PKG" ] && [ "$JADX_DID" = 1 ] && [ -f "$JADX_OUT/resources/AndroidManifest.xml" ]; then
  PKG="$(grep -aoE 'package="[^"]+"' "$JADX_OUT/resources/AndroidManifest.xml" 2>/dev/null | head -1 | sed -E 's/package="([^"]+)"/\1/')"
fi
PERMS="$(hits '[A-Za-z][A-Za-z0-9_.]*\.permission\.[A-Z0-9_]+' "$MANIFEST_STR" 500)"
COMPONENTS="$(hits '([A-Za-z][A-Za-z0-9_]*\.){1,}[A-Za-z0-9_]*(Activity|Service|Receiver|Provider|Application)' "$MANIFEST_STR" 1000)"
if [ -z "$PKG" ] && [ -n "$COMPONENTS" ]; then
  PKG="$(printf '%s\n' "$COMPONENTS" | sed -E 's/(\.[A-Za-z0-9_]+)$//' \
        | awk -F. 'NF>=2{print $1"."$2"."$3}' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')"
  [ -n "$PKG" ] && PKG="$PKG (heurístico)"
fi
ACTS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Activity$' || true)"
SVCS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Service$'  || true)"
RCVS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Receiver$' || true)"
PRVS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Provider$' || true)"
{
  echo "# Package: ${PKG:-no determinado}"
  echo "# Permisos:"; [ -n "$PERMS" ] && printf '%s\n' "$PERMS" || echo "(ninguno)"
  echo "# Activities:"; [ -n "$ACTS" ] && printf '%s\n' "$ACTS" || echo "(ninguno)"
  echo "# Services:";   [ -n "$SVCS" ] && printf '%s\n' "$SVCS" || echo "(ninguno)"
  echo "# Receivers:";  [ -n "$RCVS" ] && printf '%s\n' "$RCVS" || echo "(ninguno)"
  echo "# Providers:";  [ -n "$PRVS" ] && printf '%s\n' "$PRVS" || echo "(ninguno)"
} > "$F_COMP"

# ---- (b) URLs / endpoints -------------------------------------------------
URLS="$(hits '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$CORPUS" 2000)"
URL_HOSTS="$(printf '%s\n' "$URLS" | sed -E 's#^[a-z]+://##; s#[/?#].*$##' | LC_ALL=C sort -u | sed '/^$/d')"
{ echo "# URLs / endpoints"; [ -n "$URLS" ] && printf '%s\n' "$URLS" || echo "(sin coincidencias)";
  echo; echo "# Hosts únicos"; [ -n "$URL_HOSTS" ] && printf '%s\n' "$URL_HOSTS" || echo "(ninguno)"; } > "$F_URLS"

# ---- (c) claves / tokens / SDKs -------------------------------------------
SECRETS="$(
  for pat_desc in \
    'AIza[0-9A-Za-z_-]{35}|Google API key' \
    'AKIA[0-9A-Z]{16}|AWS access key id' \
    'ASIA[0-9A-Z]{16}|AWS temp access key' \
    'xox[baprs]-[0-9A-Za-z-]{10,}|Slack token' \
    'gh[pousr]_[0-9A-Za-z]{30,}|GitHub token' \
    'sk-[0-9A-Za-z]{20,}|Clave estilo OpenAI/Stripe' \
    'eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|JWT' \
    'AAAA[A-Za-z0-9_-]{7,}:[A-Za-z0-9_-]{20,}|FCM/GCM server key'; do
    pat="${pat_desc%%|*}"; desc="${pat_desc#*|}"
    m="$(grep -aEo "$pat" "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 40)"
    [ -n "$m" ] && { echo "# $desc"; printf '%s\n' "$m"; echo; }
  done
  grep -aqE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$CORPUS" 2>/dev/null && { echo "# Bloque de clave privada embebida (-----BEGIN ... PRIVATE KEY-----)"; echo; }
  gen="$(grep -aiEo '(api[_-]?key|client[_-]?secret|secret|token|password|passwd|auth[_-]?token)["'"'"' :=]{1,3}[A-Za-z0-9/_+.=-]{6,}' "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 60)"
  [ -n "$gen" ] && { echo "# Asignaciones genéricas (api_key/secret/token/password):"; printf '%s\n' "$gen"; }
)"
SDKS="$(count_present "$CORPUS" \
  firebase firebaseio crashlytics 'google.android.gms' 'play.integrity' safetynet \
  agora onesignal 'com.facebook' admob mapbox sentry amplitude mixpanel branch \
  appsflyer adjust braze stripe paypal mercadopago retrofit okhttp okhttp3 volley \
  grpc realm sqlcipher room 'kotlinx' flutter 'reactnativejni' 'react-native' \
  cordova unity il2cpp xamarin mono bouncycastle conscrypt webrtc)"
{ echo "# Posibles secretos (patrones conocidos)"; [ -n "$SECRETS" ] && printf '%s\n' "$SECRETS" || echo "(sin coincidencias)";
  echo; echo "# SDKs / librerías referenciadas"; [ -n "$SDKS" ] && printf '%s\n' "$SDKS" || echo "(sin coincidencias)"; } > "$F_KEYS"

# ---- (d) protecciones -----------------------------------------------------
PROT="$(
  echo "# Pinning / TLS:"
  count_present "$CORPUS" CertificatePinner 'okhttp3.CertificatePinner' X509TrustManager \
    TrustManager SSLContext HostnameVerifier setHostnameVerifier NetworkSecurityConfig 'network_security_config'
  echo "# Integridad / root / emulador:"
  count_present "$CORPUS" SafetyNet 'safetynet' IntegrityManager 'play.integrity' StandardIntegrity \
    RootBeer isRooted '/system/bin/su' '/system/xbin/su' 'test-keys' Superuser magisk \
    goldfish 'generic_x86' ro.kernel.qemu
  echo "# Anti-hook / anti-debug:"
  count_present "$CORPUS" frida 'frida-server' 're.frida' Xposed 'de.robv.android.xposed' \
    isDebuggerConnected 'Debug.isDebuggerConnected' ptrace FLAG_SECURE 'android.os.Debug'
)"
{ echo "# Indicadores de protecciones (presencia de cadenas; verifica en el código)"; printf '%s\n' "$PROT"; } > "$F_PROT"

# ---- (e) librerías nativas .so --------------------------------------------
SO_LIST=""
if [ "${#SO_FILES[@]}" -gt 0 ]; then
  SO_LIST="$(for f in "${SO_FILES[@]}"; do
      abi="$(basename "$(dirname "$f")")"; sz="$(du -h "$f" 2>/dev/null | cut -f1)"
      printf '%-14s %-8s %s\n' "$abi" "${sz:-?}" "$(basename "$f")"
    done | LC_ALL=C sort)"
fi
PACKERS=""
[ "${#SO_FILES[@]}" -gt 0 ] && PACKERS="$(printf '%s\n' "${SO_FILES[@]}" | grep -iE 'libjiagu|libDexHelper|libshell|libsecexe|libprotectClass|libtup|libnqshield|libmobisec|libil2cpp|libflutter|libreactnativejni|libmonodroid' | sed 's#.*/##' | sort -u || true)"
{ echo "# Librerías nativas (.so)"; [ -n "$SO_LIST" ] && printf '%s\n' "$SO_LIST" || echo "(sin librerías nativas .so)";
  [ -n "$PACKERS" ] && { echo; echo "# Notables (packer/runtime):"; printf '%s\n' "$PACKERS"; } ; } > "$F_SO"

# ---- (f) hallazgos en código descompilado (jadx) --------------------------
J_URLS=""; J_KEYS=""; J_PROT=""
if [ "$JADX_DID" = 1 ] && [ -d "$JADX_OUT/sources" ]; then
  J_URLS="$(grep -arEo '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$JADX_OUT/sources" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u | head -n 500)"
  J_KEYS="$(grep -arEo 'AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|sk-[0-9A-Za-z]{20,}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' "$JADX_OUT/sources" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u | head -n 80)"
  J_PROT="$(for t in CertificatePinner X509TrustManager SSLContext SafetyNet IntegrityManager RootBeer isRooted frida Xposed isDebuggerConnected; do
      n="$(grep -arl -- "$t" "$JADX_OUT/sources" 2>/dev/null | grep -c .)"; n="${n:-0}"
      [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-24s en %s archivo(s)\n' "$t" "$n"
    done)"
fi

# =============================================================================
#  diag + reporte markdown
# =============================================================================
{
  echo
  echo "# Diagnóstico"
  echo "archivo   : $APK"
  echo "tamaño    : ${APK_SIZE_H:-?}"
  echo "sha256    : ${APK_SHA}"
  echo "modo      : $MODE"
  echo "base_apk  : $([ -n "$BASE_APK" ] && basename "$BASE_APK" || echo '(n/a)')"
  echo "manifiesto: $([ -n "$MANIFEST" ] && echo 'sí' || echo 'NO (análisis parcial)')"
  echo "dex / .so : ${#DEX_FILES[@]} / ${#SO_FILES[@]}"
  echo "jadx      : $JADX_NOTE"
  if [ "$MODE" = "container" ]; then
    echo "# APKs internos (contenedor XAPK/APKS):"
    [ -n "$INNER_LIST" ] && printf '%s\n' "$INNER_LIST" || echo "(ninguno extraído)"
  fi
  if [ "$MODE" = "partial" ]; then
    echo "# NOTA: sin AndroidManifest.xml en la raíz; se analizó el código igualmente."
  fi
} >> "$DIAG"

# estado legible por deep-apk.sh (rutas absolutas)
{ echo "APK=$APK"; echo "BASE_APK=${BASE_APK:-}"; echo "MODE=$MODE"; echo "EXT=$EXT"; } > "$REPORTS/.analyze_state"

: > "$MD"
B(){ printf '%s\n' "$*" >> "$MD"; }
FEN(){ B '```'; if [ -n "$1" ]; then printf '%s\n' "$1" >> "$MD"; else echo "(sin coincidencias)" >> "$MD"; fi; B '```'; B ''; }

N_PERMS="$(printf '%s' "$PERMS" | grep -c . 2>/dev/null)"; N_PERMS="${N_PERMS:-0}"
N_URLS="$(printf '%s' "$URLS" | grep -c . 2>/dev/null)"; N_URLS="${N_URLS:-0}"
N_HOSTS="$(printf '%s' "$URL_HOSTS" | grep -c . 2>/dev/null)"; N_HOSTS="${N_HOSTS:-0}"

B "# Análisis estático de APK — $(basename "$APK")"
B ""
B "- **Archivo:** \`$APK\`"
B "- **Tamaño:** ${APK_SIZE_H:-?}"
B "- **SHA-256:** \`${APK_SHA}\`"
B "- **Fecha:** $(date -u '+%Y-%m-%d %H:%M:%SZ')"
B "- **Modo:** ${MODE}$([ -n "$BASE_APK" ] && echo " (base: $(basename "$BASE_APK"))")"
B "- **Método:** bash + unzip + strings$([ "$JADX_DID" = 1 ] && echo ' + jadx (descompilado)')"
B ""
B "> Reporte determinista. Evidencia en \`$EXT\` y ficheros en \`$REPORTS\`"
B "> (urls.txt, keys.txt, protections.txt, so.txt, components.txt, apk_diag.txt)."
B "> El manifiesto binario (AXML) se lee por heurística de strings salvo que"
B "> jadx/aapt lo decodifiquen; verifica siempre en el código."
B ""
B "## a) Paquete, permisos y componentes"
B "**Package:** \`${PKG:-no determinado}\`"
B ""
B "**Permisos declarados:**"; FEN "$PERMS"
B "**Componentes (heurística; \`exported\` no es fiable sin decodificar el AXML):**"
B "- Activities:"; FEN "$ACTS"
B "- Services:";   FEN "$SVCS"
B "- Receivers:";  FEN "$RCVS"
B "- Providers:";  FEN "$PRVS"
B "## b) URLs y endpoints (http/https/ws/wss)"; FEN "$URLS"
B "**Hosts únicos:**"; FEN "$URL_HOSTS"
B "## c) Claves, tokens y SDKs"
B "**Posibles secretos (patrones conocidos):**"; FEN "$SECRETS"
B "**SDKs / librerías referenciadas:**"; FEN "$SDKS"
B "## d) Indicadores de protecciones (anti-análisis)"
B "_Presencia de cadenas; no implica que estén activas._"; FEN "$PROT"
B "## e) Librerías nativas (.so)"; FEN "$SO_LIST"
[ -n "$PACKERS" ] && { B "**Notables (packer/runtime):**"; FEN "$PACKERS"; }
B "## f) Código descompilado (jadx)"
if [ "$JADX_DID" = 1 ]; then
  B "Fuentes en \`$JADX_OUT/sources\`."
  B "**URLs/endpoints en código:**"; FEN "$J_URLS"
  B "**Posibles secretos en código:**"; FEN "$J_KEYS"
  B "**Protecciones en código:**"; FEN "$J_PROT"
else
  B "$JADX_NOTE"
  B "Para habilitar esta sección en modo bash instala el CLI: \`apt-get install -y jadx\` y re-ejecuta."
  B ""
fi
B "## Resumen"
B "- Package: \`${PKG:-?}\`  |  Modo: ${MODE}"
B "- Permisos: ${N_PERMS}  |  URLs: ${N_URLS} (hosts únicos: ${N_HOSTS})"
B "- DEX: ${#DEX_FILES[@]}  |  Librerías .so: ${#SO_FILES[@]}  |  jadx: $([ "$JADX_DID" = 1 ] && echo sí || echo no)"
B "- Ficheros: apk_report.md, urls.txt, keys.txt, protections.txt, so.txt, components.txt, apk_diag.txt"

# --------------------------------- resumen en consola ----------------------
echo
c_g "============================================================"
c_g " ANÁLISIS DE APK COMPLETADO"
c_g "============================================================"
echo "  Archivo ...... $(basename "$APK")  (${APK_SIZE_H:-?})   modo: $MODE"
echo "  Package ...... ${PKG:-no determinado}"
echo "  Permisos ..... ${N_PERMS}"
echo "  URLs ......... ${N_URLS}  (hosts: ${N_HOSTS})"
echo "  DEX / .so .... ${#DEX_FILES[@]} / ${#SO_FILES[@]}"
echo "  jadx ......... $([ "$JADX_DID" = 1 ] && echo 'sí (jadx_out/)' || echo 'no (usa OpenCode+REA)')"
echo "------------------------------------------------------------"
echo "  Reporte:   $MD"
echo "  Ficheros:  $REPORTS/{urls,keys,protections,so,components,apk_diag}.txt"
echo "  Evidencia: $EXT"
c_g "============================================================"
