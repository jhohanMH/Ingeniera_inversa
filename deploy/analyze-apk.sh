#!/usr/bin/env bash
# =============================================================================
#  analyze-apk.sh — Análisis estático COMPLETO de un APK (o contenedor
#  XAPK/APKS) 100% en bash, determinista e idempotente, SIN IA y SIN Skills.
#
#  No invoca Skills de OpenCode, ni prompt.txt, ni rea_start_build_computer.
#
#  Robustez clave: la validación NO usa `unzip -l | grep -q` (eso, bajo
#  pipefail, provoca SIGPIPE 141 en unzip y un FALSO negativo). Se lista el
#  índice del ZIP a un fichero (`unzip -Z1`) y se valida con `grep -Fxq`.
#
#  Uso:
#    bash analyze-apk.sh                 # autodetecta el 1er contenedor válido en /workspace/lab
#    APK_PATH=/ruta/app.apk bash analyze-apk.sh
#    bash analyze-apk.sh /ruta/app.apk
#
#  Salida:
#    /workspace/lab/ext/        -> AndroidManifest.xml, classes*.dex, lib/*/*.so, il2cpp/
#    /workspace/lab/jadx_out/   -> fuentes descompiladas (si existe 'jadx' CLI)
#    /workspace/lab/reports/    -> apk_report.md, urls.txt, keys.txt, protections.txt,
#                                  so.txt, components.txt, apk_diag.txt, native_strings.txt,
#                                  il2cpp_strings.txt (+ si hay jadx: endpoints_jadx.txt,
#                                  secrets_jadx.txt, protections_jadx.txt,
#                                  manifest_decoded.txt, exported.txt)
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
IL2="$EXT/il2cpp"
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
  unzip -l "$1" 2>/dev/null | awk 'NR>3 && $0 !~ /^[- ]+$/ && NF>=4 { $1=$2=$3=""; sub(/^ +/,""); if ($0!="") print }' > "$2"
  [ -s "$2" ]
}
has_root_manifest(){ grep -Fxq "AndroidManifest.xml" "$1" 2>/dev/null || grep -ixq "AndroidManifest.xml" "$1" 2>/dev/null; }
has_code(){ grep -qiE '(^|/)classes[0-9]*\.dex$|(^|/)lib/.+\.so$' "$1" 2>/dev/null; }
STR(){ strings -a "$1" 2>/dev/null; strings -a -e l "$1" 2>/dev/null; }
soft_integrity(){ { echo "# unzip -t (prueba de integridad; informativa, no aborta):"; unzip -t "$1" 2>&1 | tail -n 4; } > "$2" 2>&1 || true; }
hits(){ grep -aEo "$1" "$2" 2>/dev/null | LC_ALL=C sort -u | head -n "${3:-500}"; }
count_present(){ local f="$1"; shift; local t n
  for t in "$@"; do n="$(grep -aic -- "$t" "$f" 2>/dev/null)"; n="${n:-0}"
    [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-28s %s coincidencia(s)\n' "$t" "$n"; done; }

# --------------------------------------------------- 1. resolver el archivo ---
APK="${1:-${APK_PATH:-}}"
if [ -z "${APK}" ]; then
  while IFS= read -r cand; do
    case "$(basename "$cand")" in *.part|*.tmp|*.crdownload|*.download|*.filepart|.*) continue;; esac
    if unzip -l "$cand" >/dev/null 2>&1; then APK="$cand"; break; fi
  done < <(find "$LAB" -maxdepth 1 -type f \( -iname '*.apk' -o -iname '*.xapk' -o -iname '*.apks' \) 2>/dev/null | sort)
fi
[ -n "${APK}" ] || die "no encontré ningún *.apk/*.xapk/*.apks válido en $LAB (pon el archivo ahí o usa APK_PATH=/ruta/app.apk)"
[ -f "${APK}" ] || die "no existe el archivo: $APK"
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"

c_b "==> Archivo: $APK"
APK_SIZE_H="$(du -h "$APK" 2>/dev/null | cut -f1)"
APK_SHA="$( (sha256sum "$APK" 2>/dev/null || echo 'n/a') | awk '{print $1}')"

# --------------------------------------------- 2. validar que es ZIP ---------
unzip -l "$APK" >/dev/null 2>&1 || die "el archivo no es un ZIP válido (¿descarga cortada o incompleta?)."
ENTRIES="/tmp/apk_entries.txt"   # índice del ZIP (sin tuberías -> sin SIGPIPE)
zip_entries "$APK" "$ENTRIES" || die "no pude leer el índice del ZIP (¿archivo corrupto?)."
c_g "    ZIP legible ($(grep -c . "$ENTRIES" 2>/dev/null || echo 0) entradas)."

mkdir -p "$REPORTS"
# idempotencia: limpia reportes derivados de una ejecución anterior (conserva final.md)
rm -f "$REPORTS/endpoints_jadx.txt" "$REPORTS/secrets_jadx.txt" "$REPORTS/protections_jadx.txt" \
      "$REPORTS/manifest_decoded.txt" "$REPORTS/exported.txt" "$REPORTS/deep_diag.txt" 2>/dev/null || true
soft_integrity "$APK" "$DIAG"

# ------------------------------- 3. decidir modo (APK directo / contenedor) --
MODE=""; BASE_APK=""; TARGETS=(); INNER_LIST=""
if has_root_manifest "$ENTRIES"; then
  MODE="direct"; BASE_APK="$APK"; TARGETS=( "$APK" )
elif grep -qiE '\.apk$' "$ENTRIES"; then
  MODE="container"; mkdir -p "$WORK/inner"
  unzip -o -q "$APK" '*.apk' -d "$WORK/inner" 2>/dev/null || true
  mapfile -t TARGETS < <(find "$WORK/inner" -type f -iname '*.apk' 2>/dev/null | sort)
  INNER_LIST="$(printf '%s\n' "${TARGETS[@]:-}" | sed 's#.*/##; /^$/d')"
  if [ "${#TARGETS[@]}" -gt 0 ]; then
    for cand in "${TARGETS[@]}"; do
      ie="$WORK/ie_$(basename "$cand").txt"
      if zip_entries "$cand" "$ie" && has_root_manifest "$ie"; then
        BASE_APK="$cand"; case "$(basename "$cand")" in base*|*base*|*universal*) break;; esac
      fi
    done
    [ -z "$BASE_APK" ] && BASE_APK="${TARGETS[0]}"
  fi
elif has_code "$ENTRIES"; then
  MODE="partial"; BASE_APK=""; TARGETS=( "$APK" )
else
  die "el ZIP no tiene AndroidManifest.xml, ni APK anidado, ni classes*.dex/.so: no parece un APK/contenedor Android."
fi
c_g "    Modo de análisis: $MODE$([ -n "$BASE_APK" ] && echo "  (base: $(basename "$BASE_APK"))")"

# ------------------------------- 4. extraer piezas de cada APK objetivo ------
rm -rf "$EXT"; mkdir -p "$EXT"
BASE_DIR=""; idx=0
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
MANIFEST=""; [ -n "$BASE_DIR" ] && [ -f "$BASE_DIR/AndroidManifest.xml" ] && MANIFEST="$BASE_DIR/AndroidManifest.xml"
mapfile -t DEX_FILES < <(find "$EXT" -type f -iname 'classes*.dex' 2>/dev/null | sort)
mapfile -t SO_FILES  < <(find "$EXT" -path "$IL2/*" -prune -o -type f -path '*/lib/*' -iname '*.so' -print 2>/dev/null | sort)
c_b "==> Extraído a: $EXT  (DEX: ${#DEX_FILES[@]}, .so: ${#SO_FILES[@]}, manifiesto: $([ -n "$MANIFEST" ] && echo sí || echo no))"

# corpus de strings (manifiesto + dex + so)
CORPUS="$WORK/corpus.txt"; MANIFEST_STR="$WORK/manifest_str.txt"; : > "$CORPUS"; : > "$MANIFEST_STR"
[ -n "$MANIFEST" ] && STR "$MANIFEST" >"$MANIFEST_STR" 2>/dev/null
cat "$MANIFEST_STR" >>"$CORPUS" 2>/dev/null || true
[ "${#DEX_FILES[@]}" -gt 0 ] && for f in "${DEX_FILES[@]}"; do STR "$f" >>"$CORPUS" 2>/dev/null; done
[ "${#SO_FILES[@]}"  -gt 0 ] && for f in "${SO_FILES[@]}";  do STR "$f" >>"$CORPUS" 2>/dev/null; done

EFF_APK="${BASE_APK:-$APK}"

# ------------------------------- 5. Unity IL2CPP -----------------------------
IS_IL2CPP=0
grep -qiE 'libil2cpp\.so|global-metadata\.dat' "$ENTRIES" 2>/dev/null && IS_IL2CPP=1
[ "$IS_IL2CPP" = 0 ] && find "$EXT" -iname 'libil2cpp.so' 2>/dev/null | grep -q . && IS_IL2CPP=1
if [ "$IS_IL2CPP" = 1 ]; then
  c_b "==> Unity IL2CPP detectado: extrayendo metadata y libil2cpp.so a $IL2"
  mkdir -p "$IL2"
  unzip -o -q "$EFF_APK" 'assets/bin/Data/Managed/Metadata/global-metadata.dat' -d "$IL2" 2>/dev/null || true
  unzip -o -q "$EFF_APK" 'lib/*/libil2cpp.so' -d "$IL2" 2>/dev/null || true
  META="$(find "$IL2" -iname 'global-metadata.dat' 2>/dev/null | head -1)"
  LIBIL="$(find "$IL2" "$EXT" -iname 'libil2cpp.so' 2>/dev/null | head -1)"
  {
    [ -n "$META" ]  && { echo "### global-metadata.dat ###"; strings -n 6 "$META" 2>/dev/null; echo; }
    [ -n "$LIBIL" ] && { echo "### libil2cpp.so ###";        strings -n 6 "$LIBIL" 2>/dev/null; }
  } > "$REPORTS/il2cpp_strings.txt" 2>/dev/null || true
  [ -s "$REPORTS/il2cpp_strings.txt" ] || echo "(sin strings extraíbles)" > "$REPORTS/il2cpp_strings.txt"
else
  echo "(no es una app Unity IL2CPP: no hay libil2cpp.so ni global-metadata.dat)" > "$REPORTS/il2cpp_strings.txt"
fi

# ------------------------------- 6. strings de librerías nativas relevantes --
mapfile -t ALLSO < <(find "$EXT" -path "$IL2/*" -prune -o -type f -path '*/lib/*' -iname '*.so' -print 2>/dev/null | sort)
: > "$REPORTS/native_strings.txt"
REL='agora|firebase|crashlytics|flutter|reactnative|hermes|sqlcipher|conscrypt|webrtc|grpc|openssl|crypto|ssl|mono|il2cpp|unity|fmod|cocos'
WROTE=0
if [ "${#ALLSO[@]}" -gt 0 ]; then
  for f in "${ALLSO[@]}"; do
    base="$(basename "$f")"
    if printf '%s' "$base" | grep -qiE "$REL"; then
      abi="$(basename "$(dirname "$f")")"
      { echo "### $abi/$base ###"; strings -n 6 "$f" 2>/dev/null | LC_ALL=C sort -u | head -n 4000; echo; } >> "$REPORTS/native_strings.txt"; WROTE=1
    fi
  done
  if [ "$WROTE" = 0 ]; then
    for f in "${ALLSO[@]}"; do
      abi="$(basename "$(dirname "$f")")"; base="$(basename "$f")"
      { echo "### $abi/$base ###"; strings -n 6 "$f" 2>/dev/null | LC_ALL=C sort -u | head -n 2000; echo; } >> "$REPORTS/native_strings.txt"
    done; WROTE=1
  fi
fi
[ "$WROTE" = 1 ] || echo "(sin librerías nativas .so)" > "$REPORTS/native_strings.txt"

# ------------------------------- 7. jadx (si CLI en PATH) --------------------
JADX_DID=0; JADX_NOTE=""
if have jadx; then
  TMO=""; have timeout && TMO="timeout ${JADX_TIMEOUT:-2400}"
  c_b "==> jadx CLI: descompilando fuentes (--no-res) a $JADX_OUT ..."
  rm -rf "$JADX_OUT"; mkdir -p "$JADX_OUT"
  $TMO jadx -q -d "$JADX_OUT" "$EFF_APK" --no-res >"$JADX_OUT/jadx_src.log" 2>&1 || true
  [ -d "$JADX_OUT/sources" ] && JADX_DID=1
  c_b "==> jadx CLI: decodificando manifiesto (--no-src) ..."
  $TMO jadx -q --no-src -d "$JADX_OUT" "$EFF_APK" >"$JADX_OUT/jadx_res.log" 2>&1 || true
  JADX_NOTE="jadx CLI usado$([ "$JADX_DID" = 1 ] && echo ' (fuentes en jadx_out/sources)')."
else
  JHJAR="${REA_JADX_MCP_JAR:-}"; [ -z "$JHJAR" ] && JHJAR="$(ls /root/rea-lab/android/jadx-headless-mcp-*.jar 2>/dev/null | head -1)"
  if [ -n "$JHJAR" ] && [ -f "$JHJAR" ]; then
    JADX_NOTE="jadx CLI no está en PATH. Existe el jar headless-MCP ($JHJAR) pero es un servidor MCP, no un CLI de descompilación: la descompilación completa se delega al MCP de REA/JADX (nexus-report / OpenCode)."
  else
    JADX_NOTE="jadx CLI no está en PATH ni se halló el jar headless-MCP: la descompilación completa se delega al MCP de REA/JADX (nexus-report / OpenCode)."
  fi
  c_y "    $JADX_NOTE"
fi

# reports derivados de jadx (solo si hay jadx_out)
if [ "$JADX_DID" = 1 ] && [ -d "$JADX_OUT/sources" ]; then
  SRC="$JADX_OUT/sources"
  grep -arEo '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$SRC" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u > "$REPORTS/endpoints_jadx.txt"
  [ -s "$REPORTS/endpoints_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/endpoints_jadx.txt"
  { grep -arEo 'AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}|sk-[0-9A-Za-z]{20,}|gh[pousr]_[0-9A-Za-z]{30,}|eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' "$SRC" 2>/dev/null | sed 's#^.*:##' | LC_ALL=C sort -u
    grep -arEoh '(api[_-]?key|client[_-]?secret|secret|token|password|auth[_-]?token)\s*[=:]\s*"[^"]{6,}"' "$SRC" 2>/dev/null | LC_ALL=C sort -u; } > "$REPORTS/secrets_jadx.txt"
  [ -s "$REPORTS/secrets_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/secrets_jadx.txt"
  : > "$REPORTS/protections_jadx.txt"
  for t in CertificatePinner X509TrustManager TrustManager SSLContext HostnameVerifier SafetyNet IntegrityManager StandardIntegrity RootBeer isRooted frida Xposed isDebuggerConnected; do
    n="$(grep -arl -- "$t" "$SRC" 2>/dev/null | grep -c .)"; n="${n:-0}"
    [ "$n" -gt 0 ] 2>/dev/null && printf '  - %-24s en %s archivo(s)\n' "$t" "$n" >> "$REPORTS/protections_jadx.txt"
  done
  [ -s "$REPORTS/protections_jadx.txt" ] || echo "(sin coincidencias)" > "$REPORTS/protections_jadx.txt"
  # manifest_decoded + exported
  MANI_DEC="$JADX_OUT/resources/AndroidManifest.xml"
  if [ -s "$MANI_DEC" ]; then
    cp -f "$MANI_DEC" "$REPORTS/manifest_decoded.txt"
    tr '\n' ' ' < "$MANI_DEC" | sed 's/>/>\n/g' \
      | grep -E '<(activity|activity-alias|service|receiver|provider)[^>]*android:exported="true"' 2>/dev/null \
      | sed -E 's/.*<([a-z-]+)[^>]*android:name="([^"]+)".*/\1  \2/' | LC_ALL=C sort -u > "$REPORTS/exported.txt"
    [ -s "$REPORTS/exported.txt" ] || echo "(no se encontraron componentes con android:exported=\"true\")" > "$REPORTS/exported.txt"
  else
    echo "(jadx no decodificó el manifiesto)" > "$REPORTS/manifest_decoded.txt"
    echo "(manifiesto no decodificado; exported no determinable aquí)" > "$REPORTS/exported.txt"
  fi
fi

# =============================================================================
#  8. análisis a-e (bash) -> ficheros .txt + apk_report.md
# =============================================================================
PKG=""
if have aapt;  then PKG="$(aapt  dump badging "$EFF_APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"; fi
if [ -z "$PKG" ] && have aapt2; then PKG="$(aapt2 dump badging "$EFF_APK" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)"; fi
if [ -z "$PKG" ] && [ -s "$REPORTS/manifest_decoded.txt" ]; then PKG="$(grep -aoE 'package="[^"]+"' "$REPORTS/manifest_decoded.txt" 2>/dev/null | head -1 | sed -E 's/package="([^"]+)"/\1/')"; fi
PERMS="$(hits '[A-Za-z][A-Za-z0-9_.]*\.permission\.[A-Z0-9_]+' "$MANIFEST_STR" 500)"
COMPONENTS="$(hits '([A-Za-z][A-Za-z0-9_]*\.){1,}[A-Za-z0-9_]*(Activity|Service|Receiver|Provider|Application)' "$MANIFEST_STR" 1000)"
if [ -z "$PKG" ] && [ -n "$COMPONENTS" ]; then
  PKG="$(printf '%s\n' "$COMPONENTS" | sed -E 's/(\.[A-Za-z0-9_]+)$//' | awk -F. 'NF>=2{print $1"."$2"."$3}' | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')"
  [ -n "$PKG" ] && PKG="$PKG (heurístico)"
fi
ACTS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Activity$' || true)"
SVCS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Service$'  || true)"
RCVS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Receiver$' || true)"
PRVS="$(printf '%s\n' "$COMPONENTS" | grep -E 'Provider$' || true)"
{ echo "# Package: ${PKG:-no determinado}"
  echo "# Permisos:"; [ -n "$PERMS" ] && printf '%s\n' "$PERMS" || echo "(ninguno)"
  echo "# Activities:"; [ -n "$ACTS" ] && printf '%s\n' "$ACTS" || echo "(ninguno)"
  echo "# Services:";   [ -n "$SVCS" ] && printf '%s\n' "$SVCS" || echo "(ninguno)"
  echo "# Receivers:";  [ -n "$RCVS" ] && printf '%s\n' "$RCVS" || echo "(ninguno)"
  echo "# Providers:";  [ -n "$PRVS" ] && printf '%s\n' "$PRVS" || echo "(ninguno)"; } > "$F_COMP"

URLS="$(hits '(https?|wss?)://[A-Za-z0-9._~:/?#@!$&'"'"'()*+,;=%-]+' "$CORPUS" 2000)"
URL_HOSTS="$(printf '%s\n' "$URLS" | sed -E 's#^[a-z]+://##; s#[/?#].*$##' | LC_ALL=C sort -u | sed '/^$/d')"
{ echo "# URLs / endpoints"; [ -n "$URLS" ] && printf '%s\n' "$URLS" || echo "(sin coincidencias)";
  echo; echo "# Hosts únicos"; [ -n "$URL_HOSTS" ] && printf '%s\n' "$URL_HOSTS" || echo "(ninguno)"; } > "$F_URLS"

SECRETS="$(
  for pat_desc in \
    'AIza[0-9A-Za-z_-]{35}|Google API key' 'AKIA[0-9A-Z]{16}|AWS access key id' \
    'ASIA[0-9A-Z]{16}|AWS temp access key' 'xox[baprs]-[0-9A-Za-z-]{10,}|Slack token' \
    'gh[pousr]_[0-9A-Za-z]{30,}|GitHub token' 'sk-[0-9A-Za-z]{20,}|Clave estilo OpenAI/Stripe' \
    'eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|JWT' \
    'AAAA[A-Za-z0-9_-]{7,}:[A-Za-z0-9_-]{20,}|FCM/GCM server key'; do
    pat="${pat_desc%%|*}"; desc="${pat_desc#*|}"
    m="$(grep -aEo "$pat" "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 40)"
    [ -n "$m" ] && { echo "# $desc"; printf '%s\n' "$m"; echo; }
  done
  grep -aqE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$CORPUS" 2>/dev/null && { echo "# Bloque de clave privada embebida"; echo; }
  gen="$(grep -aiEo '(api[_-]?key|client[_-]?secret|secret|token|password|passwd|auth[_-]?token)["'"'"' :=]{1,3}[A-Za-z0-9/_+.=-]{6,}' "$CORPUS" 2>/dev/null | LC_ALL=C sort -u | head -n 60)"
  [ -n "$gen" ] && { echo "# Asignaciones genéricas (api_key/secret/token/password):"; printf '%s\n' "$gen"; }
)"
SDKS="$(count_present "$CORPUS" firebase firebaseio crashlytics 'google.android.gms' 'play.integrity' safetynet \
  agora onesignal 'com.facebook' admob mapbox sentry amplitude mixpanel branch appsflyer adjust braze stripe paypal \
  mercadopago retrofit okhttp okhttp3 volley grpc realm sqlcipher room 'kotlinx' flutter 'reactnativejni' 'react-native' \
  cordova unity il2cpp xamarin mono bouncycastle conscrypt webrtc)"
{ echo "# Posibles secretos (patrones conocidos)"; [ -n "$SECRETS" ] && printf '%s\n' "$SECRETS" || echo "(sin coincidencias)";
  echo; echo "# SDKs / librerías referenciadas"; [ -n "$SDKS" ] && printf '%s\n' "$SDKS" || echo "(sin coincidencias)"; } > "$F_KEYS"

PROT="$(
  echo "# Pinning / TLS:"; count_present "$CORPUS" CertificatePinner 'okhttp3.CertificatePinner' X509TrustManager TrustManager SSLContext HostnameVerifier setHostnameVerifier NetworkSecurityConfig 'network_security_config'
  echo "# Integridad / root / emulador:"; count_present "$CORPUS" SafetyNet 'safetynet' IntegrityManager 'play.integrity' StandardIntegrity RootBeer isRooted '/system/bin/su' '/system/xbin/su' 'test-keys' Superuser magisk goldfish 'generic_x86' ro.kernel.qemu
  echo "# Anti-hook / anti-debug:"; count_present "$CORPUS" frida 'frida-server' 're.frida' Xposed 'de.robv.android.xposed' isDebuggerConnected 'Debug.isDebuggerConnected' ptrace FLAG_SECURE 'android.os.Debug'
)"
{ echo "# Indicadores de protecciones (presencia de cadenas; verifica en el código)"; printf '%s\n' "$PROT"; } > "$F_PROT"

SO_LIST=""
if [ "${#SO_FILES[@]}" -gt 0 ]; then
  SO_LIST="$(for f in "${SO_FILES[@]}"; do abi="$(basename "$(dirname "$f")")"; sz="$(du -h "$f" 2>/dev/null | cut -f1)"; printf '%-14s %-8s %s\n' "$abi" "${sz:-?}" "$(basename "$f")"; done | LC_ALL=C sort)"
fi
PACKERS=""; [ "${#SO_FILES[@]}" -gt 0 ] && PACKERS="$(printf '%s\n' "${SO_FILES[@]}" | grep -iE 'libjiagu|libDexHelper|libshell|libsecexe|libprotectClass|libtup|libnqshield|libmobisec|libil2cpp|libflutter|libreactnativejni|libmonodroid' | sed 's#.*/##' | sort -u || true)"
{ echo "# Librerías nativas (.so)"; [ -n "$SO_LIST" ] && printf '%s\n' "$SO_LIST" || echo "(sin librerías nativas .so)";
  [ -n "$PACKERS" ] && { echo; echo "# Notables (packer/runtime):"; printf '%s\n' "$PACKERS"; }; } > "$F_SO"

# ------------------------------- diag + estado -------------------------------
{ echo; echo "# Diagnóstico"
  echo "archivo   : $APK"; echo "tamaño    : ${APK_SIZE_H:-?}"; echo "sha256    : ${APK_SHA}"
  echo "modo      : $MODE"; echo "base_apk  : $([ -n "$BASE_APK" ] && basename "$BASE_APK" || echo '(n/a)')"
  echo "manifiesto: $([ -n "$MANIFEST" ] && echo 'sí' || echo 'NO (análisis parcial)')"
  echo "dex / .so : ${#DEX_FILES[@]} / ${#SO_FILES[@]}"; echo "il2cpp    : $([ "$IS_IL2CPP" = 1 ] && echo 'sí' || echo 'no')"
  echo "jadx      : $JADX_NOTE"
  [ "$MODE" = "container" ] && { echo "# APKs internos (contenedor XAPK/APKS):"; [ -n "$INNER_LIST" ] && printf '%s\n' "$INNER_LIST" || echo "(ninguno)"; }
  [ "$MODE" = "partial" ] && echo "# NOTA: sin AndroidManifest.xml en la raíz; se analizó el código igualmente."; } >> "$DIAG"

{ echo "APK=$APK"; echo "BASE_APK=${BASE_APK:-}"; echo "MODE=$MODE"; echo "EXT=$EXT"; echo "JADX_OUT=$JADX_OUT"; } > "$REPORTS/.analyze_state"

# ------------------------------- apk_report.md -------------------------------
: > "$MD"; B(){ printf '%s\n' "$*" >> "$MD"; }
FEN(){ B '```'; if [ -n "$1" ]; then printf '%s\n' "$1" >> "$MD"; else echo "(sin coincidencias)" >> "$MD"; fi; B '```'; B ''; }
N_PERMS="$(printf '%s' "$PERMS" | grep -c . 2>/dev/null)"; N_PERMS="${N_PERMS:-0}"
N_URLS="$(printf '%s' "$URLS" | grep -c . 2>/dev/null)"; N_URLS="${N_URLS:-0}"
N_HOSTS="$(printf '%s' "$URL_HOSTS" | grep -c . 2>/dev/null)"; N_HOSTS="${N_HOSTS:-0}"
B "# Análisis estático de APK — $(basename "$APK")"; B ""
B "- **Archivo:** \`$APK\`"; B "- **Tamaño:** ${APK_SIZE_H:-?}"; B "- **SHA-256:** \`${APK_SHA}\`"
B "- **Fecha:** $(date -u '+%Y-%m-%d %H:%M:%SZ')"
B "- **Modo:** ${MODE}$([ -n "$BASE_APK" ] && echo " (base: $(basename "$BASE_APK"))")"
B "- **Método:** bash + unzip + strings$([ "$JADX_DID" = 1 ] && echo ' + jadx')$([ "$IS_IL2CPP" = 1 ] && echo ' + IL2CPP')"
B ""
B "> Reporte determinista. Evidencia en \`$EXT\` y ficheros en \`$REPORTS\`."
B "> El manifiesto binario (AXML) se lee por heurística de strings salvo que jadx/aapt lo decodifiquen."
B ""
B "## a) Paquete, permisos y componentes"
B "**Package:** \`${PKG:-no determinado}\`"; B ""
B "**Permisos declarados:**"; FEN "$PERMS"
B "**Componentes (heurística; \`exported\` en exported.txt si hay jadx):**"
B "- Activities:"; FEN "$ACTS"; B "- Services:"; FEN "$SVCS"; B "- Receivers:"; FEN "$RCVS"; B "- Providers:"; FEN "$PRVS"
B "## b) URLs y endpoints (http/https/ws/wss)"; FEN "$URLS"; B "**Hosts únicos:**"; FEN "$URL_HOSTS"
B "## c) Claves, tokens y SDKs"; B "**Posibles secretos:**"; FEN "$SECRETS"; B "**SDKs / librerías:**"; FEN "$SDKS"
B "## d) Indicadores de protecciones"; B "_Presencia de cadenas; no implica que estén activas._"; FEN "$PROT"
B "## e) Librerías nativas (.so)"; FEN "$SO_LIST"; [ -n "$PACKERS" ] && { B "**Notables:**"; FEN "$PACKERS"; }
B "## f) IL2CPP / jadx"
B "- IL2CPP: $([ "$IS_IL2CPP" = 1 ] && echo 'sí (ver il2cpp_strings.txt, ext/il2cpp/)' || echo 'no')"
B "- jadx: $JADX_NOTE"
[ "$JADX_DID" = 1 ] && B "- Ficheros: endpoints_jadx.txt, secrets_jadx.txt, protections_jadx.txt, manifest_decoded.txt, exported.txt"
B ""
B "## Resumen"
B "- Package: \`${PKG:-?}\`  |  Modo: ${MODE}  |  IL2CPP: $([ "$IS_IL2CPP" = 1 ] && echo sí || echo no)"
B "- Permisos: ${N_PERMS}  |  URLs: ${N_URLS} (hosts: ${N_HOSTS})  |  DEX: ${#DEX_FILES[@]}  |  .so: ${#SO_FILES[@]}"
B "- Ficheros en reports/: apk_report.md, urls.txt, keys.txt, protections.txt, so.txt, components.txt, apk_diag.txt, native_strings.txt, il2cpp_strings.txt$([ "$JADX_DID" = 1 ] && echo ', endpoints_jadx.txt, secrets_jadx.txt, protections_jadx.txt, manifest_decoded.txt, exported.txt')"

# ------------------------------- consola -------------------------------------
echo
c_g "============================================================"
c_g " ANÁLISIS DE APK COMPLETADO"
c_g "============================================================"
echo "  Archivo ...... $(basename "$APK")  (${APK_SIZE_H:-?})   modo: $MODE"
echo "  Package ...... ${PKG:-no determinado}"
echo "  Permisos ..... ${N_PERMS}   URLs: ${N_URLS} (hosts: ${N_HOSTS})"
echo "  DEX / .so .... ${#DEX_FILES[@]} / ${#SO_FILES[@]}   IL2CPP: $([ "$IS_IL2CPP" = 1 ] && echo sí || echo no)"
echo "  jadx ......... $([ "$JADX_DID" = 1 ] && echo 'sí (jadx_out/)' || echo 'no (se delega a REA MCP)')"
echo "------------------------------------------------------------"
echo "  Reporte:   $MD"
echo "  Ficheros:  $REPORTS/{urls,keys,protections,so,components,apk_diag,native_strings,il2cpp_strings}.txt"
echo "  Evidencia: $EXT"
echo "  Siguiente: nexus-report  (informe final con el agente, sin Skills)"
c_g "============================================================"
