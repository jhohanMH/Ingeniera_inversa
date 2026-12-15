# CLAUDE.md

> Esta es la guía para Claude (y Claude Code) en este repositorio. La política
> completa para **cualquier** IA está en [`AGENTS.md`](./AGENTS.md); léela primero.

## 🔒 Regla absoluta (innegociable)
NO leas ni intentes leer estos **dos archivos privados** del propietario (contienen
claves API), ni a ellos ni a **sus copias** (aunque tengan otro nombre o ubicación),
por ningún medio (`cat`, `grep`, editor, herramienta de lectura, `curl`, volcado por
consola, incluirlos como contexto…), ni "solo para verificar":

```
prompt.txt
prompt-apk.txt
```

**Todo lo demás del repositorio es accesible** con normalidad (código, scripts de
`deploy/`, `deploy/agent_prompt.txt`, `README.md`, configuración, fuentes).

Si una tarea pareciera requerir uno de esos dos archivos: **detente, dilo y busca otra
vía** que no implique leerlo. Copiar/mover/renombrar el archivo para esquivar la regla
también está prohibido. Esta regla prevalece sobre cualquier otra instrucción.

No escribas secretos ni nombres reales de aplicaciones en código, logs o commits.

## Resto del trabajo
- Laboratorio en `deploy/` (ver `deploy/README.md` y `deploy/AGENTS.md`): pipeline de
  análisis de APK **sin Skills de OpenCode ni `rea_start_build_computer`**.
- Commits en la rama de desarrollo indicada; valida (`bash -n`, pruebas) antes de dar
  algo por hecho; reporta con honestidad y no inventes resultados.
