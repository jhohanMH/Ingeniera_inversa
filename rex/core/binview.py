"""Acceso seguro y acotado a bytes de un archivo (mmap para archivos grandes)."""
from __future__ import annotations

import hashlib
import mmap
import os
import struct
from functools import cached_property


class BinView:
    """Vista inmutable sobre los bytes de un objetivo.

    Todas las lecturas están acotadas: leer fuera de rango lanza ``BoundsError``
    en lugar de devolver basura, para que los parsers fallen de forma explícita.
    """

    def __init__(self, data: bytes | bytearray | memoryview | mmap.mmap, path: str | None = None):
        self._data = data
        self.path = path

    @classmethod
    def open(cls, path: str) -> "BinView":
        size = os.path.getsize(path)
        with open(path, "rb") as fh:
            if size == 0:
                return cls(b"", path)
            if size < 64 * 1024 * 1024:
                return cls(fh.read(), path)
            return cls(mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ), path)

    def __len__(self) -> int:
        return len(self._data)

    @property
    def data(self):
        return self._data

    def read(self, off: int, size: int) -> bytes:
        if off < 0 or size < 0 or off + size > len(self._data):
            raise BoundsError(f"lectura fuera de rango: off={off:#x} size={size:#x} len={len(self._data):#x}")
        return bytes(self._data[off:off + size])

    def slice(self, off: int, size: int) -> bytes:
        """Como read pero recorta en vez de fallar."""
        off = max(0, off)
        return bytes(self._data[off:off + max(0, size)])

    def unpack(self, fmt: str, off: int):
        size = struct.calcsize(fmt)
        return struct.unpack(fmt, self.read(off, size))

    def u8(self, off: int) -> int:
        return self.unpack("<B", off)[0]

    def u16(self, off: int, le: bool = True) -> int:
        return self.unpack("<H" if le else ">H", off)[0]

    def u32(self, off: int, le: bool = True) -> int:
        return self.unpack("<I" if le else ">I", off)[0]

    def u64(self, off: int, le: bool = True) -> int:
        return self.unpack("<Q" if le else ">Q", off)[0]

    def cstr(self, off: int, maxlen: int = 4096, encoding: str = "utf-8") -> str:
        if off < 0 or off >= len(self._data):
            return ""
        end = self._data.find(b"\x00", off, min(len(self._data), off + maxlen))
        if end < 0:
            end = min(len(self._data), off + maxlen)
        return bytes(self._data[off:end]).decode(encoding, "replace")

    def find(self, needle: bytes, start: int = 0, end: int | None = None) -> int:
        return self._data.find(needle, start, len(self._data) if end is None else end)

    def finditer(self, needle: bytes, start: int = 0, limit: int = 10_000):
        pos = start
        count = 0
        while count < limit:
            pos = self._data.find(needle, pos)
            if pos < 0:
                return
            yield pos
            pos += 1
            count += 1

    @cached_property
    def sha256(self) -> str:
        return hashlib.sha256(self._data).hexdigest()

    @cached_property
    def md5(self) -> str:
        return hashlib.md5(self._data).hexdigest()

    @cached_property
    def sha1(self) -> str:
        return hashlib.sha1(self._data).hexdigest()


class BoundsError(ValueError):
    pass
