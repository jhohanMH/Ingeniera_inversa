# Laboratorio REA autohospedado — despliegue en 1 comando

Deja funcionando, en un servidor GPU, el *stack* completo de ingeniería inversa
que planeaste, accesible desde el navegador de tu tablet:

```
 TABLET ─(navegador)─▶  ttyd (terminal web)
                          └▶ OpenCode (agente)
                               ├▶ Ollama ─▶ modelo de código (local)
                               └▶ REA MCP ─▶ Ghidra 12.2 + JDK 25
                                              └▶ /root/lab  (binarios a analizar)
```

Todo vive en la misma máquina. Nada se envía a una API externa.

---

## Por qué así (y por qué no se repetirá lo de Oracle)

Lo que te hacía perder tiempo no era el modelo: era el **entorno** (drivers/CUDA,
cuotas, estado a medias tras cada reintento). Este kit lo ataca de raíz:

1. **RunPod en vez de Oracle.** El pod ya trae GPU + CUDA + drivers listos. No
   peleas con la infraestructura; empiezas en el paso del software.
2. **Un único script idempotente.** `rea-lab.sh` comprueba cada pieza antes de
   instalarla. Si algo falla a mitad, **lo vuelves a ejecutar** y retoma donde
   estaba, sin dejar basura. Se acabaron los "reintentos que no llegan a nada".
3. **Versiones fijadas y verificadas contra el repo oficial de REA:** Ghidra
   **≥ 12.2** (REA rechaza la 12.1) y **JDK 25**. Este es el error nº1 al montar
   REA a mano: REA *no* instala Ghidra ni Java, y con versiones viejas "doctor"
   falla sin decir por qué. El script los instala y los enlaza por ti.

---

## Despliegue (10–20 min, casi todo es la descarga del modelo)

### 1. Crear el pod
- [RunPod Console](https://console.runpod.io) → **Pods** → **Deploy**.
- GPU: **RTX A6000 48 GB** (holgura para Q8 + contexto) o **RTX 4090 24 GB**
  (más barata, modelo en Q4). 
- Plantilla: cualquiera **PyTorch / CUDA** oficial.
- **Expón un puerto HTTP: `7681`** (es la terminal web de la tablet).
- Lanza el pod y abre su **Web Terminal** (o conéctate por SSH).

### 2. Un solo comando
Pega esto en la terminal del pod:

```bash
curl -fsSL https://raw.githubusercontent.com/jhohanMH/Ingeniera_inversa/<RAMA>/deploy/rea-lab.sh -o rea-lab.sh
bash rea-lab.sh
```
*(o simplemente copia `deploy/rea-lab.sh` al pod y ejecútalo).*

Al terminar imprime la **URL, el usuario y la contraseña** de tu terminal web.

### 3. Desde la tablet
1. Abre `https://<ID-del-pod>-7681.proxy.runpod.net`
2. Entra con el usuario/contraseña que mostró el script.
3. Escribe `opencode`, elige el proveedor **Ollama (local)** y el modelo.
4. Deja los binarios a analizar en `/root/lab` y pídele al agente que los
   investigue con REA. Ejemplo de primer prompt:
   > «Analiza `/root/lab/ejemplo.bin` con REA: identifica el formato, el *entry
   > point* y explícame qué hace la función principal, con la evidencia.»

### 4. Comprobar estado cuando quieras
```bash
bash rea-lab.sh --check     # diagnostica Ollama, modelo, Node, Ghidra, JDK, ttyd y 'rea doctor'
```

---

## Analizar un APK (**sin Skills de OpenCode**)

No se usan Skills de OpenCode, ni `prompt.txt`, ni `rea_start_build_computer`.
Dos comandos cortos (pensados para la terminal web del móvil, sin pegar bloques largos):

### Flujo en 4 comandos
```bash
# 1) Actualiza los scripts desde GitHub (raw) a /workspace:
RAW=https://raw.githubusercontent.com/jhohanMH/Ingeniera_inversa/ccr-bf5a836c-mrop3o/deploy
for f in analyze-apk.sh run-agent-report.sh start.sh AGENTS.md; do curl -fsSL "$RAW/$f" -o "/workspace/$f"; done

# 2) Carga el laboratorio (crea los comandos nexus-analyze / nexus-report):
source /workspace/start.sh

# 3) Con el APK ya en /workspace/lab, análisis bash determinista:
nexus-analyze

# 4) Informe final con el agente (sin Skills) y lectura:
nexus-report
cat /workspace/lab/reports/final.md
```
Acepta **APK** y contenedores **XAPK/APKS** (base + splits); si no hay manifiesto
pero sí código, hace análisis **parcial** en vez de abortar. Autodetecta el primer
`*.apk/*.xapk/*.apks` válido (o usa `APK_PATH=/workspace/lab/app.apk`).

### `nexus-analyze` — bash determinista (sin IA)
`bash + unzip + strings` (+ `jadx` si está como CLI). Genera en `/workspace/lab/reports/`:

| Fichero | Contenido |
|---|---|
| `apk_report.md` | Informe legible: paquete, permisos, componentes, URLs, claves/SDKs, protecciones, `.so`, IL2CPP/jadx |
| `urls.txt` | URLs/endpoints `http/https/ws/wss` y hosts únicos |
| `keys.txt` | Posibles secretos (patrones) y SDKs referenciados |
| `protections.txt` | Pinning, root/SafetyNet/Play Integrity, anti-Frida/Xposed/debug (por cadenas) |
| `so.txt` | Librerías nativas `.so` y tamaños |
| `components.txt` | Package, permisos y componentes (heurística del manifiesto) |
| `native_strings.txt` | `strings -n 6` de librerías nativas relevantes (Agora/Firebase/…) |
| `il2cpp_strings.txt` | Unity IL2CPP: strings de `libil2cpp.so` + `global-metadata.dat` |
| `apk_diag.txt` | Diagnóstico: modo, integridad `unzip -t`, APKs internos, estado de jadx |
| *(si hay jadx CLI)* | `endpoints_jadx.txt`, `secrets_jadx.txt`, `protections_jadx.txt`, `manifest_decoded.txt`, `exported.txt` |

Evidencia cruda en `/workspace/lab/ext/` (manifiesto, `classes*.dex`, `lib/*/*.so`, `il2cpp/`).

> Validación robusta: lista el índice con `unzip -Z1 > /tmp/apk_entries.txt` y comprueba
> con `grep -Fxq` — **no** usa `unzip -l | grep -q` (eso, bajo `pipefail`, da SIGPIPE y un
> falso "no es un APK"). El manifiesto binario (AXML) se lee por heurística de `strings`;
> para `package`/`exported` exactos instala `jadx` CLI o `aapt` (el script los usa solo).
> En el Pod, JADX está como **MCP headless** (no CLI): la descompilación completa la hace
> el agente de REA/JADX vía `nexus-report`.

### `nexus-report` — informe final (Ollama directo, **sin tool-calling**)
Redacta **`/workspace/lab/reports/final.md`**. Método principal: `generate-report.py`
**lee él mismo** los reportes de `reports/`, los inyecta como contexto y llama a **Ollama**
(`/api/generate`, `stream=false`, **sin herramientas**). Así se evita el bug del modelo
local, que en OpenCode no interactivo "filtra" las llamadas a herramientas como texto
(`<function=read>…</tool_call>`) y dejaba `final.md` lleno de XML.

- La salida se limpia (ANSI, spinners y cualquier `<function=…>`/`<tool_call>`).
- **Respaldo**: si falla, intenta OpenCode con el prompt de `agent_prompt.txt`; si eso
  tampoco deja `final.md`, lo recupera del log descartando los bloques de tool-call.
- Es un informe de **laboratorio** (PoC Frida/ADB/repackaging teóricas, sin ataques externos).
- Modelo configurable: `OLLAMA_MODEL=ollama/<tag> nexus-report` (por defecto, el local).

Al terminar, **apaga el Pod** (RunPod → **Stop**) para dejar de pagar GPU; `/workspace`
persiste (scripts, modelo y `lab/`).

> **Seguridad / claves.** Se eliminó del repo un fichero de prompt que pudo contener
> claves API. Borrarlo del árbol **no** las quita del historial de git: si esas claves
> eran reales, **rótalas/revócalas** en su proveedor. No guardes credenciales en archivos
> versionados; pásalas por variables de entorno o ficheros fuera del repo.

---

## El modelo: recomendación honesta

Tu análisis apuntaba a una variante *abliterated* para evitar negativas. Para
ingeniería inversa de **código** esto casi nunca es el cuello de botella, y la
*abliteration* **cambia fiabilidad por menos rechazos**: en RE, una respuesta
sutilmente incorrecta sobre un desensamblado es peor que una negativa.

Por eso el script arranca con el modelo **oficial**, que despliega hoy y es
predecible. Cambiar de modelo es **una variable**:

```bash
# Por defecto (rápido, cabe en 24GB+, MoE 3B activos):
MODEL=qwen3-coder:30b bash rea-lab.sh

# Mayor fidelidad en 48GB (Q8, ~32GB):
MODEL=qwen3-coder:30b-a3b-q8_0 bash rea-lab.sh

# Variante abliterated (solo si de verdad chocas con rechazos; verifica calidad):
MODEL=huihui_ai/qwen3-coder-abliterated:30b bash rea-lab.sh
```

**Prioriza la cuantización sobre el "sin censura":** Q6_K / Q8_0 conservan mucho
mejor el razonamiento sobre ASM y memoria que un IQ2 de un modelo mayor. Tu
propia conclusión (Q8 preferente) es la correcta; empieza por el modelo fiable y
cambia solo si una prueba controlada lo justifica.

---

## Uso responsable

REA y este laboratorio son herramientas de análisis de doble uso. Analiza solo
objetivos para los que tengas **autorización explícita**. Cualquier prueba de
seguridad (incluida una plataforma propia) debe hacerse sobre una **copia
aislada**, con cuentas y datos de prueba, nunca contra un sistema en producción
ni contra usuarios reales. Ver `DISCLAIMER` del proyecto REA original.

---

## Problemas frecuentes

| Síntoma | Causa / solución |
|---|---|
| `rea doctor` dice que no hay proveedor nativo | Falta Ghidra o el JDK. Re-ejecuta el script; revisa `/opt/rea-lab/rea-doctor.log`. |
| El modelo va lentísimo | Está en CPU. En RunPod comprueba `nvidia-smi`; elige plantilla CUDA. |
| `No space left on device` al bajar el modelo | Aumenta el *Container/Volume Disk* del pod (≥ 60 GB para 30B). |
| La URL del puerto 7681 no abre | No expusiste el puerto HTTP 7681 al crear el pod (Edit Pod → HTTP Ports). |
| OpenCode no ve el modelo | `ollama list` debe mostrarlo; si no, `ollama pull <MODEL>`. |
| El agente no usa las herramientas de REA | Confirma que el modelo soporta *tool calling* (Qwen3-Coder sí) y que `mcp.rea` está `enabled` en `~/.config/opencode/opencode.json`. |

---

## Operación diaria (ya desplegado)

**Cada vez que entras (pod encendido):**
```bash
source /etc/profile.d/rea-lab.sh      # carga Ghidra/JDK/PATH/modelo
cp /ruta/a/tu_binario "$REA_LAB"/     # deja el objetivo en /workspace/lab
cd "$REA_LAB"
opencode run "Analiza 'tu_binario' con REA: formato, entry point, funciones clave y qué hace, con evidencia."
```
En tablet, `opencode run "..."` (headless) es más cómodo que la TUI: imprime el análisis y te devuelve el prompt. Para sesión interactiva: `opencode`.

**Para no gastar (apagar):** pulsa **Stop** en el pod. Se detiene el cobro de GPU
($0.69/h). Tu **Global volume `/workspace` persiste** (script + modelo de 32 GB +
binarios).

**Al re-encender** (el disco del contenedor se borra al parar, el volumen no):
```bash
bash /workspace/rea-lab.sh
```
Reinstala Node/JDK/Ghidra (~2-3 min) y **reutiliza el modelo desde
`/workspace/rea-lab/models`** (copia local, **sin volver a descargar los 32 GB**).
En ~5 min estás listo otra vez.

**Pulir REA (opcional, quita los 2 avisos del doctor):**
```bash
npx -y rea-agents@7.0.0 setup     # elige OpenCode -> aprueba. Di NO a instalar Hopper (ya usas Ghidra).
```
*(Esto configura REA en OpenCode; no tiene relación con las Skills de OpenCode, que
este laboratorio no usa para el análisis de APK.)*

**Cambiar de modelo:** `MODEL=<tag> bash /workspace/rea-lab.sh` (p. ej.
`qwen3-coder:30b` para Q4 más ligero), o `ollama pull <tag>`.

**Diagnóstico:** `bash /workspace/rea-lab.sh --check`
