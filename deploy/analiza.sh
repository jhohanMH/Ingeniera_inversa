#!/usr/bin/env bash
# =============================================================================
#  analiza.sh — Lanza un análisis de REA leyendo el prompt desde un archivo,
#  para no tener que escribir comandos largos en el teclado del móvil.
#
#  Uso:
#    1) Escribe tu pregunta (cómodo, en Jupyter) en:  /workspace/lab/pregunta.txt
#    2) Ejecuta:  bash /workspace/analiza.sh
#
#  Opcional: pásale otro archivo de prompt:  bash /workspace/analiza.sh otra.txt
# =============================================================================
[ -f /etc/profile.d/rea-lab.sh ] && . /etc/profile.d/rea-lab.sh
LAB="${REA_LAB:-/workspace/lab}"
PROMPT_FILE="${1:-$LAB/pregunta.txt}"

if [ ! -f "$PROMPT_FILE" ]; then
  echo "No existe el archivo de prompt: $PROMPT_FILE"
  echo "Crea '$LAB/pregunta.txt' (por ejemplo en Jupyter Lab) con tu pregunta y vuelve a ejecutar."
  exit 1
fi

cd "$LAB" || exit 1
echo "==> Lanzando REA con el prompt de: $PROMPT_FILE"
echo "---"
cat "$PROMPT_FILE"
echo "---"
opencode run "$(cat "$PROMPT_FILE")"
