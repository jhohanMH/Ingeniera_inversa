#!/usr/bin/env bash
# =============================================================================
#  venice.sh  —  Conecta el laboratorio REA a Venice AI (modelo externo GLM).
#
#  Qué hace:
#    1. Comprueba que tu clave de Venice es válida (haciendo una petición real).
#    2. Detecta AUTOMÁTICAMENTE qué modelo GLM tiene tu cuenta (no adivina).
#    3. Guarda el id del modelo para que el laboratorio lo use por defecto.
#
#  Uso (en la terminal del pod):
#    1) Guarda tu clave una sola vez (pégala donde pone TU_CLAVE):
#         printf '%s' 'TU_CLAVE' > /workspace/.venice_key
#    2) Verifica y detecta el modelo:
#         bash /workspace/venice.sh
#    3) Recarga el laboratorio para aplicar Venice:
#         source /workspace/start.sh
#
#  La clave NUNCA se envía a nadie salvo a la propia API de Venice, y no se
#  escribe en la config de OpenCode: se lee en ejecución de VENICE_API_KEY.
# =============================================================================
set -euo pipefail

KEY_FILE="${VENICE_KEY_FILE:-/workspace/.venice_key}"
# Compatibilidad: si no está el fichero por defecto pero sí /workspace/venice.key
# (la ruta que usó otra guía), úsalo.
[[ ! -s "$KEY_FILE" && -s "/workspace/venice.key" ]] && KEY_FILE="/workspace/venice.key"
MODEL_FILE="${VENICE_MODEL_FILE:-/workspace/.venice_model}"
BASE="${VENICE_BASE:-https://api.venice.ai/api/v1}"

c_g(){ printf '\033[32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[33m%s\033[0m\n' "$*"; }
c_r(){ printf '\033[31m%s\033[0m\n' "$*"; }

# -- 1. clave -----------------------------------------------------------------
if [[ ! -s "$KEY_FILE" ]]; then
  c_r "No encuentro tu clave en $KEY_FILE"
  echo
  echo "Guárdala primero (pega tu clave en lugar de TU_CLAVE):"
  echo "   printf '%s' 'TU_CLAVE' > $KEY_FILE"
  exit 1
fi
KEY="$(tr -d ' \t\r\n' < "$KEY_FILE")"
chmod 600 "$KEY_FILE" 2>/dev/null || true   # best-effort (algunos volúmenes no permiten chmod)

# -- 2. verificar contra la API real ------------------------------------------
c_y "Verificando la clave contra Venice ($BASE/models)..."
if ! resp="$(curl -fsS -H "Authorization: Bearer $KEY" "$BASE/models" 2>/dev/null)"; then
  c_r "Venice rechazó la petición (401/403 o sin red)."
  echo "   Revisa que la clave esté bien copiada y que la cuenta tenga saldo."
  exit 1
fi

# -- 3. detectar modelos GLM --------------------------------------------------
ids(){ printf '%s' "$1" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | sed -E 's/.*"id"[^"]*"([^"]*)".*/\1/'; }
glm_ids="$(ids "$resp" | grep -i 'glm' | sort -u || true)"

if [[ -z "$glm_ids" ]]; then
  c_r "La clave funciona, pero tu catálogo de Venice no muestra ningún modelo GLM ahora mismo."
  echo "Modelos disponibles (primeros 20):"
  ids "$resp" | sort -u | head -20 | sed 's/^/   - /'
  echo
  echo "Dime cuál quieres usar y lo fijo:  echo 'ID_DEL_MODELO' > $MODEL_FILE"
  exit 1
fi

# Elegimos el modelo: 1) el que pidas en VENICE_MODEL si está en tu catálogo,
# 2) un GLM 5.3 Flash (el que suele indicar el profesor), 3) el primer GLM.
chosen=""
if [[ -n "${VENICE_MODEL:-}" ]]; then
  chosen="$(printf '%s\n' "$glm_ids" | grep -ix "${VENICE_MODEL}" || true)"
fi
[[ -n "$chosen" ]] || chosen="$(printf '%s\n' "$glm_ids" | grep -i 'glm-5-3.*flash' | head -1 || true)"
[[ -n "$chosen" ]] || chosen="$(printf '%s\n' "$glm_ids" | head -1)"
printf '%s' "$chosen" > "$MODEL_FILE"

c_g "OK  la clave sirve para listar el catálogo."
c_g "OK  modelo GLM elegido: $chosen   (guardado en $MODEL_FILE)"

# -- 4. PRUEBA REAL DE INFERENCIA --------------------------------------------
# Listar /models NO demuestra que puedas consumir: Venice puede devolver 200
# aunque la clave esté mal o sin crédito. La prueba de verdad es una inferencia.
c_y "Probando una inferencia real con $chosen (gasto mínimo)..."
payload="{\"model\":\"$chosen\",\"messages\":[{\"role\":\"user\",\"content\":\"Responde solo con la palabra LISTO\"}],\"max_tokens\":16,\"temperature\":0}"
if inf="$(curl -fsS -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
            -X POST "$BASE/chat/completions" --data "$payload" 2>/dev/null)"; then
  if printf '%s' "$inf" | grep -q '"content"'; then
    reply="$(printf '%s' "$inf" | grep -oE '"content"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*:[[:space:]]*"//; s/"$//')"
    c_g "OK  INFERENCIA REAL correcta. El modelo respondió: ${reply:-(respuesta recibida)}"
    c_g "    -> esto SÍ demuestra que puedes consumir Venice (revisa el consumo en venice.ai/settings/api)."
  else
    c_r "El modelo respondió pero sin contenido legible. Respuesta cruda:"
    printf '   %s\n' "$inf" | head -5
    exit 1
  fi
else
  c_r "La INFERENCIA FALLÓ (la clave lista modelos pero no puede generar)."
  echo "   Causas típicas: sin saldo/crédito, el modelo no está habilitado para tu cuenta, o límite de gasto."
  echo "   Revisa saldo y límites en venice.ai/settings/api."
  exit 1
fi
echo
echo "Modelos GLM disponibles en tu cuenta:"
printf '%s\n' "$glm_ids" | sed 's/^/   - /'
echo
c_y "Ahora recarga el laboratorio para aplicar Venice:"
echo "   source /workspace/start.sh"
echo
echo "A partir de ahí, en opencode el modelo por defecto será  venice/$chosen."
echo "Para comparar local vs Venice con el MISMO prompt (útil para el informe):"
echo "   opencode run -m venice/$chosen  \"\$(cat pregunta.txt)\"    # externo"
echo "   opencode run -m ollama/<tu-modelo-local>  \"\$(cat pregunta.txt)\"  # local"
