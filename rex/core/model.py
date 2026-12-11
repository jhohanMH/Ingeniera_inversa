"""Modelo normalizado de un binario, independiente del formato."""
from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Any


@dataclass
class Section:
    name: str
    offset: int
    size: int
    va: int = 0
    vsize: int = 0
    perms: str = "r--"  # rwx
    entropy: float | None = None
    kind: str = "section"  # section | segment

    @property
    def executable(self) -> bool:
        return "x" in self.perms


@dataclass
class Symbol:
    name: str
    va: int
    size: int = 0
    kind: str = "func"  # func | object | import | export | unknown
    source: str = "symtab"


@dataclass
class Import:
    name: str
    library: str | None = None
    va: int | None = None  # dirección de llamada (PLT / IAT / stub)
    ordinal: int | None = None


@dataclass
class BinaryModel:
    format: str
    arch: str = "unknown"  # x86, x86_64, arm, arm64, mips, riscv, ppc, wasm, dalvik, jvm, cil...
    bits: int = 0
    endian: str = "little"
    entry: int | None = None
    image_base: int = 0
    sections: list[Section] = field(default_factory=list)
    segments: list[Section] = field(default_factory=list)
    symbols: list[Symbol] = field(default_factory=list)
    imports: list[Import] = field(default_factory=list)
    exports: list[Symbol] = field(default_factory=list)
    libraries: list[str] = field(default_factory=list)
    metadata: dict[str, Any] = field(default_factory=dict)
    warnings: list[str] = field(default_factory=list)

    # ---- direcciones -------------------------------------------------
    def mapped_regions(self) -> list[Section]:
        regs = [s for s in self.segments if s.vsize or s.size]
        return regs or [s for s in self.sections if s.va]

    def va_to_offset(self, va: int) -> int | None:
        for reg in self.mapped_regions():
            if reg.va <= va < reg.va + max(reg.size, 0) and reg.size:
                return reg.offset + (va - reg.va)
        return None

    def offset_to_va(self, off: int) -> int | None:
        for reg in self.mapped_regions():
            if reg.offset <= off < reg.offset + reg.size:
                return reg.va + (off - reg.offset)
        return None

    def section_for_va(self, va: int) -> Section | None:
        for s in self.sections:
            if s.va and s.va <= va < s.va + max(s.vsize, s.size):
                return s
        return None

    def section_for_offset(self, off: int) -> Section | None:
        for s in self.sections:
            if s.size and s.offset <= off < s.offset + s.size:
                return s
        return None

    def executable_regions(self) -> list[Section]:
        secs = [s for s in self.sections if s.executable and s.size]
        return secs or [s for s in self.segments if s.executable and s.size]

    def symbol_at(self, va: int) -> Symbol | None:
        for s in self.symbols:
            if s.va == va:
                return s
        return None

    def import_by_va(self) -> dict[int, Import]:
        return {i.va: i for i in self.imports if i.va}

    def to_dict(self, brief: bool = False) -> dict[str, Any]:
        d = asdict(self)
        if brief:
            d["symbols"] = f"{len(self.symbols)} símbolos (usa la herramienta 'symbols')"
            d["imports"] = [f"{i.library + '!' if i.library else ''}{i.name}" for i in self.imports[:200]]
            d["exports"] = [e.name for e in self.exports[:200]]
        return d
