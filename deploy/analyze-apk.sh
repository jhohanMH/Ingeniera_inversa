#!/usr/bin/env bash
# =============================================================================
#  analyze-apk.sh — Análisis estático de un APK SIN Skills de OpenCode.
#
#  Todo es bash + unzip + strings (+ jadx si está instalado como CLI). No invoca
#  Skills de OpenCode, ni prompt.txt, ni rea_start_build_computer. Es
#  determinista e idempotente: lo puedes volver a ejecutar sin dejar basura.
#
#  Uso:
#    bash analyze-apk.sh                 # autodetecta el 1er *.apk en /workspace/lab
#    APK_PATH=/ruta/app.apk bash analyze-apk.sh
#    bash analyze-apk.sh /ruta/app.apk   # también acepta la ruta como argumento
#
#  Salida:
#    /workspace/lab/ext/        -> AndroidManifest.xml, classes*.dex, lib/*/*.so
#    /workspace/lab/reports/    -> apk_report.md  y  apk_report.txt
#    /workspace/lab/jadx_out/   -> fuentes descompiladas (solo si existe 'jadx' CLI)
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
TXT="$REPORTS/apk_report.txt"

# ------------------------------------------------------------- utilidades -----
c_b(){ printf '\033[1;34m%s\033[0m\n' "$*"; }
c_g(){ printf '\033[1;32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[1;33m%s\033[0m\n' "$*"; }
die(){ printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }

have unzip   || die "falta 'unzip' (apt-get install -y unzip)"
have strings || die "falta 'strings' (apt-get install -y binutils)"

# --------------------------------------------------- 1. resolver el APK ------
APK="${1:-${APK_PATH:-}}"
if [ -z "${APK}" ]; then
  APK="$(find "$LAB" -maxdepth 1 -type f -iname '*.apk' 2>/dev/null | sort | head -1)"
fi
[ -n "${APK}" ] || die "no encontré ningún *.apk en $LAB (pon el APK ahí o usa APK_PATH=/ruta/app.apk)"
[ -f "${APK}" ] || die "no existe el archivo: $APK"
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"   # ruta absoluta

c_b "==> APK: $APK"
APK_SIZE_H="$(du -h "$APK" 2>/dev/null | cut -f1)"
APK_SHA="$( (sha256sum "$APK" 2>/dev/null || echo 'n/a') | awk '{print $1}')"

# --------------------------------------------- 2. validar que es ZIP/APK -----
if ! unzip -l "$APK" >/dev/null 2>&1; then
  die "el archivo no es un ZIP/APK válido (¿descarga cortada o incompleta?)."
fi
if ! unzip -l "$APK" 2>/dev/null | grep -q 'AndroidManifest.xml'; then
  die "el ZIP no contiene AndroidManifest.xml: no parece un APK (o está truncado)."
fi
c_g "    APK válido (ZIP con AndroidManifest.xml)."

# ------------------------------------------- 3. preparar carpetas (limpio) ---
rm -rf "$EXT" "$REPORTS"
mkdir -p "$EXT" "$REPORTS"

# ------------------------------------------ 4. extraer piezas relevantes -----
c_b "==> Extrayendo manifiesto, DEX y librerías nativas a: $EXT"
unzip -o -q "$APK" 'AndroidManifest.xml' -d "$EXT" 2>/dev/null || true
unzip -o -q "$APK" 'classes*.dex'        -d "$EXT" 2>/dev/null || true
unzip -o -q "$APK" 'lib/*'               -d "$EXT" 2>/dev/null || true

MANIFEST="$EXT/AndroidManifest.xml"
mapfile -t DEX_FILES < <(find "$EXT" -maxdepth 1 -type f -iname 'classes*.dex' 2>/dev/null | sort)
mapfile -t SO_FILES  < <(find "$EXT/lib" -type f -iname '*.so' 2>/dev/null | sort)

# strings robusto: ASCII (8-bit) + UTF-16LE (típico en recursos Android)
STR(){ strings -a "$1" 2>/dev/null; strings -a -e l "$1" 2>/dev/null; }

# corpus de strings (manifiesto + dex + so) para búsquedas de contenido
CORPUS="$(mktemp)"; MANIFEST_STR="$(mktemp)"
trap 'rm -f "$CORPUS" "$MANIFEST_STR"' EXIT
[ -f "$MANIFEST" ] && STR "$MANIFEST" >"$MANIFEST_STR" 2>/dev/null || true
cat "$MANIFEST_STR" >>"$CORPUS" 2>/dev/null || true
for f in "${DEX_FILES[@]}"; do [ -f "$f" ] && STR "$f" >>"$CORPUS" 2>/dev/null; done
for f in "${SO_FILES[@]}";  do [ -f "$f" ] && STR "$f" >>"$CORPUS" 2>/dev/null; done

# --------------------------------------- 5. (opcional) decompilar con jadx ---
JADX_DID=0
if have jadx; then
  c_b "==> jadx CLI detectado: descompilando DEX a $JADX_OUT (puede tardar)..."
  rm -rf "$JADX_OUT"; mkdir -p "$JADX_OUT"
  TMO=""; have timeout && TMO="timeout ${JADX_TIMEOUT:-1800}"
  if $TMO jadx -q -d "$JADX_OUT" "$APK" >"$JADX_OUT/jadx.log" 2>&1; then
    JADX_DID=1; c_g "    jadx OK (fuentes en $JADX_OUT/sources)."
  else
    c_y "    jadx terminó con avisos/timeout (revisa $JADX_OUT/jadx.log); uso igualmente lo que generó."
    [ -d "$JADX_OUT/sources" ] && JADX_DID=1
  fi
fi

# =============================================================================
#  Helpers de reporte: se escribe en Markdown ($MD) y luego se deriva el .txt
# =============================================================================
: > "$MD"
H(){ printf '%s\n\n' "$*" >> "$MD"; }     # título / párrafo
B(){ printf '%s\n'   "$*" >> "$MD"; }     # línea cruda
FENCE_OPEN(){ printf '```\n' >> "$MD"; }
FENCE_CLOSE(){ printf '```\n\n' >> "$MD"; }
# lee líneas por stdin y las escribe dentro de un bloque; si no hay, pone marca
emit_block(){ local body; body="$(cat)"; FENCE_OPEN
  if [ -n "$body" ]; then printf '%s\n' "$body" >> "$MD"; else echo "(sin coincidencias)" >> "$MD"; fi
  FENCE_CLOSE; }

# grep de patrón sobre un fichero de strings; devuelve únicos (limitado)
hits(){ # $1=patron ERE  $2=fichero  $3=limite(opcional)
  local lim="${3:-500}"
  grep -aEo "$1" "$2" 2>/dev/null | LC_ALL=C sort -u | head -n "$lim"
}
hits_i(){ # igual pero case-insensitive
  local lim="${3:-500}"
  grep -aiEo "$1" "$2" 2>/dev/null | LC_ALL=C sort -u | head -n "$lim"
}
count_present(){ # imprime "palabra (N)" por cada término presente en el corpus
  local f="$1"; shift
  local t n
  for t in "$@"; do
    n="$(grep -aic -- "$t" "$f" 2>/dev/null)"; n="${n:-0}"
    [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-28s %s coincidencia(s)\n' "$t" "$n"
  done
}

# =============================================================================
#  CONTENIDO DEL REPORTE
# =============================================================================
H "# Análisis estático de APK — $(basename "$APK")"
B "- **Archivo:** \`$APK\`"
B "- **Tamaño:** ${APK_SIZE_H:-?}"
B "- **SHA-256:** \`${APK_SHA}\`"
B "- **Fecha:** $(date -u '+%Y-%m-%d %H:%M:%SZ')"
B "- **Método:** bash + unzip + strings$([ "$JADX_DID" = 1 ] && echo ' + jadx (descompilado)')"
B ""
B "> Reporte determinista. Toda afirmación sale de la evidencia extraída en"
B "> \`$EXT\`$([ "$JADX_DID" = 1 ] && echo " y \`$JADX_OUT\`"). El manifiesto binario (AXML) se lee por heurística de"
B "> strings salvo que jadx/aapt lo decodifiquen; verifica siempre en el código."
B ""

# ----- (a) package + permisos + componentes --------------------------------
H "## a) Paquete, permisos y componentes"

# package: aapt > jadx manifest > heurística por prefijo de clases
PKG=""
if have aapt; then
  PKG="$(aapt dump badging "$APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"
elif have aapt2; then
  PKG="$(aapt2 dump badging "$APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"
fi
if [ -z "$PKG" ] && [ "$JADX_DID" = 1 ] && [ -f "$JADX_OUT/resources/AndroidManifest.xml" ]; then
  PKG="$(grep -aoE 'package="[^"]+"' "$JADX_OUT/resources/AndroidManifest.xml" 2>/dev/null | head -1 | sed -E 's/package="([^"]+)"/\1/')"
fi
COMPONENTS="$(hits '([A-Za-z][A-Za-z0-9_]*\.){1,}[A-Za-z0-9_]*(Activity|Service|Receiver|Provider|Application)' "$MANIFEST_STR" 1000)"
if [ -z "$PKG" ]; then
  PKG="$(printf '%s\n' "$COMPONENTS" | sed -E 's/(\.[A-Za-z0-9_]+)$//' \
        | awk -F. 'NF>=2{print $1"."$2"."$3}' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')"
  [ -n "$PKG" ] && PKG="$PKG (heurístico)"
fi
B "**Package:** \`${PKG:-no determinado}\`"
B ""

B "**Permisos declarados:**"
FENCE_OPEN
PERMS="$(hits '[A-Za-z][A-Za-z0-9_.]*\.permission\.[A-Z0-9_]+' "$MANIFEST_STR" 500)"
if [ -n "$PERMS" ]; then printf '%s\n' "$PERMS" >> "$MD"; else echo "(ninguno detectado por strings)" >> "$MD"; fi
FENCE_CLOSE

B "**Componentes visibles (heurística sobre el manifiesto):**"
B "_No se puede afirmar \`exported\` sin decodificar el AXML; confírmalo con jadx/aapt._"
for kind in Activity Service Receiver Provider; do
  LIST="$(printf '%s\n' "$COMPONENTS" | grep -E "${kind}\$" || true)"
  B ""
  B "- **${kind}:**"
  if [ -n "$LIST" ]; then
    FENCE_OPEN; printf '%s\n' "$LIST" | head -n 200 >> "$MD"; FENCE_CLOSE
  else
    B "  (ninguno detectado)"
  fi
done
B ""

# ----- (b) URLs / endpoints -------------------------------------------------
H "## b) URLs y endpoints (http/https/ws/wss)"
URLS="$(hits '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$CORPUS" 1000)"
FENCE_OPEN
if [ -n "$URLS" ]; then printf '%s\n' "$URLS" >> "$MD"; else echo "(sin coincidencias)" >> "$MD"; fi
FENCE_CLOSE
URL_HOSTS="$(printf '%s\n' "$URLS" | sed -E 's#^[a-z]+://##; s#[/?#].*$##' | LC_ALL=C sort -u | head -n 200)"
B "**Hosts únicos:**"
FENCE_OPEN
if [ -n "$URL_HOSTS" ]; then printf '%s\n' "$URL_HOSTS" >> "$MD"; else echo "(ninguno)" >> "$MD"; fi
FENCE_CLOSE

# ----- (c) claves / tokens / SDKs ------------------------------------------
H "## c) Claves, tokens y SDKs"
B "**Posibles secretos (patrones conocidos):**"
{
  for pat_desc in \
    'AIza[0-9A-Za-z_-]{35}|Google API key' \
    'AKIA[0-9A-Z]{16}|AWS access key id' \
    'ASIA[0-9A-Z]{16}|AWS temp access key' \
    'xox[baprs]-[0-9A-Za-z-]{10,}|Slack token' \
    'gh[pousr]_[0-9A-Za-z]{30,}|GitHub token' \
    'sk-[0-9A-Za-z]{20,}|Clave estilo OpenAI/Stripe' \
    'eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|JWT' \
    'AAAA[A-Za-z0-9_-]{7,}:[A-Za-z0-9_-]{20,}|FCM/GCM server key' ; do
    pat="${pat_desc%%|*}"; desc="${pat_desc#*|}"
    m="$(grep -aEo "$pat" "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 40)"
    if [ -n "$m" ]; then echo "# $desc"; printf '%s\n' "$m"; echo; fi
  done
  if grep -aqE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$CORPUS" 2>/dev/null; then
    echo "# Bloque de clave privada embebida (-----BEGIN ... PRIVATE KEY-----)"; echo
  fi
  gen="$(grep -aiE '(api[_-]?key|client[_-]?secret|secret|token|password|passwd|auth[_-]?token)["'"'"' :=]{1,3}[A-Za-z0-9/_+.=-]{6,}' "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 60)"
  if [ -n "$gen" ]; then echo "# Asignaciones genéricas (api_key/secret/token/password):"; printf '%s\n' "$gen"; fi
} | emit_block

B "**SDKs / librerías referenciadas:**"
count_present "$CORPUS" \
  firebase firebaseio crashlytics 'google.android.gms' 'play.integrity' safetynet \
  agora onesignal 'com.facebook' admob mapbox sentry amplitude mixpanel branch \
  appsflyer adjust braze stripe paypal mercadopago retrofit okhttp okhttp3 volley \
  grpc realm sqlcipher room 'kotlinx' flutter 'reactnativejni' 'react-native' \
  cordova unity il2cpp xamarin mono bouncycastle conscrypt webrtc | emit_block

# ----- (d) indicadores de protección ---------------------------------------
H "## d) Indicadores de protecciones (anti-análisis)"
B "_Presencia de cadenas; no implica que estén activas. Verifica en el código._"
{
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
} | emit_block

# ----- (e) librerías nativas .so -------------------------------------------
H "## e) Librerías nativas (.so)"
{
  if [ "${#SO_FILES[@]}" -gt 0 ]; then
    for f in "${SO_FILES[@]}"; do
      abi="$(basename "$(dirname "$f")")"
      sz="$(du -h "$f" 2>/dev/null | cut -f1)"
      printf '%-14s %-8s %s\n' "$abi" "${sz:-?}" "$(basename "$f")"
    done | LC_ALL=C sort
  else
    echo "(sin librerías nativas .so)"
  fi
} | emit_block
# empaquetadores/protectores nativos frecuentes
PACKERS="$(printf '%s\n' "${SO_FILES[@]}" | grep -iE 'libjiagu|libDexHelper|libshell|libsecexe|libprotectClass|libtup|libnqshield|libmobisec|libil2cpp|libflutter|libreactnativejni|libmonodroid' || true)"
if [ -n "$PACKERS" ]; then
  B "**Librerías notables (packer/runtime detectado):**"
  FENCE_OPEN; printf '%s\n' "$PACKERS" | sed 's#.*/##' | sort -u >> "$MD"; FENCE_CLOSE
fi

# ----- (f) hallazgos en código descompilado (jadx) -------------------------
H "## f) Código descompilado (jadx)"
if [ "$JADX_DID" = 1 ] && [ -d "$JADX_OUT/sources" ]; then
  B "Fuentes en \`$JADX_OUT/sources\`. Búsquedas sobre el código:"
  JGREP(){ grep -arEo "$1" "$JADX_OUT/sources" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u | head -n "${2:-200}"; }
  B ""
  B "**URLs/endpoints en código:**"
  FENCE_OPEN; j="$(JGREP '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' 400)"; [ -n "$j" ] && printf '%s\n' "$j" >> "$MD" || echo "(sin coincidencias)" >> "$MD"; FENCE_CLOSE
  B "**Posibles secretos en código:**"
  FENCE_OPEN
  j="$(grep -arEo 'AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|sk-[0-9A-Za-z]{20,}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' "$JADX_OUT/sources" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u | head -n 60)"
  [ -n "$j" ] && printf '%s\n' "$j" >> "$MD" || echo "(sin coincidencias)" >> "$MD"
  FENCE_CLOSE
  B "**Protecciones en código:**"
  {
    for t in CertificatePinner X509TrustManager SSLContext SafetyNet IntegrityManager RootBeer isRooted frida Xposed isDebuggerConnected; do
      n="$(grep -arl -- "$t" "$JADX_OUT/sources" 2>/dev/null | grep -c .)"; n="${n:-0}"
      [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-24s en %s archivo(s)\n' "$t" "$n"
    done
  } | emit_block
else
  B "jadx CLI no disponible: sección omitida. La descompilación completa la hace el"
  B "agente OpenCode con las herramientas de REA/JADX (MCP). Para habilitar esta"
  B "sección en modo bash, instala el CLI:  \`apt-get install -y jadx\`  (o descarga"
  B "el release oficial de jadx) y vuelve a ejecutar."
fi
B ""

# ----- resumen al final del .md --------------------------------------------
N_PERMS="$(printf '%s' "$PERMS" | grep -c . 2>/dev/null)"; N_PERMS="${N_PERMS:-0}"
N_URLS="$(printf '%s' "$URLS" | grep -c . 2>/dev/null)"; N_URLS="${N_URLS:-0}"
N_HOSTS="$(printf '%s' "$URL_HOSTS" | grep -c . 2>/dev/null)"; N_HOSTS="${N_HOSTS:-0}"
N_SO="${#SO_FILES[@]}"
N_DEX="${#DEX_FILES[@]}"
H "## Resumen"
B "- Package: \`${PKG:-?}\`"
B "- Permisos: ${N_PERMS} | URLs: ${N_URLS} (hosts únicos: ${N_HOSTS})"
B "- DEX: ${N_DEX} | Librerías .so: ${N_SO}"
B "- Descompilado jadx: $([ "$JADX_DID" = 1 ] && echo 'sí' || echo 'no')"
B "- Evidencia: \`$EXT\` y \`$MD\`"

# --------------------------------- derivar .txt (texto plano) --------------
sed -E 's/^#{1,6} //; s/\*\*//g; s/`//g; s/^```.*$//; s/^- /• /' "$MD" > "$TXT"

# --------------------------------- resumen en consola ----------------------
echo
c_g "============================================================"
c_g " ANÁLISIS DE APK COMPLETADO"
c_g "============================================================"
echo "  APK .......... $(basename "$APK")  (${APK_SIZE_H:-?})"
echo "  Package ...... ${PKG:-no determinado}"
echo "  Permisos ..... ${N_PERMS}"
echo "  URLs ......... ${N_URLS}  (hosts: ${N_HOSTS})"
echo "  DEX / .so .... ${N_DEX} / ${N_SO}"
echo "  jadx ......... $([ "$JADX_DID" = 1 ] && echo 'sí (jadx_out/)' || echo 'no (usa OpenCode+REA para descompilar)')"
echo "------------------------------------------------------------"
echo "  Reporte:  $MD"
echo "            $TXT"
echo "  Evidencia: $EXT"
c_g "============================================================"
