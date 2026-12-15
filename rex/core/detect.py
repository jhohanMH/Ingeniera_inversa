"""Identificación de formato por firmas mágicas y estructura (no por extensión)."""
from __future__ import annotations

import os
import zipfile
from dataclasses import dataclass

from rex.core.binview import BinView, BoundsError


@dataclass
class Detection:
    format: str
    description: str
    family: str  # native | managed | mobile | web | archive | firmware | data | script
    confidence: float = 1.0


_MAGICS: list[tuple[int, bytes, str, str, str]] = [
    (0, b"\x7fELF", "elf", "Ejecutable/objeto ELF", "native"),
    (0, b"\xfe\xed\xfa\xce", "macho", "Mach-O 32-bit (big endian)", "native"),
    (0, b"\xce\xfa\xed\xfe", "macho", "Mach-O 32-bit", "native"),
    (0, b"\xfe\xed\xfa\xcf", "macho", "Mach-O 64-bit (big endian)", "native"),
    (0, b"\xcf\xfa\xed\xfe", "macho", "Mach-O 64-bit", "native"),
    (0, b"dex\n", "dex", "Bytecode Dalvik (DEX)", "mobile"),
    (0, b"\x00asm", "wasm", "Módulo WebAssembly", "web"),
    (0, b"\x03\x00\x08\x00", "axml", "XML binario de Android", "mobile"),
    (0, b"bplist00", "bplist", "Property list binaria de Apple", "data"),
    (0, b"\x1f\x8b", "gzip", "Comprimido gzip", "archive"),
    (0, b"BZh", "bzip2", "Comprimido bzip2", "archive"),
    (0, b"\xfd7zXZ\x00", "xz", "Comprimido xz", "archive"),
    (0, b"7z\xbc\xaf\x27\x1c", "7z", "Archivo 7-Zip", "archive"),
    (0, b"Rar!\x1a\x07", "rar", "Archivo RAR", "archive"),
    (0, b"\x28\xb5\x2f\xfd", "zstd", "Comprimido zstd", "archive"),
    (0, b"!<arch>\n", "ar", "Archivo ar (lib estática / .deb)", "archive"),
    (0, b"%PDF", "pdf", "Documento PDF", "data"),
    (0, b"\x89PNG", "png", "Imagen PNG", "data"),
    (0, b"SQLite format 3\x00", "sqlite", "Base de datos SQLite", "data"),
    (0, b"\x27\x05\x19\x56", "uimage", "Imagen U-Boot (uImage)", "firmware"),
    (0, b"\xd0\x0d\xfe\xed", "dtb", "Device Tree Blob / FIT", "firmware"),
    (0, b"ANDROID!", "android_boot", "Imagen de arranque Android", "firmware"),
    (0, b"UF2\n", "uf2", "Firmware UF2", "firmware"),
    (0, b"hsqs", "squashfs", "Sistema de archivos SquashFS", "firmware"),
    (0, b"GDPC", "godot_pck", "Paquete Godot PCK", "data"),
    (0, b"UnityFS", "unityfs", "Bundle de assets Unity", "data"),
    (0, b"\xaf\x1b\xb1\xfa", "il2cpp_metadata", "global-metadata.dat de IL2CPP", "managed"),
    (0, b"FOR1", "beam", "Módulo Erlang BEAM (IFF)", "managed"),
    (0, b"#!", "script", "Script con shebang", "script"),
    (257, b"ustar", "tar", "Archivo tar", "archive"),
    (0, b"\x04\x00\x00\x00\x00\x00\x00\x00", "asar_candidate", "Posible archivo Electron ASAR", "web"),
]

_PYC_MAGICS = {
    3394: "3.7", 3413: "3.8", 3425: "3.9", 3439: "3.10", 3495: "3.11",
    3531: "3.12", 3571: "3.13", 3605: "3.14",
}


def _is_text(sample: bytes) -> bool:
    if not sample:
        return False
    if b"\x00" in sample:
        return False
    printable = sum(1 for b in sample if 32 <= b < 127 or b in (9, 10, 13) or b >= 0x80)
    return printable / len(sample) > 0.95


def detect(view: BinView) -> Detection:
    head = view.slice(0, 4096)
    if len(head) >= 2 and head[:2] == b"MZ":
        if len(view) > 0x40:
            pe_off = int.from_bytes(view.slice(0x3C, 4), "little")
            if view.slice(pe_off, 4) == b"PE\x00\x00":
                return Detection("pe", "Ejecutable Windows PE/COFF", "native")
        return Detection("mz", "Ejecutable DOS MZ", "native", 0.8)
    if head[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
        # cafebabe: Mach-O fat o clase Java. Java: major version >= 45 en bytes 6-7.
        n = int.from_bytes(head[4:8], "big")
        if n < 30:
            return Detection("macho_fat", "Mach-O universal (fat)", "native")
        return Detection("javaclass", "Clase Java (.class)", "managed")
    for off, magic, fmt, desc, fam in _MAGICS:
        if head[off:off + len(magic)] == magic:
            if fmt == "asar_candidate":
                if _looks_like_asar(view):
                    return Detection("asar", "Archivo Electron ASAR", "web")
                continue
            return Detection(fmt, desc, fam)
    if head[:4] == b"PK\x03\x04" or head[:4] == b"PK\x05\x06":
        return _detect_zip(view)
    if len(head) >= 4 and head[2:4] == b"\r\n":
        magic = int.from_bytes(head[:2], "little")
        if magic in _PYC_MAGICS:
            return Detection("pyc", f"Bytecode Python {_PYC_MAGICS[magic]}", "managed")
    if head[:1] == b":" and _is_text(head) and all(
        ln.startswith(":") for ln in head.decode("ascii", "replace").splitlines()[:5] if ln.strip()
    ):
        return Detection("ihex", "Intel HEX", "firmware")
    if _is_text(head):
        name = (view.path or "").lower()
        txt = head.decode("utf-8", "replace")
        if name.endswith((".js", ".mjs", ".cjs", ".jsx", ".ts", ".tsx")) or any(
            k in txt for k in ("function(", "=>", "require(", "export ", "import ", "webpack")
        ):
            return Detection("javascript", "Código JavaScript/TypeScript", "web", 0.85)
        if name.endswith(".map") and '"mappings"' in txt:
            return Detection("sourcemap", "Source map de JavaScript", "web")
        if txt.lstrip().startswith(("<!doctype html", "<!DOCTYPE html", "<html")):
            return Detection("html", "Documento HTML", "web")
        return Detection("text", "Texto", "data", 0.7)
    return Detection("unknown", "Formato desconocido (datos crudos / firmware?)", "data", 0.2)


def _looks_like_asar(view: BinView) -> bool:
    try:
        hsize = view.u32(4)
        jlen = view.u32(12)
        return 16 + jlen <= len(view) and view.slice(16, 9).startswith(b'{"files"') and hsize >= jlen
    except BoundsError:
        return False


def _detect_zip(view: BinView) -> Detection:
    name = (view.path or "").lower()
    try:
        if view.path and os.path.isfile(view.path):
            with zipfile.ZipFile(view.path) as zf:
                names = set(zf.namelist())
        else:
            import io

            with zipfile.ZipFile(io.BytesIO(bytes(view.data))) as zf:
                names = set(zf.namelist())
    except (zipfile.BadZipFile, OSError, ValueError, NotImplementedError, EOFError):
        return Detection("zip", "Archivo ZIP (no legible)", "archive", 0.6)
    if "AndroidManifest.xml" in names:
        if any(n.startswith("classes") and n.endswith(".dex") for n in names):
            return Detection("apk", "Aplicación Android (APK)", "mobile")
        return Detection("apk", "Paquete Android (AAB/APK parcial)", "mobile", 0.8)
    if "base/manifest/AndroidManifest.xml" in names:
        return Detection("aab", "Android App Bundle (AAB)", "mobile")
    if any(n.startswith("Payload/") and n.endswith(".app/Info.plist") for n in names):
        return Detection("ipa", "Aplicación iOS (IPA)", "mobile")
    if "META-INF/MANIFEST.MF" in names or any(n.endswith(".class") for n in names):
        return Detection("jar", "Archivo Java (JAR/WAR)", "managed")
    if any(n.endswith(".dist-info/WHEEL") for n in names):
        return Detection("wheel", "Paquete Python wheel", "managed")
    if any(n.endswith(".nuspec") for n in names):
        return Detection("nupkg", "Paquete NuGet", "managed")
    if "[Content_Types].xml" in names:
        return Detection("ooxml", "Documento Office Open XML", "data")
    if name.endswith(".crx"):
        return Detection("crx", "Extensión de navegador", "web")
    if "manifest.json" in names:
        return Detection("webext", "Extensión de navegador (ZIP)", "web", 0.8)
    return Detection("zip", "Archivo ZIP", "archive")
