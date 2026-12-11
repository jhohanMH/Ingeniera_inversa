# Manual de uso — Laboratorio REA (desde tablet)

Guía sencilla para usar tu laboratorio día a día. Pensada para tablet/móvil.

---

## 1. Idea clave: 3 cosas distintas

| Cosa | Qué es | ¿Cobra? |
|---|---|---|
| **El Pod (la máquina)** | El servidor con GPU en RunPod donde vive TODO (modelo, Ghidra, OpenCode). | Solo cuando está **Encendido** (Running): **$0.69/hora**. |
| **La pestaña del navegador** | Solo tu "ventana" para ver la terminal del Pod. | **No cobra nada.** |
| **Tus datos en `/workspace`** | El volumen que guarda el script, el modelo y tus binarios. | Casi $0 (gratis bajo 100 GB). |

### ⚠️ LO MÁS IMPORTANTE (dinero)
**Cerrar la pestaña del navegador NO apaga el Pod.** El Pod sigue encendido y
**sigue cobrando** $0.69/hora aunque cierres todo.
👉 Para dejar de pagar tienes que pulsar **Stop** en RunPod. Siempre.

---

## 2. Los 2 estados del Pod

- **Encendido (Running):** cobra GPU. Puedes trabajar.
- **Detenido (Stopped):** NO cobra GPU. No puedes trabajar hasta encenderlo.
  Al detenerlo se **borra el disco del contenedor** (modelo y herramientas),
  pero **`/workspace` se conserva** (script + modelo + tus binarios + resultados).

Por eso, cada vez que **enciendes** un Pod que estaba detenido, hay que volver a
"armar" las herramientas con un comando (tarda ~5 min y **no re-descarga** el
modelo porque lo reutiliza de `/workspace`).

**¿Puede funcionar sin encender la máquina?** No. El Pod es el motor: para
analizar, tiene que estar encendido. Pero tus datos no se pierden mientras está
detenido; solo tienes que encenderlo cuando quieras trabajar.

---

## 3. CÓMO ENTRAR (empezar a trabajar)

1. Abre **console.runpod.io** → **Pods** → tu pod.
2. Si está **detenido**, pulsa **Start** y espera al punto **verde**.
3. Pestaña **Connect** → **Enable web terminal** → abre la terminal.
4. **Si el Pod se había detenido antes**, re-arma las herramientas:
   ```bash
   bash /workspace/rea-lab.sh
   ```
   Espera a que termine (~5 min; reutiliza el modelo, no lo baja otra vez).
   *(Si solo lo habías dejado encendido sin detener, sáltate este paso.)*
5. Carga el entorno (siempre, en cada terminal nueva):
   ```bash
   source /etc/profile.d/rea-lab.sh
   ```

Ya estás listo.

---

## 4. CÓMO ANALIZAR UN OBJETIVO

### a) Mete el archivo en el laboratorio
Tienes 3 formas según de dónde venga el objetivo:

- **Si es un enlace (URL):** descárgalo directo en el Pod:
  ```bash
  cd "$REA_LAB"
  curl -fsSL "https://ejemplo.com/app.apk" -o app.apk
  ```
- **Si está en tu tablet:** usa **Jupyter Lab** (pestaña Connect → Jupyter Lab)
  → navega a la carpeta `/workspace/lab` → botón **Upload** → elige el archivo.
- **Si es código de un repo:**
  ```bash
  cd "$REA_LAB" && git clone https://github.com/usuario/proyecto
  ```

### b) Lánzale la pregunta a REA (modo cómodo para tablet)
```bash
cd "$REA_LAB"
opencode run "Analiza 'app.apk' con REA. Explica cómo funciona <la característica que te interesa> y muéstrame la evidencia (código, direcciones, funciones)."
```
- La primera llamada tras encender tarda ~1 min (arranca el motor de REA).
- Verás al agente usar herramientas (`rea_...`) y al final te da la conclusión
  con evidencia. **Te devuelve el prompt solo** (no se queda pegado).

### Buenos prompts (ejemplos)
- `opencode run "¿Qué formato y arquitectura tiene 'archivo'? Dame su entry point."`
- `opencode run "Encuentra en 'app' la función que valida la licencia y explica su lógica, con el pseudocódigo de Ghidra."`
- `opencode run "Traza cómo 'app' genera el código de 6 dígitos y reconstruye el cálculo en Python."`

### Guardar un análisis para leerlo luego
```bash
opencode run "..." | tee "$REA_LAB"/analisis_app.txt
```
(Queda en `/workspace/lab`, que persiste aunque detengas el Pod.)

---

## 5. CÓMO SALIR (y dejar de pagar)

1. Cuando termines, vuelve a **console.runpod.io** → tu pod.
2. Pulsa **Stop**.  ← Esto **detiene el cobro de GPU**.
3. Ya puedes cerrar el navegador tranquilo.

**Recuerda:** cerrar el navegador sin pulsar Stop = sigues pagando.

Para borrar el Pod del todo (si ya no lo quieres): **Terminate/Delete**. Eso sí
borra también `/workspace` si está adjunto — solo hazlo si quieres eliminar todo.

---

## 6. ¿Qué pasa si...? (comportamiento en tablet)

| Situación | Qué pasa | Qué hacer |
|---|---|---|
| **Cambio de pestaña / bloqueo la tablet** | La "ventana" (terminal) puede desconectarse, pero **el Pod sigue trabajando**. Un comando en primer plano (como `opencode run`) **puede cortarse** si la pestaña se cierra. | Para tareas largas, úsalas con `nohup`+log (ver abajo), o mantén la pestaña abierta y activa mientras corre. |
| **Se corta el internet** | Igual: el Pod sigue; solo pierdes la vista. | Reconecta: reabre la Web Terminal (te da una terminal nueva). |
| **Reabro la terminal** | Es una terminal **nueva**; lo que corría en primer plano ya no está, pero lo lanzado con `nohup` sigue. | Vuelve a `source /etc/profile.d/rea-lab.sh`. |
| **El comando no me devuelve el prompt** | Probablemente usaste algo que "sigue" (como `tail -f`). | No uses `tail -f`; usa `tail -n 40 archivo.log`. Terminal nueva si hace falta. |

### Tareas largas sin miedo a desconexión
```bash
nohup bash -c 'source /etc/profile.d/rea-lab.sh; cd "$REA_LAB"; opencode run "tu análisis largo"' > "$REA_LAB"/salida.log 2>&1 &
```
Y para mirar el avance (te devuelve el prompt):
```bash
tail -n 40 /workspace/lab/salida.log
```

---

## 7. Chuleta de comandos

```bash
# Entrar (tras encender el Pod)
bash /workspace/rea-lab.sh              # solo si el Pod estuvo DETENIDO (~5 min)
source /etc/profile.d/rea-lab.sh        # siempre, en cada terminal nueva

# Comprobar que todo está bien
bash /workspace/rea-lab.sh --check

# Analizar
cd "$REA_LAB"
cp /ruta/al/objetivo "$REA_LAB"/        # o curl / jupyter upload / git clone
opencode run "Analiza 'objetivo' con REA: ... y muéstrame la evidencia."

# Ver el modelo cargado en GPU
ollama ps

# Salir sin pagar: RunPod -> Stop
```

---

## 8. Costos (aprox.)
- Encendido: **$0.69/hora**. Ej.: 2 h/día ≈ **$1.4/día**.
- Detenido: **~$0** (solo almacenamiento, gratis bajo 100 GB).
- **Regla de oro:** trabaja → **Stop** → paga casi nada hasta la próxima vez.

---

## 9. Uso responsable
Analiza solo objetivos para los que tengas **autorización**. Las pruebas de
seguridad, sobre **copias aisladas** con datos de prueba, nunca contra sistemas
en producción ni usuarios reales.
