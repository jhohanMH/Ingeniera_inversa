"""Inventario local de APK. Sólo salen contadores y etiquetas de vocabulario fijo."""

import hashlib
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
import zlib
from collections import Counter
from pathlib import Path

# -I omite el directorio del script. Importar solo el módulo de este despliegue.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import lab_reports

MIB = 1024**2
MAX_BYTES = 8192 * MIB  # incluye APK internos y datos procesados
MAX_MANIFEST = 8 * MIB
SUFFIXES = {".apk", ".xapk", ".apks"}
MANIFEST = "AndroidManifest.xml"
ANDROID = "{http://schemas.android.com/apk/res/android}"
COMPONENTS = ("activity", "activity-alias", "service", "receiver", "provider")
RUNTIMES = ("Unity", "IL2CPP", "Mono", "Flutter", "Kotlin", "ReactNative", "WebRTC")
ABIS = ("arm64-v8a", "armeabi-v7a", "armeabi", "x86", "x86_64", "mips", "mips64", "riscv64")
URL = re.compile(rb"\b(https?|wss?)://[^\s<>\x00]+", re.IGNORECASE)
SENSITIVE = re.compile(rb"\b(?:api[_-]?key|secret|token|password|passwd)\b", re.IGNORECASE)
TLS = re.compile(rb"\b(?:TLS|SSLContext|TrustManager|network_security_config)\b", re.IGNORECASE)
RUNTIME = re.compile(b"|".join(x.lower().encode() for x in RUNTIMES))
INVALID_ZIP = (zipfile.BadZipFile, EOFError, NotImplementedError, UnicodeError, zlib.error)


class Invalid(Exception):
    """Mensaje de error fijo, nunca derivado del contenido o nombre del APK."""


def candidate(path):
    return (
        not path.is_symlink()
        and path.is_file()
        and path.resolve() == Path(os.path.abspath(path))
        and path.stat().st_nlink == 1
    )


def index(file, archive):
    """No extraer rutas del ZIP. El índice completo va a disco antes del grep."""
    entries = archive.infolist()
    if not entries or len(entries) > 200_000:
        raise Invalid("Cantidad de entradas no admitida.")
    names = set()
    for info in entries:
        name = info.orig_filename
        if (
            name in names
            or name.startswith("/")
            or "\\" in name
            or ".." in name.split("/")
            or any(ord(c) < 32 for c in name)
            or stat.S_ISLNK(info.external_attr >> 16)
        ):
            raise Invalid("Índice ambiguo o inseguro.")
        names.add(name)
    # Linux/RunPod: el descriptor apunta al mismo ZIP, incluso si su ruta tiene comodines.
    fd = file.fileno()
    with tempfile.TemporaryFile() as listing:
        result = subprocess.run(
            ["unzip", "-Z1", f"/proc/self/fd/{fd}"],
            check=False,
            pass_fds=(fd,),
            stdout=listing,
            stderr=subprocess.DEVNULL,
            timeout=120,
        )
        if result.returncode:
            raise Invalid("No se pudo listar el ZIP.")
        listing.seek(0)
        if sum(1 for _ in listing) != len(entries):
            raise Invalid("Índice ZIP incompleto.")
        listing.seek(0)
        found = subprocess.run(["grep", "-Fxq", MANIFEST], stdin=listing, check=False)
        if found.returncode not in (0, 1) or (found.returncode == 0) != (MANIFEST in names):
            raise Invalid("Índice ZIP incoherente.")
    return found.returncode == 0


def kind(name):
    path = Path(name)
    if name == MANIFEST:
        return "manifest"
    if re.fullmatch(r"classes[0-9]*\.dex", path.name, re.IGNORECASE):
        return "dex"
    if path.suffix.lower() == ".so":
        return "native"
    if path.name.lower() == "global-metadata.dat":
        return "metadata"
    if path.suffix.lower() == ".apk":
        return "apk"
    return None


def base_priority(name):
    stem = Path(name).stem.lower()
    if stem in ("base", "base-master", "base_master", "universal"):
        return 0
    return 2 if stem.startswith(("split", "config.", "base-")) else 1


def observe(data, counts):
    """Nunca persistir cadenas arbitrarias, identificadores, rutas ni URLs."""
    low = data.lower()
    counts["strings"] += 1
    for scheme in URL.findall(low):
        counts[scheme.decode()] += 1
    counts["sensitive"] += bool(SENSITIVE.search(low))
    counts["tls"] += bool(TLS.search(low))
    counts.update(x.decode() for x in set(RUNTIME.findall(low)))


def read_strings(file):
    counts = Counter()
    for encoding in ("s", "l"):
        file.seek(0)
        command = ["strings", "-a", "-e", encoding, "-n", "4"]
        with subprocess.Popen(
            command, stdin=file, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
        ) as process:
            # Acotar memoria también en cadenas sin separadores.
            for line in iter(lambda: process.stdout.readline(65536), b""):
                observe(line, counts)
            if process.wait():
                raise RuntimeError("Falló la lectura de cadenas.")
    return counts


def aapt_tree(package, program):
    """Conservar solo estructura, etiquetas conocidas y el booleano exported."""
    with tempfile.TemporaryFile(dir=package.parent) as output:
        subprocess.run(
            [program, "dump", "xmltree", str(package), "--file", MANIFEST],
            cwd=package.parent,
            stdout=output,
            stderr=subprocess.DEVNULL,
            check=True,
            timeout=60,
        )
        if output.tell() > 4 * MAX_MANIFEST:
            raise ValueError
        output.seek(0)
        stack = []
        root = None
        allowed = {"manifest", "application", "uses-permission", "uses-permission-sdk-23", *COMPONENTS}
        for line in output:
            element = re.fullmatch(rb"( *)E: ([^ ]+) \(line=\d+\)\s*", line)
            if element:
                depth = len(element[1])
                while stack and stack[-1][0] >= depth:
                    stack.pop()
                name = element[2].decode("utf-8")
                node = ET.Element(name if name in allowed else "other")
                if stack:
                    stack[-1][1].append(node)
                elif root is None and node.tag == "manifest":
                    root = node
                else:
                    raise ValueError
                stack.append((depth, node))
            elif (
                stack
                and stack[-1][1].tag in COMPONENTS
                and re.fullmatch(
                    rb" +A: (?:http://schemas\.android\.com/apk/res/android|android):exported"
                    rb"\(0x01010010\)=true\s*",
                    line,
                )
            ):
                stack[-1][1].set(ANDROID + "exported", "true")
        if root is None:
            raise ValueError
        return root


def manifest_counts(root):
    counts = Counter()
    for element in root:
        if element.tag in ("uses-permission", "uses-permission-sdk-23"):
            counts["permissions"] += 1
    for element in root.findall("./application/*"):
        if element.tag in COMPONENTS:
            counts[element.tag] += 1
            if element.get(ANDROID + "exported") in ("true", "1"):
                counts["exported"] += 1
    return counts


def binary_manifest(data, work):
    aapt = os.getenv("REA_AAPT2", shutil.which("aapt2"))
    jadx = shutil.which("jadx")
    if not aapt and not jadx:
        return None, "AAPT2 y JADX CLI ausentes"
    with tempfile.TemporaryDirectory(dir=work) as folder:
        root = Path(folder)
        package = root / "app.apk"
        with zipfile.ZipFile(package, "w") as apk:
            apk.writestr(MANIFEST, data)
        primary = None
        if aapt:
            try:
                primary = aapt_tree(package, aapt)
            except (subprocess.SubprocessError, OSError, ValueError):
                if not jadx:
                    return None, "AAPT2 falló y falta JADX CLI"
        if not jadx:
            return primary, "AAPT2"

        # Si la CLI ya está instalada, conservar sus recuentos auxiliares y
        # contrastar las declaraciones sin sumarlas dos veces.
        secondary, status = jadx_tree(package, jadx)
        if primary is None:
            return secondary, status
        if secondary is None:
            return primary, f"AAPT2 ({status})"
        if manifest_counts(primary) != manifest_counts(secondary):
            return primary, "Discrepancia AAPT2/JADX en los recuentos. Se informa AAPT2"
        return secondary, "JADX CLI y AAPT2 coinciden en los recuentos"


def jadx_tree(package, jadx):
    root = package.parent
    try:
        timeout = int(os.getenv("JADX_TIMEOUT", "2400"))
        if not 0 < timeout <= 86400:
            raise ValueError
        subprocess.run(
            [jadx, "-q", "--no-src", "-d", str(root), str(package)],
            cwd=root,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            check=True,
        )
        output = root / "resources" / MANIFEST
        if output.is_symlink() or output.resolve() != output or not output.is_file():
            return None, "JADX sin manifiesto"
        with output.open("rb") as decoded:
            return parse_xml(decoded.read(MAX_MANIFEST + 1), "JADX CLI")
    except (subprocess.SubprocessError, OSError, ValueError):
        return None, "JADX falló o excedió su tiempo"


def decode_manifest(file, work):
    """Los decodificadores solo reciben el manifiesto en un archivo temporal."""
    file.seek(0)
    data = file.read(MAX_MANIFEST + 1)
    if len(data) > MAX_MANIFEST:
        raise Invalid("Manifiesto demasiado grande.")
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        try:
            data = re.sub(r"^<\?xml[^>]*\?>", "", data.decode("utf-16")).lstrip().encode()
        except UnicodeError:
            return None, "XML ilegible"
    if data.lstrip().startswith((b"<", b"\xef\xbb\xbf<")):
        return parse_xml(data, "XML de texto")
    return binary_manifest(data, work)


def parse_xml(data, status):
    if len(data) > MAX_MANIFEST or b"<!DOCTYPE" in data.upper() or b"\x00" in data:
        return None, "XML no admitido"
    try:
        manifest = ET.fromstring(data)
    except (ET.ParseError, ValueError, LookupError):
        return None, "XML ilegible"
    if manifest.tag != "manifest":
        return None, "XML sin raíz manifest"
    return manifest, status


class Inventory:
    def __init__(self, work):
        self.work = work
        self.remaining = MAX_BYTES
        self.entries_left = 4096
        self.total = Counter()
        self.counts = Counter()
        self.abis = Counter()
        self.native = Counter()
        self.il2cpp = Counter()
        self.manifests = Counter()
        self.jadx = Counter()
        self.status = Counter()
        self.priority = None

    def extract(self, archive, info, output):
        # No usar extractall, ni materializar nombres de entrada en el disco.
        self.entries_left -= 1
        if self.entries_left < 0:
            raise Invalid("Demasiados ficheros para procesar.")
        if info.flag_bits & 1 or info.file_size > self.remaining:
            raise Invalid("Entrada cifrada o límite de tamaño excedido.")
        self.remaining -= info.file_size
        with archive.open(info) as source:
            shutil.copyfileobj(source, output, MIB)
        if output.tell() != info.file_size:
            raise Invalid("Entrada incompleta.")
        output.seek(0)

    def manifest(self, file):
        root, status = decode_manifest(file, self.work)
        self.status[status] += 1
        if root is None:
            return
        self.counts["decoded"] += 1
        self.manifests.update(manifest_counts(root))
        if status.startswith("JADX CLI"):
            for element in root.iter():
                for value in element.attrib.values():
                    observe(value.encode(), self.jadx)
            self.counts["jadx"] += 1

    def inspect(self, archive, has_manifest, priority=0):
        usable = False
        if has_manifest and (self.priority is None or priority < self.priority):
            self.priority = priority
        for info in archive.infolist():
            entry = kind(info.filename)
            if info.is_dir() or entry not in ("manifest", "dex", "native", "metadata"):
                continue
            if entry == "manifest" and info.file_size > MAX_MANIFEST:
                raise Invalid("Manifiesto demasiado grande.")
            if entry != "metadata" or self.mode == "container":
                usable = True
            self.counts[entry] += 1
            with tempfile.TemporaryFile(dir=self.work) as file:
                self.extract(archive, info, file)
                counts = read_strings(file)
                self.total.update(counts)
                if entry == "manifest":
                    self.manifest(file)
                if entry == "native":
                    abi = Path(info.filename).parent.name
                    self.abis[abi if abi in ABIS else "otra"] += 1
                    self.native.update(counts)
                    self.counts["native_bytes"] += info.file_size
                if entry == "metadata" or Path(info.filename).name.lower() == "libil2cpp.so":
                    self.il2cpp.update(counts)
                    self.counts["il2cpp"] += 1
        if not usable:
            raise Invalid("APK sin manifiesto, DEX ni bibliotecas.")
        self.counts["apk"] += 1

    def analyze(self, path):
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as file:
            initial = os.fstat(fd)
            if (
                not stat.S_ISREG(initial.st_mode)
                or initial.st_nlink != 1
                or initial.st_size > MAX_BYTES
            ):
                raise Invalid("Se requiere un archivo regular de hasta 8 GiB.")
            digest = hashlib.sha256()
            for block in iter(lambda: file.read(MIB), b""):
                digest.update(block)
            with zipfile.ZipFile(file) as archive:
                direct = index(file, archive)
                self.counts["entries"] = len(archive.infolist())
                nested = [i for i in archive.infolist() if not i.is_dir() and kind(i.filename) == "apk"]
                if direct or not nested:
                    self.mode = "direct" if direct else "partial"
                    self.inspect(archive, direct)
                else:
                    self.mode = "container"
                    if len(nested) > 512:
                        raise Invalid("Demasiados APK internos.")
                    for info in sorted(nested, key=lambda i: (base_priority(i.filename), i.filename)):
                        with tempfile.TemporaryFile(dir=self.work) as inner:
                            self.extract(archive, info, inner)
                            with zipfile.ZipFile(inner) as split:
                                self.inspect(split, index(inner, split), base_priority(info.filename))
                    if not any(self.counts[key] for key in ("manifest", "dex", "native")):
                        raise Invalid("Contenedor sin manifiesto, DEX ni bibliotecas.")
            final = os.fstat(file.fileno())
            if (
                final.st_size != initial.st_size
                or final.st_ctime_ns != initial.st_ctime_ns
                or final.st_mtime_ns != initial.st_mtime_ns
                or not os.path.samestat(initial, path.lstat())
            ):
                raise Invalid("El archivo cambió durante el análisis.")
            self.digest = digest.hexdigest()

    def reports(self):
        c, m = self.counts, self.manifests
        seen = c["decoded"]
        status = ", ".join(f"{key}: {n}" for key, n in sorted(self.status.items())) or "sin manifiesto"
        base = {
            None: "sin manifiesto",
            0: "nombre de base reconocido",
            1: "candidato por manifiesto",
            2: "solo indicios de splits",
        }[self.priority]
        if self.mode == "direct":
            base = "APK directo"
        if not c["manifest"]:
            base = "sin manifiesto (análisis parcial)"
        diag = (
            f"Modo: {self.mode}\nEntradas del índice: {c['entries']}\nAPK procesados: {c['apk']}\nBase: {base}\n"
            f"Manifiestos: {c['manifest']} (XML legibles: {seen})\n"
            f"Decodificación: {status}\nDEX: {c['dex']}\n"
            f"Bibliotecas .so: {c['native']}\nIL2CPP: {'sí' if c['il2cpp'] else 'no'}\n"
            f"Metadatos IL2CPP: {c['metadata']}\n"
            f"libil2cpp.so: {c['il2cpp'] - c['metadata']}\n"
            "Integridad: índice y CRC de las entradas procesadas. Firma no verificada."
        )
        if seen:
            components = f"Permisos declarados: {m['permissions']}\n" + stats(m, COMPONENTS)
            exported = f'Componentes con exported="true" explícito: {m["exported"]}'
        else:
            components = exported = "No determinable sin XML legible."
        unavailable = "No evaluado por JADX CLI."
        references = "\n".join((schemes(self.total), labels(self.total), tls(self.total)))
        sections = [
            ("Alcance", diag),
            ("XML legibles", components + "\n" + exported),
            ("Referencias textuales", references),
            ("Cadenas nativas", summary(self.native)),
            ("IL2CPP", summary(self.il2cpp)),
        ]
        markdown = [f"# Inventario estático del APK\n\nSHA-256: {self.digest}"]
        for title, body in sections:
            bullets = "\n".join(f"- {line}" for line in body.splitlines())
            markdown.append(f"## {title}\n\n{bullets}")
        markdown.append(
            "Recuentos agregados de base y splits, sin deduplicar declaraciones. "
            "Las cadenas no confirman comportamiento. Ver apk_diag.txt y so.txt."
        )
        return {
            "apk_report.md": "\n\n".join(markdown),
            "apk_diag.txt": diag,
            "components.txt": components,
            "exported.txt": exported,
            "manifest_decoded.txt": f"{status}\n{components}\n{exported}",
            "so.txt": f"Bibliotecas: {c['native']}\nBytes: {c['native_bytes']}\n"
            + stats(self.abis, sorted(self.abis)),
            "native_strings.txt": summary(self.native),
            "il2cpp_strings.txt": summary(self.il2cpp),
            "urls.txt": schemes(self.total),
            "keys.txt": labels(self.total),
            "protections.txt": tls(self.total),
            "endpoints_jadx.txt": schemes(self.jadx) if c["jadx"] else unavailable,
            "secrets_jadx.txt": labels(self.jadx) if c["jadx"] else unavailable,
            "protections_jadx.txt": tls(self.jadx) if c["jadx"] else unavailable,
        }


def stats(counts, keys):
    return "\n".join(f"{name}: {counts[name.lower()]}" for name in keys)


def summary(counts):
    return f"Cadenas (ASCII y UTF-16LE, bloques de hasta 64 KiB): {counts['strings']}\n" + stats(
        counts, RUNTIMES
    )


def schemes(counts):
    return "Referencias por esquema, sin destinos\n" + stats(counts, ("http", "https", "ws", "wss"))


def labels(counts):
    return f"Bloques con etiquetas sensibles, sin valores: {counts['sensitive']}"


def tls(counts):
    return f"Bloques con referencias TLS (sin verificar configuración): {counts['tls']}"


def analyze(lab, requested):
    automatic = not requested
    paths = sorted(lab.iterdir()) if automatic else [Path(requested)]
    for path in paths:
        if path.suffix.lower() not in SUFFIXES and (automatic or path.suffix.lower() != ".zip"):
            continue
        if (automatic and path.name.startswith(".")) or not candidate(path):
            continue
        with tempfile.TemporaryDirectory() as work:
            inventory = Inventory(work)
            try:
                inventory.analyze(path)
                return inventory
            except (Invalid, *INVALID_ZIP):
                if not automatic:
                    raise
                print("Aviso: se omitió un candidato no válido.", file=sys.stderr)
    raise Invalid("Falta un APK, XAPK o APKS válido en el laboratorio.")


def run():
    if len(sys.argv) > 2:
        raise Invalid("Uso: nexus-analyze [app.apk]")
    lab = lab_reports.laboratory()
    with lab_reports.locked_reports(create=True) as reports:
        lab_reports.invalidate(reports)
        inventory = analyze(lab, sys.argv[1] if len(sys.argv) == 2 else os.getenv("APK_PATH"))
        lab_reports.publish_inventory(reports, inventory.reports())
    print(f"Análisis {inventory.mode} completado. reports/apk_report.md → nexus-report")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        run()
    except Invalid as error:
        sys.exit(f"Error: {error}")
    except BlockingIOError:
        sys.exit("Laboratorio ocupado. Reintenta más tarde.")
    except INVALID_ZIP:
        sys.exit("ZIP no válido o dañado.")
    except (OSError, subprocess.SubprocessError, ValueError, RuntimeError):
        sys.exit("No se pudo procesar el archivo. Revisa permisos, herramientas y espacio.")
