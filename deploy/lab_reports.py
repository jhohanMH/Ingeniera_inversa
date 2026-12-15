"""Contrato de publicación y verificación común a los dos pasos de Nexus."""

import fcntl
import hashlib
import os
import stat
import tempfile
from contextlib import contextmanager
from pathlib import Path

REPORTS = (
    "apk_report.md",
    "apk_diag.txt",
    "components.txt",
    "urls.txt",
    "keys.txt",
    "protections.txt",
    "so.txt",
    "native_strings.txt",
    "il2cpp_strings.txt",
    "manifest_decoded.txt",
    "exported.txt",
    "endpoints_jadx.txt",
    "secrets_jadx.txt",
    "protections_jadx.txt",
)
STATE = ".analyze_state"


def laboratory():
    path = Path(os.getenv("REA_LAB") or "/workspace/lab").absolute()
    if path == Path("/") or not path.is_dir() or path.resolve() != path:
        raise ValueError("Directorio de laboratorio no válido.")
    return path


@contextmanager
def locked_reports(*, create=False):
    lab = laboratory()
    # nexus-run conserva el bloqueo entre procesos. Comprobar siempre su destino.
    flags = os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.dup(9) if os.environ.get("REA_SESSION_LOCK") == "9" else os.open(lab, flags)
    try:
        if not os.path.samestat(os.fstat(fd), lab.lstat()):
            raise ValueError("El directorio cambió.")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if create:
            try:
                os.mkdir("reports", mode=0o700, dir_fd=fd)
            except FileExistsError:
                pass
        # Fijar el directorio durante la operación aunque se renombre desde otra sesión.
        output = os.open("reports", flags, dir_fd=fd)
        try:
            yield Path(f"/proc/self/fd/{output}")
            if not os.path.samestat(os.fstat(output), (lab / "reports").lstat()):
                raise ValueError("Cambió el directorio de informes.")
        finally:
            os.close(output)
    finally:
        os.close(fd)


def state_for(contents):
    """Detectar mezclas y cambios accidentales. No equivale a una firma."""
    if set(contents) != set(REPORTS):
        raise ValueError("Inventario incompleto.")
    lines = ["REA_INVENTORY_V2"]
    for name in REPORTS:
        data = contents[name]
        if not data.strip() or len(data) > 200_000:
            raise ValueError("Tamaño de informe no válido.")
        lines.append(f"{hashlib.sha256(data).hexdigest()}  {name}")
    return ("\n".join(lines) + "\n").encode()


def invalidate(reports):
    for name in (STATE, "final.md", "agent_run.log"):
        (reports / name).unlink(missing_ok=True)


def publish_inventory(reports, texts):
    contents = {key: (value.rstrip() + "\n").encode() for key, value in texts.items()}
    contents[STATE] = state_for(contents)
    with tempfile.TemporaryDirectory(dir=reports) as work:
        for name, data in contents.items():
            (Path(work) / name).write_bytes(data)
        # El marcador de integridad siempre se publica en último lugar.
        for name in (*REPORTS, STATE):
            (Path(work) / name).replace(reports / name)


def read_file(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > 200_000:
            raise ValueError("Informe no válido.")
        return source.read(200_001)


def verified_contents(reports):
    # Nunca resolver una ruta procedente del marcador o listar .txt ajenos.
    expected = read_file(reports / STATE)
    if not expected.startswith(b"REA_INVENTORY_V2\n"):
        raise ValueError("Se necesita un inventario actualizado.")
    raw = {name: read_file(reports / name) for name in REPORTS}
    if expected != state_for(raw):
        raise ValueError("El inventario ha cambiado.")
    return {name: data.decode("utf-8") for name, data in raw.items()}
