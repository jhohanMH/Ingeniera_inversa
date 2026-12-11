"""Evidencia trazable: cada hallazgo apunta a bytes concretos y es reproducible.

Se distinguen cuatro niveles epistémicos (igual que un buen informe forense):
- observation: leído directamente de los bytes.
- derivation: calculado de forma determinista a partir de observaciones.
- inference: hipótesis razonable, con confianza < 1.
- unknown: algo que no se pudo determinar (y por qué).
"""
from __future__ import annotations

import hashlib
from dataclasses import asdict, dataclass, field
from typing import Any

LEVELS = ("observation", "derivation", "inference", "unknown")


@dataclass
class Evidence:
    kind: str
    summary: str
    level: str = "observation"
    confidence: float = 1.0
    offset: int | None = None
    va: int | None = None
    size: int = 0
    tool: str = ""
    data: dict[str, Any] = field(default_factory=dict)
    target_sha256: str = ""
    id: str = ""

    def __post_init__(self) -> None:
        if self.level not in LEVELS:
            raise ValueError(f"nivel de evidencia inválido: {self.level}")
        if not self.id:
            h = hashlib.sha1(
                f"{self.target_sha256}|{self.kind}|{self.offset}|{self.va}|{self.summary}".encode()
            ).hexdigest()[:12]
            self.id = f"E-{h}"

    def to_dict(self) -> dict[str, Any]:
        d = asdict(self)
        if self.offset is not None:
            d["offset_hex"] = hex(self.offset)
        if self.va is not None:
            d["va_hex"] = hex(self.va)
        return {k: v for k, v in d.items() if v not in (None, {}, "")}
