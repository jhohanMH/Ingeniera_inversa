#!/usr/bin/env python3
# =============================================================================
#  generate-report.py — Genera /workspace/lab/reports/final.md llamando a Ollama
#  DIRECTAMENTE (sin el tool-calling de OpenCode).
#
#  Por qué: en modo no interactivo, el modelo local a veces "filtra" las
#  llamadas a herramientas como texto (<function=read>...</tool_call>) en vez de
#  ejecutarlas, con lo que no lee nada y final.md queda lleno de XML basura.
#  Aquí leemos nosotros los reportes deterministas de nexus-analyze, los
#  inyectamos como CONTEXTO y pedimos a Ollama (stream=False, sin tools) que
#  redacte el informe. Escribimos solo el texto limpio.
#
#  Config por entorno:
#    REA_LAB (def /workspace/lab), OLLAMA_URL (def http://localhost:11434/api/generate),
#    OLLAMA_MODEL / MODEL (def brianmatzelle/qwen3-coder-heretic:30b),
#    OLLAMA_NUM_CTX (def 65536), MAX_CONTEXT_TOKENS (def 50000), OLLAMA_TIMEOUT (def 1800)
#
#  Uso:  python3 generate-report.py
#  Solo stdlib. Sale 0 si escribe final.md no vacío; !=0 si falla (para fallback).
# =============================================================================
import os, sys, re, json, glob, urllib.request, urllib.error

LAB = os.environ.get("REA_LAB", "/workspace/lab")
if not os.path.isdir(LAB):
    LAB = os.getcwd()
REPORTS = os.path.join(LAB, "reports")
JADX = os.path.join(LAB, "jadx_out")
FINAL = os.path.join(REPORTS, "final.md")

OLLAMA_URL   = os.environ.get("OLLAMA_URL", "http://localhost:11434/api/generate")
MODEL        = os.environ.get("OLLAMA_MODEL") or os.environ.get("MODEL") or "brianmatzelle/qwen3-coder-heretic:30b"
NUM_CTX      = int(os.environ.get("OLLAMA_NUM_CTX", "65536"))
MAX_TOKENS   = int(os.environ.get("MAX_CONTEXT_TOKENS", "50000"))
MAX_CHARS    = MAX_TOKENS * 4            # aproximación ~4 chars/token
TIMEOUT      = int(os.environ.get("OLLAMA_TIMEOUT", "1800"))

# ficheros excluidos del contexto
EXCLUDE = {"final.md", "agent_run.log"}

def log(msg):
    sys.stderr.write(msg + "\n"); sys.stderr.flush()

def read_text(path, cap=200000):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            data = f.read(cap + 1)
        if len(data) > cap:
            data = data[:cap] + "\n...[truncado por tamaño]...\n"
        return data
    except Exception as e:
        return f"(no se pudo leer {os.path.basename(path)}: {e})"

def collect_context():
    parts, total = [], 0
    truncated = False
    order = ["apk_report.md", "components.txt", "urls.txt", "keys.txt",
             "protections.txt", "so.txt", "native_strings.txt",
             "il2cpp_strings.txt", "apk_diag.txt"]
    seen = set()
    files = []
    for name in order:
        p = os.path.join(REPORTS, name)
        if os.path.isfile(p):
            files.append(p); seen.add(os.path.basename(p))
    # cualquier otro .txt de reports (p.ej. endpoints_jadx.txt, exported.txt)
    for p in sorted(glob.glob(os.path.join(REPORTS, "*.txt"))):
        b = os.path.basename(p)
        if b in seen or b in EXCLUDE or b.endswith((".tmp", ".part")) or b.startswith("."):
            continue
        files.append(p); seen.add(b)

    if not files:
        return None, False

    for p in files:
        block = f"\n===== EVIDENCIA: reports/{os.path.basename(p)} =====\n" + read_text(p)
        if total + len(block) > MAX_CHARS:
            remaining = MAX_CHARS - total
            if remaining > 500:
                parts.append(block[:remaining] + "\n...[contexto truncado: excede ~%d tokens]...\n" % MAX_TOKENS)
            truncated = True
            break
        parts.append(block); total += len(block)

    # nota si existe jadx_out
    if os.path.isdir(os.path.join(JADX, "sources")):
        parts.append("\n(Existe jadx_out/sources: código descompilado disponible en el Pod.)\n")
    return "".join(parts), truncated

INSTRUCTIONS = """Eres un analista de seguridad móvil. A partir ÚNICAMENTE de la EVIDENCIA que
viene más abajo (reportes deterministas ya extraídos del APK propio/autorizado en un
laboratorio aislado), redacta un informe de seguridad en Markdown.

Reglas:
- NO inventes clases, métodos, endpoints, permisos ni claves. Si algo no está en la
  evidencia, escribe "no encontrado / limitación".
- NO emitas sintaxis de llamada a herramientas ni etiquetas como <function=...>,
  </tool_call>, <tool_call>: produce SOLO texto Markdown del informe.
- No hagas preguntas ni ofrezcas continuar. Entrega el informe y termina.
- Distingue endpoints propios del backend frente a endpoints de SDKs de terceros.
- Trátalo como laboratorio: las PoC son teóricas (Frida/ADB/repackaging) y NO se ejecutan.

Estructura (usa estos encabezados):
# Informe de seguridad del APK
## Resumen ejecutivo
## Paquete, permisos y componentes
## URLs / Endpoints (propios vs SDKs)
## Secretos y patrones sensibles
## Protecciones (pinning / root / integridad / anti-hook)
## Librerías nativas e IL2CPP
## Plantillas PoC de laboratorio (teóricas)
## Limitaciones y evidencia citada

Cita la evidencia por el nombre del fichero (p. ej. "según components.txt").
"""

def clean(text):
    if not text:
        return ""
    # quita secuencias ANSI
    text = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", text)
    text = text.replace("\r", "")
    # elimina bloques de tool-call filtrados como texto
    text = re.sub(r"<function=.*?</function>", "", text, flags=re.DOTALL)
    text = re.sub(r"<tool_call>.*?</tool_call>", "", text, flags=re.DOTALL)
    text = re.sub(r"<function=[^>]*>", "", text)
    text = re.sub(r"</?tool_call>", "", text)
    text = re.sub(r"</?function[^>]*>", "", text)
    text = re.sub(r"<\|[^>]*\|>", "", text)          # tokens especiales tipo <|...|>
    # colapsa líneas en blanco de más
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()

def call_ollama(prompt):
    payload = {
        "model": MODEL,
        "prompt": prompt,
        "stream": False,
        "options": {"num_ctx": NUM_CTX, "temperature": 0.2},
    }
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(OLLAMA_URL, data=data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        body = resp.read().decode("utf-8", errors="replace")
    obj = json.loads(body)
    return obj.get("response", "")

def main():
    os.makedirs(REPORTS, exist_ok=True)
    ctx, truncated = collect_context()
    if not ctx:
        log("[generate-report] No hay reportes en %s. Ejecuta antes: nexus-analyze" % REPORTS)
        return 3

    prompt = INSTRUCTIONS + "\n\n===== INICIO DE LA EVIDENCIA =====\n" + ctx + \
             "\n===== FIN DE LA EVIDENCIA =====\n\nEscribe ahora el informe Markdown:"

    log("[generate-report] Modelo=%s  num_ctx=%d  contexto=%d chars%s" %
        (MODEL, NUM_CTX, len(ctx), " (truncado)" if truncated else ""))
    log("[generate-report] Llamando a Ollama en %s (puede tardar varios minutos)..." % OLLAMA_URL)
    try:
        resp = call_ollama(prompt)
    except urllib.error.URLError as e:
        log("[generate-report] No pude conectar con Ollama: %s" % e)
        return 4
    except Exception as e:
        log("[generate-report] Error llamando a Ollama: %s" % e)
        return 5

    out = clean(resp)
    if not out.strip():
        log("[generate-report] Respuesta vacía tras limpiar; no escribo final.md.")
        return 6

    header = ""
    if truncated:
        header = "> Nota: la evidencia superaba el contexto y se truncó.\n\n"
    with open(FINAL, "w", encoding="utf-8") as f:
        f.write(header + out + "\n")
    log("[generate-report] OK -> %s (%d chars)" % (FINAL, len(out)))
    return 0

if __name__ == "__main__":
    sys.exit(main())
