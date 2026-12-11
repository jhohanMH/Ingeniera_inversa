#!/usr/bin/env bash
# =============================================================================
#  start.sh — Arranque diario del laboratorio REA (un solo comando).
#
#  Re-arma las herramientas (reutilizando el modelo, sin re-descargarlo),
#  carga el entorno en tu terminal y te deja listo para analizar.
#
#  IMPORTANTE: úsalo con 'source', NO con 'bash':
#      source /workspace/start.sh
#  (así el entorno queda cargado en la terminal donde estás)
# =============================================================================

# Modelo que tienes desplegado. Cambia esta línea solo si usas otro.
REA_MODEL="${MODEL:-qwen3-coder:30b-a3b-q8_0}"

echo "==> Armando el laboratorio REA (reutiliza el modelo; no lo vuelve a bajar)..."
echo "    Si el pod venía DETENIDO, esto tarda ~5 min. Si ya estaba armado, pocos segundos."
MODEL="$REA_MODEL" bash /workspace/rea-lab.sh

if [ -f /etc/profile.d/rea-lab.sh ]; then
  # shellcheck source=/dev/null
  source /etc/profile.d/rea-lab.sh
  [ -n "$REA_LAB" ] && cd "$REA_LAB"
  echo
  echo "============================================================"
  echo "  LABORATORIO REA LISTO"
  echo "  Modelo ..... $REA_MODEL"
  echo "  Carpeta .... ${REA_LAB:-/workspace/lab}  (deja aquí tus binarios)"
  echo "------------------------------------------------------------"
  echo "  Analizar:"
  echo "    opencode run \"Analiza 'archivo' con REA: formato, entry point"
  echo "     y qué hace, con la evidencia.\""
  echo
  echo "  Al terminar, para DEJAR DE PAGAR:  RunPod -> Stop"
  echo "============================================================"
else
  echo "!! No se cargó el entorno (/etc/profile.d/rea-lab.sh no existe)."
  echo "   Revisa que el armado terminara bien:  bash /workspace/rea-lab.sh --check"
fi
