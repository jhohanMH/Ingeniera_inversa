"""Pruebas del arranque con PATH aislado, sin red, GPU ni permisos de root."""

import hashlib
import json
import os
import select
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "rea-lab.sh"


class BootstrapTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.opt = self.root / "mis herramientas"
        self.profile = self.root / "rea-lab.sh"
        self.config = self.opt / "opencode-rea.json"
        self.events = self.root / "events"
        self.env = {
            "HOME": tmp.name,
            "PATH": str(self.bin),
            "OPT": str(self.opt),
            "REA_LAB": str(self.root / "mi lab"),
            "REA_PROFILE": str(self.profile),
            "MODEL": "example:1",
            "JADX_SHA256": hashlib.sha256(b"mock").hexdigest(),
        }

        # No heredar el PATH ni variables del entorno real. Cualquier intento
        # de instalación o acceso a la red queda limitado a estos dobles.
        for cmd in ("mktemp", "mkdir", "mv", "rm", "sha256sum", "sort", "nohup", "sleep"):
            (self.bin / cmd).symlink_to(shutil.which(cmd))
        (self.bin / "python3").symlink_to(sys.executable)
        for cmd in (
            "git",
            "unzip",
            "xz",
            "tar",
            "file",
            "lspci",
            "strings",
            "flock",
            "zstd",
            "nvidia-smi",
            "opencode",
            "apt-get",
            "npm",
            "pkill",
        ):
            self.stub(cmd, "echo unexpected >> events; exit 1")
        self.stub("node", "echo v24.22.3")
        self.stub(
            "npx",
            """
[[ $1 == -y && $2 == rea-agents@* && $3 == doctor && -n $JAVA_HOME && -n $GHIDRA_INSTALL_DIR ]]
if [[ -s ${REA_JADX_MCP_JAR:-} ]]; then echo verified; else echo skipped; fi >> events
""",
        )
        self.stub(
            "ollama",
            """
case "$1" in
  --version) echo 'Warning: client version is 0.25.1' >&2; exit 1 ;;
  serve) echo serve >> events; : > ready ;;
  *) echo unexpected >> events; exit 1 ;;
esac
""",
        )
        self.stub(
            "curl",
            """
case "$*" in
  *"/api/version") [[ -f ready ]]; echo '{"version":"0.25.1"}' ;;
  *"/api/tags") python3 -I -c 'import json; print(json.dumps({"models": [{"name":"example:1"}]*25000}))' ;;
  *"jadx-headless-mcp"*)
    while [[ $1 != -o ]]; do shift; done
    printf %s "${DOWNLOAD:-mock}" > "$2"
    echo download >> events ;;
  *) echo unexpected >> events; exit 1 ;;
esac
""",
        )
        # Asegurar que los intérpretes embebidos no importan módulos del directorio actual.
        (self.root / "json.py").write_text("raise RuntimeError('import local')")

    def stub(self, name, body):
        path = self.bin / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        path.chmod(0o700)

    def run_lab(self, *args, status=0):
        result = subprocess.run(
            ["/bin/bash", SCRIPT, *args],
            cwd=self.root,
            env=self.env,
            timeout=10,
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return result

    def install_stubs(self):
        self.stub(self.opt / "jdk-25/bin/java", "exit 0")
        self.stub(self.opt / "ghidra_12.2_PUBLIC/support/analyzeHeadless", "exit 0")

    def test_check_is_read_only(self):
        before = set(self.root.rglob("*"))
        result = self.run_lab("--check", status=1)
        self.assertIn("Falta o falla: JDK", result.stderr)
        self.assertEqual(before, set(self.root.rglob("*")))

    def test_node_engine_boundaries(self):
        self.install_stubs()
        self.run_lab()
        for version in ("22.23.3", "23.9.0", "24.0.1", "24.22.0", "25.0.0", "26.12.0"):
            with self.subTest(node=version):
                self.stub("node", f"echo v{version}")
                result = self.run_lab("--check", status=1)
                self.assertIn("Falta o falla: Node compatible", result.stderr)
        for version in ("22.23.4", "24.22.1", "24.24.0", "26.12.1", "27.0.0"):
            with self.subTest(node=version):
                self.stub("node", f"echo v{version}")
                self.run_lab("--check")

    def test_start_twice_and_check(self):
        self.install_stubs()
        self.run_lab()
        data = json.loads(self.config.read_text())
        self.assertEqual(data["model"], "ollama/example:1")
        self.assertIn("REA_JADX_MCP_JAR", data["mcp"]["rea"]["environment"])
        snapshots = self.config.read_bytes(), self.profile.read_bytes()
        self.run_lab()
        self.run_lab("--check")
        self.assertEqual(snapshots, (self.config.read_bytes(), self.profile.read_bytes()))
        self.assertEqual(
            self.events.read_text().splitlines(), ["serve", "download", "verified", "verified"]
        )
        subprocess.run(
            [
                "/bin/bash",
                "-eu",
                "-c",
                """
source "$REA_PROFILE"
initial=$PATH
source "$REA_PROFILE"
[[ $PATH == "$initial" && $OLLAMA_MODEL == "$MODEL" && -s $REA_JADX_MCP_JAR ]]
[[ -s $OPENCODE_CONFIG && $REA_OPT == "$OPT" && -d $REA_LAB ]]
""",
            ],
            env=self.env,
            cwd=self.root,
            check=True,
        )

    @unittest.skipUnless(os.getenv("TEST_JADX_HEADLESS_JAR"), "requiere el JAR oficial y Java")
    def test_jadx_headless_stops_on_eof(self):
        jar = Path(os.environ["TEST_JADX_HEADLESS_JAR"]).resolve()
        digest = hashlib.sha256(jar.read_bytes()).hexdigest()
        self.assertIn(f"0.8.1) jar_sha={digest} ", SCRIPT.read_text())
        request = {
            "method": "initialize",
            "jsonrpc": "2.0",
            "id": 1,
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "test", "version": "1"},
            },
        }
        with subprocess.Popen(
            [
                "java",
                "-XX:-UsePerfData",
                f"-Djava.io.tmpdir={self.root}",
                f"-Duser.home={self.root}",
                "-jar",
                jar,
            ],
            cwd=self.root,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env={"HOME": str(self.root), "PATH": os.environ["PATH"]},
        ) as server:
            try:
                server.stdin.write((json.dumps(request) + "\n").encode())
                server.stdin.flush()
                self.assertTrue(select.select([server.stdout], [], [], 15)[0])
                response = json.loads(server.stdout.readline())
                self.assertEqual(response["id"], 1)
                self.assertIn("result", response)
                server.stdin.write(b'{"method":"notifications/initialized","jsonrpc":"2.0"}\n')
                server.stdin.close()
                self.assertEqual(server.wait(timeout=6), 0)
            finally:
                if server.poll() is None:
                    server.kill()

    def test_invalid_jar_not_advertised(self):
        self.install_stubs()
        (self.root / "ready").touch()
        jar = self.opt / "android/jadx-headless-mcp-0.8.1-all.jar"
        jar.parent.mkdir()
        jar.write_bytes(b"invalid")
        self.env.update(REA_JADX_MCP_JAR=str(jar), DOWNLOAD="invalid")
        self.assertIn("SHA-256", self.run_lab().stderr)
        self.assertNotIn("REA_JADX_MCP_JAR", self.config.read_text())
        self.assertNotIn("export REA_JADX_MCP_JAR", self.profile.read_text())
        self.assertEqual(self.events.read_text().splitlines(), ["download", "skipped"])
        self.assertEqual(jar.read_bytes(), b"invalid")


if __name__ == "__main__":
    unittest.main()
