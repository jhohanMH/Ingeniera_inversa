"""Parser PE/COFF en Python puro: imports, exports, imphash, Rich header,
TLS callbacks, PDB, mitigaciones, recursos de versión y cabecera CLR (.NET)."""
from __future__ import annotations

import hashlib
import re

from rex.core.binview import BinView
from rex.core.model import BinaryModel, Import, Section, Symbol

MACHINE = {0x14C: "x86", 0x8664: "x86_64", 0x1C0: "arm", 0x1C4: "arm", 0xAA64: "arm64",
           0x200: "ia64", 0x5064: "riscv64", 0xEBC: "ebc"}
SUBSYSTEM = {1: "native", 2: "windows_gui", 3: "windows_cui", 9: "wince", 10: "efi_app",
             11: "efi_boot_driver", 12: "efi_runtime_driver", 16: "boot_app"}
DLLCHAR = {0x20: "HIGH_ENTROPY_VA", 0x40: "DYNAMIC_BASE(ASLR)", 0x80: "FORCE_INTEGRITY",
           0x100: "NX_COMPAT(DEP)", 0x200: "NO_ISOLATION", 0x400: "NO_SEH", 0x800: "NO_BIND",
           0x1000: "APPCONTAINER", 0x2000: "WDM_DRIVER", 0x4000: "GUARD_CF", 0x8000: "TERMINAL_SERVER_AWARE"}
DIRS = ["export", "import", "resource", "exception", "security", "basereloc", "debug", "architecture",
        "globalptr", "tls", "load_config", "bound_import", "iat", "delay_import", "clr", "reserved"]
RICH_PRODUCTS = {0x0104: "VS2015+ C++", 0x0105: "VS2015+ C", 0x0103: "VS2015+ MASM", 0x0102: "VS2015+ Linker",
                 0x00FF: "VS2015 Resource", 0x0101: "VS2015 Export", 0x0001: "Import (old)", 0x0093: "VS2008 C++"}


def parse(view: BinView) -> BinaryModel:
    pe = view.u32(0x3C)
    machine, nsec, timestamp, _symptr, _nsyms, opt_size, characteristics = view.unpack("<HHIIIHH", pe + 4)
    opt = pe + 24
    magic = view.u16(opt)
    is64 = magic == 0x20B
    m = BinaryModel(format="pe", arch=MACHINE.get(machine, hex(machine)), bits=64 if is64 else 32)
    if is64:
        entry_rva = view.u32(opt + 16)
        image_base = view.u64(opt + 24)
        dd_off = opt + 112
        nrva = view.u32(opt + 108)
    else:
        entry_rva = view.u32(opt + 16)
        image_base = view.u32(opt + 28)
        dd_off = opt + 96
        nrva = view.u32(opt + 92)
    section_align, file_align = view.unpack("<II", opt + 32)
    subsystem = view.u16(opt + 68)
    dllchar = view.u16(opt + 70)
    checksum = view.u32(opt + 64)
    m.image_base = image_base
    m.entry = image_base + entry_rva if entry_rva else None
    dirs = {}
    for i in range(min(nrva, 16)):
        rva, size = view.unpack("<II", dd_off + i * 8)
        if rva or size:
            dirs[DIRS[i]] = (rva, size)

    sec_off = opt + opt_size
    for i in range(min(nsec, 96)):
        so = sec_off + i * 40
        raw = view.read(so, 40)
        name = raw[:8].rstrip(b"\x00").decode("latin-1")
        vsize, va, rsize, rptr = view.unpack("<IIII", so + 8)
        ch = view.u32(so + 36)
        perms = ("r" if ch & 0x40000000 else "-") + ("w" if ch & 0x80000000 else "-") + ("x" if ch & 0x20000000 else "-")
        rsize_eff = min(rsize, max(0, len(view) - rptr))
        sec = Section(name=name, offset=rptr, size=rsize_eff, va=image_base + va, vsize=vsize, perms=perms)
        m.sections.append(sec)
        m.segments.append(Section(name=name, offset=rptr, size=rsize_eff, va=image_base + va, vsize=vsize,
                                  perms=perms, kind="segment"))

    def rva2off(rva: int) -> int | None:
        for s in m.sections:
            base = s.va - image_base
            if base <= rva < base + max(s.vsize, s.size):
                if rva - base < s.size:
                    return s.offset + (rva - base)
                return None
        if rva < len(view) and rva < (m.sections[0].offset if m.sections else len(view)):
            return rva
        return None

    m.metadata.update(
        timestamp=timestamp, characteristics=hex(characteristics), dll=bool(characteristics & 0x2000),
        subsystem=SUBSYSTEM.get(subsystem, subsystem), dll_characteristics=[v for k, v in DLLCHAR.items() if dllchar & k],
        checksum=hex(checksum), data_directories={k: {"rva": hex(v[0]), "size": v[1]} for k, v in dirs.items()},
        section_alignment=section_align, file_alignment=file_align,
    )

    _imports(view, m, dirs, rva2off, is64, image_base)
    _delay_imports(view, m, dirs, rva2off, is64, image_base)
    _exports(view, m, dirs, rva2off, image_base)
    _rich(view, m, pe)
    _debug(view, m, dirs, rva2off)
    _tls(view, m, dirs, rva2off, is64, image_base)
    _load_config(view, m, dirs, rva2off, is64)
    _version_info(view, m)
    if "clr" in dirs:
        off = rva2off(dirs["clr"][0])
        if off is not None:
            _cb, major, minor, md_rva, md_size, flags = view.unpack("<IHHIII", off)
            m.metadata["clr"] = {"runtime": f"{major}.{minor}", "flags": hex(flags), "il_only": bool(flags & 1),
                                 "metadata_offset": rva2off(md_rva), "metadata_size": md_size}
            m.metadata["language_hints"] = ["dotnet"]
    if "security" in dirs:
        m.metadata["authenticode"] = {"offset": dirs["security"][0], "size": dirs["security"][1]}
    m.metadata["imphash"] = imphash(m)
    m.metadata["overlay"] = _overlay(view, m)
    m.metadata["rva2off"] = None  # no serializable
    m.metadata.pop("rva2off")
    m.metadata.setdefault("language_hints", _lang(view, m))
    return m


def _imports(view, m, dirs, rva2off, is64, image_base):
    if "import" not in dirs:
        return
    off = rva2off(dirs["import"][0])
    if off is None:
        return
    for i in range(4096):
        try:
            oft, _ts, _fwd, name_rva, ft = view.unpack("<IIIII", off + i * 20)
        except Exception:
            break
        if not (oft or name_rva or ft):
            break
        noff = rva2off(name_rva)
        lib = view.cstr(noff, 256) if noff is not None else "?"
        m.libraries.append(lib)
        thunk_rva = oft or ft
        toff = rva2off(thunk_rva)
        if toff is None:
            continue
        step = 8 if is64 else 4
        for j in range(65536):
            try:
                val = view.u64(toff + j * step) if is64 else view.u32(toff + j * step)
            except Exception:
                break
            if val == 0:
                break
            iat_va = image_base + ft + j * step
            ord_flag = 1 << (63 if is64 else 31)
            if val & ord_flag:
                m.imports.append(Import(name=f"ord{val & 0xFFFF}", library=lib, va=iat_va, ordinal=val & 0xFFFF))
            else:
                hoff = rva2off(val & 0x7FFFFFFF)
                nm = view.cstr(hoff + 2, 512) if hoff is not None else "?"
                m.imports.append(Import(name=nm, library=lib, va=iat_va))


def _delay_imports(view, m, dirs, rva2off, is64, image_base):
    if "delay_import" not in dirs:
        return
    off = rva2off(dirs["delay_import"][0])
    if off is None:
        return
    for i in range(512):
        try:
            _attr, name_rva, _hmod, iat_rva, int_rva, *_ = view.unpack("<IIIIIIII", off + i * 32)
        except Exception:
            break
        if not name_rva:
            break
        noff = rva2off(name_rva)
        lib = view.cstr(noff, 256) if noff is not None else "?"
        m.libraries.append(lib)
        toff = rva2off(int_rva)
        step = 8 if is64 else 4
        for j in range(65536 if toff is not None else 0):
            val = view.u64(toff + j * step) if is64 else view.u32(toff + j * step)
            if not val:
                break
            hoff = rva2off(val & 0x7FFFFFFF)
            nm = view.cstr(hoff + 2, 512) if hoff is not None and not (val >> (63 if is64 else 31)) else f"ord{val & 0xFFFF}"
            m.imports.append(Import(name=nm, library=lib + " (delay)", va=image_base + iat_rva + j * step))


def _exports(view, m, dirs, rva2off, image_base):
    if "export" not in dirs:
        return
    off = rva2off(dirs["export"][0])
    if off is None:
        return
    (_ch, _ts, _maj, _min, name_rva, base, nfuncs, nnames, funcs_rva, names_rva, ords_rva) = view.unpack("<IIHHIIIIIII", off)
    noff = rva2off(name_rva)
    m.metadata["export_name"] = view.cstr(noff) if noff is not None else None
    foff, nameoff, ordoff = rva2off(funcs_rva), rva2off(names_rva), rva2off(ords_rva)
    if foff is None:
        return
    names = {}
    if nameoff is not None and ordoff is not None:
        for i in range(min(nnames, 65536)):
            nrva = view.u32(nameoff + i * 4)
            o = view.u16(ordoff + i * 2)
            no = rva2off(nrva)
            names[o] = view.cstr(no) if no is not None else f"?{i}"
    exp_lo, exp_hi = dirs["export"][0], dirs["export"][0] + dirs["export"][1]
    for i in range(min(nfuncs, 65536)):
        frva = view.u32(foff + i * 4)
        if not frva:
            continue
        name = names.get(i, f"ord{base + i}")
        if exp_lo <= frva < exp_hi:  # forwarder
            fo = rva2off(frva)
            name += f" -> {view.cstr(fo) if fo is not None else '?'}"
        sym = Symbol(name=name, va=image_base + frva, kind="func", source="export")
        m.exports.append(sym)
        m.symbols.append(sym)


def _rich(view, m, pe):
    dos = view.slice(0, pe)
    idx = dos.find(b"Rich")
    if idx < 0:
        return
    key = int.from_bytes(dos[idx + 4: idx + 8], "little")
    start = None
    for p in range(idx - 4, 0x40 - 4, -4):
        if int.from_bytes(dos[p:p + 4], "little") ^ key == 0x536E6144:  # 'DanS'
            start = p
            break
    if start is None:
        return
    entries = []
    for p in range(start + 16, idx, 8):
        compid = int.from_bytes(dos[p:p + 4], "little") ^ key
        count = int.from_bytes(dos[p + 4:p + 8], "little") ^ key
        prod, build = compid >> 16, compid & 0xFFFF
        entries.append({"product": RICH_PRODUCTS.get(prod, hex(prod)), "build": build, "count": count})
    m.metadata["rich_header"] = {"key": hex(key), "entries": entries,
                                 "hash": hashlib.md5(dos[start:idx]).hexdigest()}


def _debug(view, m, dirs, rva2off):
    if "debug" not in dirs:
        return
    off = rva2off(dirs["debug"][0])
    if off is None:
        return
    for i in range(dirs["debug"][1] // 28):
        _ch, _ts, _ma, _mi, typ, size, _rva, ptr = view.unpack("<IIHHIIII", off + i * 28)
        if typ == 2 and view.slice(ptr, 4) == b"RSDS":
            guid = view.slice(ptr + 4, 16)
            age = view.u32(ptr + 20)
            m.metadata["pdb"] = {"path": view.cstr(ptr + 24, 1024), "guid": guid.hex(), "age": age}
        elif typ == 16:
            m.metadata["reproducible_build"] = True


def _tls(view, m, dirs, rva2off, is64, image_base):
    if "tls" not in dirs:
        return
    off = rva2off(dirs["tls"][0])
    if off is None:
        return
    cb_va = view.u64(off + 24) if is64 else view.u32(off + 12)
    callbacks = []
    if cb_va:
        coff = rva2off(cb_va - image_base)
        step = 8 if is64 else 4
        for j in range(64 if coff is not None else 0):
            v = view.u64(coff + j * step) if is64 else view.u32(coff + j * step)
            if not v:
                break
            callbacks.append(hex(v))
            m.symbols.append(Symbol(name=f"tls_callback_{j}", va=v, kind="func", source="tls"))
    m.metadata["tls_callbacks"] = callbacks


def _load_config(view, m, dirs, rva2off, is64):
    if "load_config" not in dirs:
        return
    off = rva2off(dirs["load_config"][0])
    if off is None:
        return
    size = view.u32(off)
    info = {"size": size}
    gf_off = 0x90 if is64 else 0x58
    if size > gf_off + 4:
        gflags = view.u32(off + gf_off)
        info["guard_flags"] = hex(gflags)
        info["cfg_instrumented"] = bool(gflags & 0x100)
    sc_off = 0x58 if is64 else 0x3C
    if size > sc_off + 8:
        info["security_cookie"] = hex(view.u64(off + sc_off) if is64 else view.u32(off + sc_off))
    m.metadata["load_config"] = info


_VER_KEYS = ["CompanyName", "FileDescription", "FileVersion", "InternalName", "LegalCopyright",
             "OriginalFilename", "ProductName", "ProductVersion"]


def _version_info(view, m):
    rsrc = next((s for s in m.sections if s.name == ".rsrc"), None)
    if not rsrc:
        return
    blob = view.slice(rsrc.offset, rsrc.size)
    out = {}
    for key in _VER_KEYS:
        k = key.encode("utf-16le") + b"\x00\x00"
        i = blob.find(k)
        if i < 0:
            continue
        j = i + len(k)
        j += (4 - (j % 4)) % 4 if (rsrc.offset + j) % 4 else 0
        end = blob.find(b"\x00\x00", j)
        while end > 0 and (end - j) % 2:
            end = blob.find(b"\x00\x00", end + 1)
        if end > j:
            out[key] = blob[j:end].decode("utf-16le", "replace").strip("\x00 ")
    if out:
        m.metadata["version_info"] = out
    if blob.find(b"<assembly") >= 0:
        mi = blob.find(b"<assembly")
        manifest = blob[mi: blob.find(b"</assembly>", mi) + 11].decode("utf-8", "replace")
        lvl = re.search(r'requestedExecutionLevel\s+level="(\w+)"', manifest)
        m.metadata["manifest_execution_level"] = lvl.group(1) if lvl else None


def _overlay(view, m):
    end = max((s.offset + s.size for s in m.sections), default=0)
    sec = m.metadata.get("authenticode")
    size = len(view) - end
    if size <= 0:
        return None
    return {"offset": end, "size": size, "is_signature_only": bool(sec and sec["offset"] == end and sec["size"] >= size)}


def imphash(m: BinaryModel) -> str | None:
    """imphash compatible con pefile: md5 de 'lib.func' en minúsculas separados por coma."""
    parts = []
    for imp in m.imports:
        if not imp.library or "(delay)" in imp.library:
            continue
        lib = imp.library.lower()
        for ext in (".dll", ".ocx", ".sys"):
            if lib.endswith(ext):
                lib = lib[: -len(ext)]
        name = imp.name.lower()
        if imp.ordinal is not None and name.startswith("ord"):
            name = f"ord{imp.ordinal}"
        parts.append(f"{lib}.{name}")
    if not parts:
        return None
    return hashlib.md5(",".join(parts).encode()).hexdigest()


def _lang(view, m):
    hints = []
    names = {s.name for s in m.sections}
    if any(n.startswith("UPX") for n in names):
        hints.append("upx-packed")
    if view.find(b"Go build ID:") >= 0 or ".symtab" in names and view.find(b"runtime.gopanic") >= 0:
        hints.append("go")
    if view.find(b"/rustc/") >= 0:
        hints.append("rust")
    if any("msvcp" in l.lower() for l in m.libraries):
        hints.append("c++ (msvc)")
    if any(l.lower().startswith("python") for l in m.libraries) or view.find(b"PyInstaller") >= 0 or view.find(b"_MEIPASS") >= 0:
        hints.append("pyinstaller/python")
    if view.find(b"AutoIt") >= 0:
        hints.append("autoit")
    if view.find(b"Embarcadero") >= 0 or view.find(b"Borland") >= 0:
        hints.append("delphi")
    if view.find(b"Nullsoft") >= 0:
        hints.append("nsis-installer")
    if view.find(b"Inno Setup") >= 0:
        hints.append("inno-setup")
    if view.find(b"dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX") >= 0:
        hints.append("electron")
    return hints
