#!/usr/bin/env bash
# Prueba opcional e independiente del pipeline local. Solo con autorización de gasto.
set -euo pipefail
if [[ ${1:-} != --test || $# != 1 ]]; then
  echo "Uso: bash venice.sh --test (inferencia externa con posible coste)."
  exit 2
fi
exec python3 -I - <<'PY'
import http.client
import json
import os
import sys
from contextlib import closing

credential = os.environ.get("VENICE_API_KEY")
if not credential:
    sys.exit("Falta VENICE_API_KEY en el entorno del pod.")
model = os.environ.get("VENICE_MODEL") or "glm-5-3-flash-uncensored"
request = {"model": model, "messages": [{"role": "user", "content": "Responde LISTO"}],
           "max_tokens": 16, "temperature": 0}
try:
    with closing(http.client.HTTPSConnection("api.venice.ai", timeout=45)) as client:
        client.request("POST", "/api/v1/chat/completions", json.dumps(request),
                       {"Authorization": "Bearer " + credential, "Content-Type": "application/json"})
        with client.getresponse() as response:
            if response.status != 200:
                sys.exit("El proveedor rechazó la solicitud. Comprueba permisos, modelo y saldo.")
            content = json.loads(response.read(1048576))["choices"][0]["message"]["content"]
            if not isinstance(content, str) or not content.strip():
                sys.exit("El proveedor no devolvió texto.")
except (OSError, http.client.HTTPException, ValueError, IndexError, TypeError, KeyError):
    sys.exit("No se pudo verificar el proveedor externo.")
print("El proveedor respondió a la prueba de inferencia.")
PY
