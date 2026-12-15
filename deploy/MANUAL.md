# Operación desde la terminal web

1. En RunPod inicia el pod y abre **Connect → Web Terminal**. Usa la sesión
   autenticada. No hace falta exponer ningún puerto HTTP adicional.
2. Carga el laboratorio según el [README](README.md). Si instalaste los
   scripts juntos en `/workspace`, ejecuta `source /workspace/start.sh`.
   El arranque completo requiere permisos de instalación y conexión para
   obtener las dependencias que falten. El modelo y las herramientas pueden
   ocupar decenas de GB. La persistencia depende del volumen del pod.
3. Sube el archivo autorizado mediante la interfaz de archivos del pod
   a `/workspace/lab`. Para trabajar en segundo plano desde esa carpeta usa

   ```bash
   nohup nexus-run app.apk >run.log 2>&1 &
   ```

4. Al reconectar abre la terminal y ejecuta

   ```bash
   source /workspace/start.sh --local
   tail -n 10 run.log
   cat reports/final.md
   ```

   Espera la confirmación de éxito en el log antes de leer el informe.
   Para volver a intentar la redacción con Ollama basta con `nexus-report`.
   Si el laboratorio está ocupado, espera a que termine la operación actual.
5. Guarda los resultados necesarios y pulsa **Stop** en RunPod para detener
   el uso de GPU. Cerrar la pestaña no detiene el pod. El almacenamiento
   puede seguir generando cargos.

## Diagnóstico y actualización

- `bash /workspace/rea-lab.sh --check` realiza comprobaciones locales sin
  descargar software. Devuelve estado distinto de cero si faltan requisitos
  del laboratorio completo. La ausencia del JAR de JADX es un aviso.
- El diagnóstico usa el rango de Node publicado por
  [REA 7.0.0](https://registry.npmjs.org/rea-agents/7.0.0)
  (`^22.23.4 || ^24.22.1 || >=26.12.1`).
- El arranque completo configura Ollama local, Node, OpenCode, REA MCP,
  Ghidra y el JDK. El perfil indica la configuración propia del laboratorio
  mediante `OPENCODE_CONFIG`. El JAR de
  [JADX headless MCP 0.8.1](https://github.com/1013503897/jadx-headless-mcp/releases/tag/v0.8.1)
  se omite si falla su SHA-256. Esta versión cierra el servidor al terminar
  la entrada estándar. Si defines `TEST_JADX_HEADLESS_JAR` con la ruta al JAR
  oficial, la suite prueba el inicio y el cierre sin abrir un APK.
  Un aviso de REA doctor deja la integración MCP sin verificar.
- Para cambiar de modelo local define `MODEL` al iniciar. Para reutilizar
  herramientas instaladas sin pasar por el instalador usa `--local`.
- Para actualizar, despliega de nuevo **todo** `deploy/`, carga el arranque
  y repite el análisis. No mezcles resultados o scripts antiguos. El arranque
  conserva cualquier `AGENTS.md` existente en la carpeta del laboratorio.
- Si usabas la antigua terminal independiente, cierra el acceso público al
  puerto anterior. El nuevo instalador no inicia ni detiene ese servicio.
- El proveedor externo opcional de OpenCode solo se configura si el entorno
  ya proporciona `VENICE_API_KEY`. Se puede seleccionar con `VENICE_MODEL`.
  No se leen archivos de credenciales. `bash venice.sh --test` es una
  prueba externa opcional con posible coste y sin datos del laboratorio.
  Nunca pegues credenciales en comandos, prompts o archivos del repositorio.
  Revoca cualquier credencial que se haya incluido en el historial de Git.
