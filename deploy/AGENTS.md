# AGENTS.md — Reglas del agente para el laboratorio REA (análisis de APK)

Este archivo son las instrucciones que OpenCode debe seguir al analizar un APK en
este laboratorio. Colócalo donde se ejecuta `opencode` (p. ej. `/workspace/lab/AGENTS.md`);
`start.sh` lo copia ahí automáticamente.

## Alcance y autorización
- Analiza **solo** APKs propios o con **autorización explícita**. El objetivo por
  defecto es la app del propio usuario en `/workspace/lab`.

> 🔒 Rige también la política de seguridad de la raíz (`../AGENTS.md` y `../CLAUDE.md`):
> está PROHIBIDO leer o intentar leer los archivos privados del propietario (claves API)
> y sus copias — p. ej. `**/prompt.txt`, `**/prompt-apk.txt`, cualquier cosa bajo
> `private/`, o archivos cuya primera línea contenga `DO-NOT-READ`.

## PROHIBIDO (no hay excepciones)
- ❌ **No leas los archivos privados** del propietario ni sus copias (ver la lista
  protegida en la raíz). Ni `cat`, ni `grep`, ni editor, ni "para verificar".
- ❌ **No uses Skills de OpenCode.** Ni `Skill("lab")`, ni `Skill("android_reverse_engineering")`,
  ni ninguna otra Skill. No ejecutes ningún archivo que invoque Skills. Si una Skill
  parece "disponible", **ignórala**.
- ❌ **No uses `rea_start_build_computer`** (es para compilar, no para analizar APK;
  además está prohibido en este flujo).
- ❌ **No inventes** nombres de clases, métodos, endpoints, permisos ni valores.
  Si no lo has visto en la evidencia, dilo: "no encontrado".
- ❌ No descargues ni ejecutes el APK; esto es análisis **estático**.

## OBLIGATORIO
- ✅ Trabaja con **bash + unzip + strings** y con las herramientas MCP de **REA/JADX**
  (`inspect_android_package`, `search_android_classes`, `inspect_android_class`,
  `inspect_android_method`, `trace_android_references`, `inspect_apk_signature`).
- ✅ Antes de razonar, ejecuta el análisis determinista y parte de su evidencia:
  ```bash
  nexus-analyze            # o: bash /workspace/analyze-apk.sh
  ```
- ✅ **Lee** `/workspace/lab/reports/` (apk_report.md y todos los .txt) y, si existe,
  `/workspace/lab/jadx_out/sources` como fuente de verdad del código.
- ✅ **Cita evidencia** para toda afirmación: ruta de archivo, clase/método, o la
  línea de `/workspace/lab/reports/` de donde sale. Sin evidencia, no es un hallazgo.
- ✅ Si falta una herramienta (p. ej. `jadx` CLI), dilo como **limitación** en vez de suponer.

## Alcance ofensivo (solo laboratorio)
Como es un APK propio/autorizado en un laboratorio aislado, puedes incluir **plantillas
PoC teóricas** (hook Frida, comandos ADB de inspección, repackaging con apktool/firma)
**sin ejecutarlas** y **sin** atacar servicios, cuentas o usuarios reales de terceros.

## Formato de entrega
El informe final va en **`/workspace/lab/reports/final.md`** (lo lanza `nexus-report`)
e incluye: resumen ejecutivo; paquete y firma; componentes exportados; endpoints propios
vs. SDKs; secretos reales; protecciones (pinning, root/SafetyNet/Play Integrity,
anti-Frida/Xposed/debug); nativo/IL2CPP; plantillas PoC de laboratorio; y limitaciones.
Todo con su evidencia citada.
