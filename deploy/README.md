# Laboratorio REA en RunPod

Usa la **Web Terminal autenticada** de RunPod en una imagen Linux Debian/Ubuntu.
Instala la carpeta `deploy/` completa y conserva juntos los scripts de la misma
revisión. Si usas el checkout en `/workspace/Ingeniera_inversa`, entra en
`deploy/` y ejecuta `source ./start.sh`. Si ya copiaste su contenido directamente
en `/workspace`, usa el primer comando de abajo.

## Desde el móvil

```bash
source /workspace/start.sh
nexus-run
cat reports/final.md
```

El arranque entra en `/workspace/lab` (o `REA_LAB`). Antes de `nexus-run`, sube
ahí un APK propio o autorizado. Con varios archivos, selecciona uno con
`nexus-run app.apk`. Para separar los pasos o regenerar solo el informe usa

```bash
nexus-analyze && nexus-report
```

Para instalar solo el decodificador de Android en Linux x86-64, usa
`source /workspace/start.sh --android`. Descarga AAPT2 de Google Maven,
verifica el SHA-256 del paquete y del ejecutable y reutiliza la instalación.
Este modo no instala modelos ni servidores.

Para reconectar sin descargas, usa `source /workspace/start.sh --local`.
Se requieren Bash, Python 3.10+, GNU strings (binutils), grep, unzip, flock, /proc
y un sistema de archivos con bloqueo de directorio. Este modo omite el
instalador y aprovecha Ollama si ya está activo. Sin modelo local se genera el
respaldo. Para tareas largas y diagnóstico consulta el [manual](MANUAL.md).

## Qué se comprueba

- `nexus-analyze` ejecuta `analyze-apk.sh` y `apk_inventory.py`. El argumento
  tiene prioridad sobre `APK_PATH`. Sin ambos se prueba por orden de nombre el
  primer APK, XAPK o APKS válido y visible de la carpeta. También admite un
  ZIP por ruta explícita. Usa archivos regulares sin enlaces.
- Se guarda cada índice completo con `unzip -Z1` en un temporal y después se
  comprueba el manifiesto en la raíz con `grep -Fxq`. No hay tubería entre
  ambos. Se coteja el índice con Python y se comprueba el CRC de las entradas
  procesadas. No se verifica la firma ni el CRC de recursos omitidos.
- Se procesan base y splits internos, o se hace un inventario parcial si
  solo hay DEX o bibliotecas nativas. Se agregan las declaraciones sin
  deduplicarlas. Un APK interno dañado invalida el conjunto. Los límites
  son 8 GiB de entrada y 8 GiB de datos procesados, 200.000 entradas por
  índice, 512 APK internos, 4.096 ficheros procesados y 8 MiB por manifiesto.
  Usa `TMPDIR` en almacenamiento local con espacio suficiente.
- Para XML binario se usa [AAPT2](https://developer.android.com/tools/aapt2)
  de [Google Maven](https://dl.google.com/dl/android/maven2/com/android/tools/build/aapt2/maven-metadata.xml),
  versión estable `9.5.3-16666295`. Si está en el PATH,
  [JADX CLI](https://github.com/skylot/jadx/releases/tag/v1.5.7) permite
  contrastar los recuentos sin duplicarlos y sirve de respaldo si falla AAPT2.
  Si difieren se conserva el recuento de AAPT2 y se advierte en `apk_diag.txt`.
  Solo reciben un APK temporal con el manifiesto. Si no se consigue
  decodificar, se declara la limitación. El JAR headless MCP no es la CLI.
  No se ejecuta el APK.

## Salidas en reports/

| Ficheros | Contenido |
|---|---|
| `apk_report.md`, `apk_diag.txt` | SHA-256 en el resumen, modo, cobertura y estado del manifiesto |
| `components.txt`, `manifest_decoded.txt`, `exported.txt` | Recuentos del XML legible, incluidos atributos explícitos |
| `so.txt`, `native_strings.txt`, `il2cpp_strings.txt` | ABI, tamaño, recuentos de cadenas ASCII y UTF-16LE e indicadores permitidos, incluidos libil2cpp.so y global-metadata.dat |
| `urls.txt`, `keys.txt`, `protections.txt` | Recuentos por esquema, etiquetas sensibles y referencias TLS |
| `endpoints_jadx.txt`, `secrets_jadx.txt`, `protections_jadx.txt` | Recuentos sobre atributos del manifiesto decodificado por JADX o indicación de que no se evaluaron |
| `final.md`, `agent_run.log` | Informe final y estado del generador |

Se reservan estos nombres y `.analyze_state` para el laboratorio. Al iniciar un
análisis se invalidan la marca anterior, el informe final y su log. La marca se
publica al terminar los 14 ficheros e incluye el SHA-256 de cada uno.
Usa `nexus-report --check` para verificarlos sin llamar a Ollama ni escribir
un informe. Si falta un fichero, ha cambiado o procede de una versión
anterior, ejecuta `nexus-analyze` antes de volver a generar el informe.
La comprobación detecta cambios accidentales y mezclas de ejecuciones,
pero no autentica el origen del inventario. Si falla, corrige el problema y repite el
análisis. No utilices ficheros residuales de una ejecución fallida.

Los informes omiten identificadores reales, destinos, valores sensibles y
volcados de cadenas. Las entradas se procesan en temporales privados. No se
generan ni reutilizan `ext/` o `jadx_out/` de versiones anteriores.
Una referencia textual por sí sola no demuestra comportamiento.

## Generación local

`generate-report.py` lee solo la lista fija de informes actuales y llama a
`/api/generate` por HTTP local, con `stream=false`, temperatura y semilla cero,
sin herramientas. Nunca ejecuta OpenCode, Skills, acciones de compilación ni
archivos de instrucciones. Elimina etiquetas de herramientas y controles ANSI.
Si Ollama falla o responde con texto vacío o sospechoso, el respaldo usa
`apk_report.md` y se identifica como tal. Revisa las afirmaciones del modelo
contra los recuentos. La generación de lenguaje y el filtro de privacidad
son heurísticos.

Puedes definir `OLLAMA_MODEL`, `OLLAMA_URL` (solo bucle local y ruta indicada),
`OLLAMA_TIMEOUT` y `JADX_TIMEOUT` en segundos para los tiempos de espera.
La configuración de OpenCode y sus proveedores es independiente de estos comandos.

## Pruebas sin GPU ni proveedores externos

Desde la raíz del repositorio en Linux, ejecuta

```bash
for f in deploy/*.sh; do bash -n "$f" || exit 1; done
python3 -m py_compile deploy/*.py
python3 -m unittest discover -s deploy/tests -v
```

Se usan paquetes sintéticos, directorios temporales, dobles de las herramientas
opcionales y un servidor HTTP en bucle local. Si defines `TEST_AAPT2` y `TEST_ANDROID_JAR`
con las rutas absolutas al ejecutable y al `android.jar` de una plataforma
Android, también se compila un APK de prueba y se comprueban el permiso,
los componentes y el atributo de exportación tanto en el APK como en APKS.
El diagnóstico del pod real se ejecuta por separado.
