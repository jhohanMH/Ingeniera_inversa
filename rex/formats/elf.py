"""Parser ELF completo en Python puro (32/64 bits, LE/BE)."""
from __future__ import annotations

import struct

from rex.core.binview import BinView
from rex.core.model import BinaryModel, Import, Section, Symbol

EM = {
    3: "x86", 62: "x86_64", 40: "arm", 183: "arm64", 8: "mips", 243: "riscv",
    20: "ppc", 21: "ppc64", 2: "sparc", 43: "sparcv9", 22: "s390", 42: "sh",
    164: "hexagon", 247: "bpf", 258: "loongarch", 94: "xtensa", 83: "avr",
}
ET = {0: "NONE", 1: "REL", 2: "EXEC", 3: "DYN", 4: "CORE"}
OSABI = {0: "SYSV", 3: "Linux", 6: "Solaris", 9: "FreeBSD", 12: "OpenBSD", 97: "ARM", 255: "Standalone"}
PT = {0: "NULL", 1: "LOAD", 2: "DYNAMIC", 3: "INTERP", 4: "NOTE", 6: "PHDR", 7: "TLS",
      0x6474E550: "GNU_EH_FRAME", 0x6474E551: "GNU_STACK", 0x6474E552: "GNU_RELRO",
      0x6474E553: "GNU_PROPERTY"}
DT_NEEDED, DT_SONAME, DT_RPATH, DT_RUNPATH, DT_FLAGS, DT_FLAGS_1, DT_BIND_NOW = 1, 14, 15, 29, 30, 0x6FFFFFFB, 24
SHT_SYMTAB, SHT_DYNSYM, SHT_RELA, SHT_REL, SHT_NOTE, SHT_NOBITS = 2, 11, 4, 9, 7, 8
JUMP_SLOT = {62: 7, 3: 7, 183: 1026, 40: 22, 243: 5, 8: 127, 20: 21, 21: 21}
GLOB_DAT = {62: 6, 3: 6, 183: 1025, 40: 21}


def parse(view: BinView) -> BinaryModel:
    ident = view.read(0, 16)
    is64 = ident[4] == 2
    le = ident[5] == 1
    e = "<" if le else ">"
    if is64:
        (etype, mach, _ver, entry, phoff, shoff, flags, _ehsize, phentsize, phnum,
         shentsize, shnum, shstrndx) = view.unpack(e + "HHIQQQIHHHHHH", 16)
    else:
        (etype, mach, _ver, entry, phoff, shoff, flags, _ehsize, phentsize, phnum,
         shentsize, shnum, shstrndx) = view.unpack(e + "HHIIIIIHHHHHH", 16)
    m = BinaryModel(format="elf", arch=EM.get(mach, f"em_{mach}"), bits=64 if is64 else 32,
                    endian="little" if le else "big", entry=entry or None)
    if mach == 8 and is64:
        m.arch = "mips64"
    m.metadata.update(type=ET.get(etype, str(etype)), osabi=OSABI.get(ident[7], str(ident[7])),
                      machine=mach, flags=hex(flags))

    # ---- program headers -------------------------------------------------
    phdrs = []
    for i in range(min(phnum, 512)):
        off = phoff + i * phentsize
        try:
            if is64:
                p_type, p_flags, p_off, p_va, _pa, p_filesz, p_memsz, _al = view.unpack(e + "IIQQQQQQ", off)
            else:
                p_type, p_off, p_va, _pa, p_filesz, p_memsz, p_flags, _al = view.unpack(e + "IIIIIIII", off)
        except Exception:
            m.warnings.append(f"program header {i} truncado")
            break
        phdrs.append((p_type, p_flags, p_off, p_va, p_filesz, p_memsz))
        perms = ("r" if p_flags & 4 else "-") + ("w" if p_flags & 2 else "-") + ("x" if p_flags & 1 else "-")
        name = PT.get(p_type, hex(p_type))
        if p_type == 1:
            m.segments.append(Section(name=f"LOAD{len(m.segments)}", offset=p_off, size=p_filesz,
                                      va=p_va, vsize=p_memsz, perms=perms, kind="segment"))
        if p_type == 3:
            m.metadata["interpreter"] = view.cstr(p_off, p_filesz)
    m.metadata["program_headers"] = [
        {"type": PT.get(t, hex(t)), "flags": f, "offset": o, "va": hex(v), "filesz": fs, "memsz": ms}
        for t, f, o, v, fs, ms in phdrs
    ]
    if m.segments:
        m.image_base = min(s.va for s in m.segments)

    # ---- section headers -------------------------------------------------
    shdrs = []
    for i in range(min(shnum, 4096)):
        off = shoff + i * shentsize
        try:
            if is64:
                sh = view.unpack(e + "IIQQQQIIQQ", off)
            else:
                sh = view.unpack(e + "IIIIIIIIII", off)
        except Exception:
            if shoff:
                m.warnings.append(f"section header {i} truncado")
            break
        shdrs.append(sh)
    strtab_off = shdrs[shstrndx][4] if shdrs and shstrndx < len(shdrs) else None
    named = []
    for sh in shdrs:
        nm, stype, sflags, addr, off, size, link, info, _align, entsize = sh
        name = view.cstr(strtab_off + nm) if strtab_off is not None else ""
        named.append((name, sh))
        if stype == 0:
            continue
        perms = "r" + ("w" if sflags & 1 else "-") + ("x" if sflags & 4 else "-")
        fsize = 0 if stype == SHT_NOBITS else size
        m.sections.append(Section(name=name, offset=off, size=fsize, va=addr, vsize=size, perms=perms))

    # ---- symbols ---------------------------------------------------------
    sym_by_index: dict[int, list[str]] = {}
    for name, sh in named:
        nm, stype, *_ = sh
        if stype not in (SHT_SYMTAB, SHT_DYNSYM):
            continue
        _, _, _, _, off, size, link, _info, _al, entsize = sh
        if link >= len(shdrs) or not entsize:
            continue
        stroff = shdrs[link][4]
        names = []
        for j in range(min(size // entsize, 500_000)):
            so = off + j * entsize
            try:
                if is64:
                    st_name, st_info, _other, st_shndx, st_value, st_size = view.unpack(e + "IBBHQQ", so)
                else:
                    st_name, st_value, st_size, st_info, _other, st_shndx = view.unpack(e + "IIIBBH", so)
            except Exception:
                break
            sname = view.cstr(stroff + st_name, 1024) if st_name else ""
            names.append(sname)
            styp = st_info & 0xF
            bind = st_info >> 4
            if not sname:
                continue
            if st_shndx == 0:  # indefinido → import
                if stype == SHT_DYNSYM and styp in (0, 1, 2):
                    if not any(i.name == sname for i in m.imports):
                        m.imports.append(Import(name=sname.split("@")[0]))
                continue
            kind = {1: "object", 2: "func", 10: "func"}.get(styp)
            if kind is None:
                continue
            sym = Symbol(name=sname, va=st_value, size=st_size, kind=kind,
                         source="dynsym" if stype == SHT_DYNSYM else "symtab")
            m.symbols.append(sym)
            if stype == SHT_DYNSYM and bind in (1, 2) and st_value:
                m.exports.append(sym)
        sym_by_index[shdrs.index(sh)] = names
    # dedup símbolos (symtab + dynsym)
    seen = set()
    uniq = []
    for s in m.symbols:
        k = (s.name, s.va)
        if k not in seen:
            seen.add(k)
            uniq.append(s)
    m.symbols = uniq

    # ---- dynamic ---------------------------------------------------------
    dyn_sec = next((sh for n, sh in named if sh[1] == 6), None)
    dynflags = {}
    if dyn_sec:
        _, _, _, _, off, size, link, *_ = dyn_sec
        dstr = shdrs[link][4] if link < len(shdrs) else None
        step = 16 if is64 else 8
        for j in range(size // step):
            tag, val = view.unpack(e + ("qQ" if is64 else "iI"), off + j * step)
            if tag == 0:
                break
            if tag == DT_NEEDED and dstr is not None:
                m.libraries.append(view.cstr(dstr + val))
            elif tag in (DT_RPATH, DT_RUNPATH, DT_SONAME) and dstr is not None:
                dynflags[{DT_RPATH: "rpath", DT_RUNPATH: "runpath", DT_SONAME: "soname"}[tag]] = view.cstr(dstr + val)
            elif tag == DT_FLAGS:
                dynflags["flags"] = val
            elif tag == DT_FLAGS_1:
                dynflags["flags_1"] = val
            elif tag == DT_BIND_NOW:
                dynflags["bind_now"] = True
    m.metadata["dynamic"] = dynflags

    # ---- PLT: resolver direcciones de llamada de imports ----------------
    _resolve_plt(view, m, named, shdrs, sym_by_index, is64, e, mach)

    # ---- notes (build-id, ABI) -----------------------------------------
    for name, sh in named:
        if sh[1] != SHT_NOTE:
            continue
        off, size = sh[4], sh[5]
        p = off
        while p + 12 <= off + size:
            namesz, descsz, ntype = view.unpack(e + "III", p)
            nname = view.slice(p + 12, namesz).rstrip(b"\x00").decode("ascii", "replace")
            dpos = p + 12 + ((namesz + 3) & ~3)
            desc = view.slice(dpos, descsz)
            if nname == "GNU" and ntype == 3:
                m.metadata["build_id"] = desc.hex()
            elif nname == "Go" and ntype == 4:
                m.metadata["go_build_id"] = desc.decode("ascii", "replace")
            p = dpos + ((descsz + 3) & ~3)

    m.metadata["stripped"] = not any(s.source == "symtab" for s in m.symbols)
    m.metadata["section_count"] = len(m.sections)
    _language_hints(view, m)
    return m


def _resolve_plt(view, m, named, shdrs, sym_by_index, is64, e, mach):
    by_name = {n: sh for n, sh in named}
    rela = by_name.get(".rela.plt") or by_name.get(".rel.plt")
    if not rela:
        return
    is_rela = by_name.get(".rela.plt") is not None
    _, _, _, _, off, size, link, _info, _al, entsize = rela
    names = sym_by_index.get(link, [])
    entsize = entsize or (24 if is64 and is_rela else 16 if is64 else 12 if is_rela else 8)
    slots = []
    for j in range(size // entsize):
        ro = off + j * entsize
        if is64:
            r_off, r_info = view.unpack(e + "QQ", ro)
            sym, typ = r_info >> 32, r_info & 0xFFFFFFFF
        else:
            r_off, r_info = view.unpack(e + "II", ro)
            sym, typ = r_info >> 8, r_info & 0xFF
        nm = names[sym] if sym < len(names) else ""
        slots.append((nm.split("@")[0], r_off))
    plt_sec = by_name.get(".plt.sec")
    plt = by_name.get(".plt")
    imp_by_name = {i.name: i for i in m.imports}
    for idx, (nm, got) in enumerate(slots):
        if not nm:
            continue
        va = None
        if mach in (62, 3):
            if plt_sec:
                va = plt_sec[3] + idx * 16
            elif plt:
                va = plt[3] + (idx + 1) * 16
        elif mach == 183 and plt:
            va = plt[3] + 32 + idx * 16
        elif mach == 40 and plt:
            va = plt[3] + 20 + idx * 12
        imp = imp_by_name.get(nm)
        if imp is None:
            imp = Import(name=nm)
            m.imports.append(imp)
            imp_by_name[nm] = imp
        imp.va = va
        m.metadata.setdefault("got", {})[nm] = hex(got)


def _language_hints(view: BinView, m: BinaryModel) -> None:
    names = {s.name for s in m.sections}
    hints = []
    if ".gopclntab" in names or "go_build_id" in m.metadata or ".go.buildinfo" in names:
        hints.append("go")
    if any(s.name.startswith("_ZN") and s.name.endswith("E") and "17h" in s.name for s in m.symbols[:5000]) or \
            view.find(b"/rustc/") >= 0:
        hints.append("rust")
    if any(s.name.startswith("_Z") for s in m.symbols[:5000]) or any("libstdc++" in l for l in m.libraries):
        hints.append("c++")
    if view.find(b"PyInstaller") >= 0 or view.find(b"MEI\x0c\x0b\x0a\x0b\x0e") >= 0:
        hints.append("pyinstaller")
    if any("libpython" in l for l in m.libraries):
        hints.append("python-embedded")
    if view.find(b"Nuitka") >= 0:
        hints.append("nuitka")
    if view.find(b"dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX") >= 0:
        hints.append("electron")
    if view.find(b"NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2") >= 0:
        hints.append("node-sea")
    if view.find(b"libflutter") >= 0 or view.find(b"_kDartVmSnapshotData") >= 0:
        hints.append("flutter/dart")
    if view.find(b"GCC: (") >= 0:
        hints.append("gcc")
    if view.find(b"clang version") >= 0:
        hints.append("clang")
    m.metadata["language_hints"] = hints
