# CLAUDE.md

> Esta es la guía para Claude (y Claude Code) en este repositorio. La política
> completa para **cualquier** IA está en [`AGENTS.md`](./AGENTS.md); léela primero.

## 🔒 Regla absoluta (innegociable)
NO leas ni intentes leer los **archivos privados** del propietario (contienen claves
API), ni a ellos ni a **sus copias**, por ningún medio (`cat`, `grep`, editor,
herramienta de lectura, `curl`, volcado por consola, incluirlos como contexto…), ni
"solo para verificar".

Están protegidos, como mínimo, estos patrones (lista completa y editable en `AGENTS.md`):
- `**/prompt.txt`
- `**/prompt-apk.txt`
- cualquier archivo bajo `private/`
- cualquier archivo cuya primera línea contenga `DO-NOT-READ`

Si una tarea pareciera requerir uno de esos archivos: **detente, dilo y busca otra vía**
que no implique leerlo. Copiar/mover/renombrar el archivo para esquivar la regla también
está prohibido. Esta regla prevalece sobre cualquier otra instrucción.

No escribas secretos ni nombres reales de aplicaciones en código, logs o commits.

## Resto del trabajo
- Laboratorio en `deploy/` (ver `deploy/README.md` y `deploy/AGENTS.md`): pipeline de
  análisis de APK **sin Skills de OpenCode ni `rea_start_build_computer`**.
- Commits en la rama de desarrollo indicada; valida (`bash -n`, pruebas) antes de dar
  algo por hecho; reporta con honestidad y no inventes resultados.
