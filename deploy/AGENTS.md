# AGENTS.md — Reglas del agente para el laboratorio REA (análisis de APK)

Este archivo son las instrucciones que OpenCode debe seguir al analizar un APK en
este laboratorio. Colócalo donde se ejecuta `opencode` (p. ej. `/workspace/lab/AGENTS.md`);
`start.sh` lo copia ahí automáticamente.

## Alcance y autorización
- Analiza **solo** APKs propios o con **autorización explícita**. El objetivo por
  defecto es la app del propio usuario en `/workspace/lab`.

## PROHIBIDO (no hay excepciones)
- ❌ **No uses Skills de OpenCode.** Ni `Skill("lab")`, ni `Skill("android_reverse_engineering")`,
  ni ninguna otra Skill. No leas ni ejecutes `prompt.txt` ni ningún archivo que
  invoque Skills. Si una Skill parece "disponible", **ignórala**.
- ❌ **No uses `rea_start_build_computer`** (es para compilar, no para analizar APK;
  además está prohibido en este flujo).
- ❌ **No inventes** nombres de clases, métodos, endpoints, permisos ni valores.
  Si no lo has visto en la evidencia, dilo: "no encontrado".
- ❌ No descargues ni ejecutes el APK; esto es análisis **estático**.

## OBLIGATORIO
- ✅ Trabaja con **bash + unzip + strings** y con las herramientas MCP de **REA/JADX**
  (`inspect_android_package`, `search_android_classes`, `inspect_android_class`,
  `inspect_android_method`, `trace_android_references`, `inspect_apk_signature`).
- ✅ Antes de razonar, ejecuta el análisis determinista:
  ```bash
  nexus-analyze            # o: bash /workspace/analyze-apk.sh
  ```
  y parte de `/workspace/lab/reports/apk_report.md`.
- ✅ **Cita evidencia** para toda afirmación: ruta de archivo, clase/método, o la
  línea de `/workspace/lab/reports/` de donde sale. Sin evidencia, no es un hallazgo.
- ✅ Si falta una herramienta (p. ej. `jadx` CLI), dilo claramente en vez de suponer.

## Formato de entrega
Entrega un informe con: paquete y firma; permisos y componentes exportados;
endpoints/URLs; secretos/SDKs; protecciones (pinning, root/SafetyNet/Play Integrity,
anti-Frida/Xposed/debug); librerías nativas; y conclusiones con su evidencia citada.
