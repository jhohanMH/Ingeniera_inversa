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

## Analizar un APK (determinista, **sin Skills de OpenCode**)

El análisis de APK **no usa Skills de OpenCode, ni `prompt.txt`, ni
`rea_start_build_computer`**. Hay dos caminos, y puedes combinarlos:

### A) Modo bash (recomendado para empezar) — `nexus-analyze`
Todo es `bash + unzip + strings` (+ `jadx` si lo instalas como CLI). Es
determinista: mismas entradas → mismo informe. Acepta **APK** y contenedores
**XAPK/APKS** (base + splits); si no hay manifiesto pero sí código, hace un
análisis **parcial** en vez de abortar.

```bash
# 1) Deja el archivo en la carpeta de trabajo (persiste aunque pares el pod):
#    /workspace/lab/app.apk   (o .xapk / .apks)
# 2) Ejecuta:
nexus-analyze                     # autodetecta el 1er contenedor válido en /workspace/lab
#    (equivale a:  bash /workspace/analyze-apk.sh)
#    o apunta a uno concreto:
APK_PATH=/workspace/lab/app.apk bash /workspace/analyze-apk.sh
```

Genera en `/workspace/lab/reports/`:
- `apk_report.md` — informe completo con: **(a)** paquete, permisos y componentes;
  **(b)** URLs/endpoints (http/https/ws/wss); **(c)** claves/tokens y SDKs
  (Firebase, Agora…); **(d)** protecciones (CertificatePinner, TrustManager,
  SSLContext, SafetyNet, Play Integrity, RootBeer, isRooted, Frida, Xposed);
  **(e)** librerías nativas `.so`; **(f)** si existe `jadx` CLI, DEX descompilado
  en `/workspace/lab/jadx_out` + búsqueda en el código.
- Ficheros sueltos: `urls.txt`, `keys.txt`, `protections.txt`, `so.txt`,
  `components.txt` y `apk_diag.txt` (diagnóstico: modo, integridad `unzip -t`,
  APKs internos del contenedor).
- `/workspace/lab/ext/` con el manifiesto, los `classes*.dex` y las `lib/*/*.so`.

> La validación lista el índice del ZIP a un fichero (`unzip -Z1`) y comprueba con
> `grep -Fxq` — **no** usa `unzip -l | grep -q` (eso, bajo `pipefail`, da SIGPIPE y
> un falso "no es un APK").
>
> El manifiesto binario (AXML) se lee por heurística de `strings`. Para un paquete,
> permisos y `exported` exactos, instala `jadx` CLI (`apt-get install -y jadx`) o
> `aapt`; el script los usará automáticamente si están presentes.

### A-bis) Análisis profundo — `nexus-deep`
Amplía el modo bash con descompilación y extracción avanzada (más lento; úsalo
cuando `nexus-analyze` ya te dio el mapa):

```bash
nexus-deep                        # usa el APK ya resuelto por nexus-analyze
#    (equivale a:  bash /workspace/deep-apk.sh)
```
- **Instala/verifica `jadx` CLI** (apt o release oficial de GitHub). Si no hay red
  o Java, continúa solo con `strings`. Desactívalo con `JADX_INSTALL=0`.
- Con jadx: descompila el APK base (`--no-res`) a `/workspace/lab/jadx_out` y genera
  `manifest_decoded.txt`, `exported.txt` (componentes `exported="true"`),
  `endpoints_jadx.txt`, `secrets_jadx.txt`, `protections_jadx.txt`.
- **Unity IL2CPP**: si detecta `libil2cpp.so` / `global-metadata.dat`, los copia a
  `/workspace/lab/ext/il2cpp/`; ejecuta **Il2CppDumper** si está disponible
  (`il2cpp_dump.cs`), y siempre vuelca `il2cpp_strings.txt`.
- `native_strings.txt`: `strings -n 6` de las librerías nativas relevantes
  (Agora, Firebase, Flutter, OpenSSL…).

### B) Modo agente (OpenCode + REA/JADX por MCP)
El agente **debe** regirse por `deploy/AGENTS.md` (prohíbe Skills,
`rea_start_build_computer` e inventar datos; obliga a citar evidencia de
`/workspace/lab/reports/`). `start.sh` copia ese archivo a `/workspace/lab/AGENTS.md`
para que OpenCode lo lea. Lanza el agente partiendo del informe bash:

```bash
opencode run "Lee reports/apk_report.md y profundiza con las herramientas de REA/JADX (inspect_android_package, inspect_android_class, inspect_android_method). NO uses Skills ni rea_start_build_computer. Cita evidencia."
```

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
