"""Pruebas de extremo a extremo sin GPU, API externa ni datos del usuario."""

import fcntl
import io
import json
import os
import subprocess
import tempfile
import threading
import unittest
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

DEPLOY = Path(__file__).resolve().parents[1]
REPORTS = {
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
}
MANIFEST = "AndroidManifest.xml"
XML = b"""<manifest xmlns:android="http://schemas.android.com/apk/res/android"
 package="com.example.app"><uses-permission android:name="android.permission.INTERNET"/>
 <application><activity android:exported="true" android:name=".MainActivity"/>
 <service android:name=".ExampleService" android:exported="false"/></application></manifest>"""


def package(entries):
    target = io.BytesIO()
    with zipfile.ZipFile(target, "w") as z:
        for name, body in entries.items():
            z.writestr(name, body)
    return target.getvalue()


class OllamaMock(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append((self.path, data))
        code, body = self.server.reply
        self.send_response(code)
        self.end_headers()
        self.wfile.write(body)


class Pipeline(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.lab = self.home / "laboratorio local"
        self.lab.mkdir()
        self.package_path = self.lab / "app.apk"
        self.reports = self.lab / "reports"
        self.env = {
            "PATH": f"{self.home}:/usr/bin:/bin",
            "HOME": str(self.home),
            "REA_LAB": str(self.lab),
            "TMPDIR": tmp.name,
            "OLLAMA_TIMEOUT": "5",
            "OLLAMA_MODEL": "ollama/model:1",
        }
        self.stub("opencode", 'touch "$HOME/invocado"; exit 1')

    def tearDown(self):
        self.assertFalse((self.home / "invocado").exists())

    def stub(self, name, body):
        script = self.home / name
        script.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        script.chmod(0o700)

    def mock_server(self):
        server = HTTPServer(("127.0.0.1", 0), OllamaMock)
        server.calls = []
        self.env["OLLAMA_URL"] = f"http://127.0.0.1:{server.server_port}/api/generate"
        worker = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        self.addCleanup(server.server_close)
        self.addCleanup(worker.join)
        self.addCleanup(server.shutdown)
        return server

    def command(self, *args, success=True):
        result = subprocess.run(
            ["bash", *args],
            cwd=DEPLOY,
            env=self.env,
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        return result.stdout + result.stderr

    def outputs(self):
        return {p.name: p.read_text() for p in self.reports.iterdir() if p.name in REPORTS}

    def inventory(self, mode):
        files = self.outputs()
        self.assertEqual(files.keys(), REPORTS)
        self.assertTrue(all(v.strip() for v in files.values()))
        self.assertIn("Modo: " + mode, files["apk_diag.txt"])
        for value in files.values():
            self.assertNotRegex(value, r"com\.example\.app|MainActivity|NO_PUBLICAR|example\.invalid")
        return files

    def test_large_index_manifest_first_repeat_and_privacy(self):
        entries = {MANIFEST: XML, "classes.dex": b"NO_PUBLICAR https://example.invalid/path"}
        entries.update((f"assets/{n:06d}.bin", b"") for n in range(20000))
        self.package_path.write_bytes(package(entries))
        self.assertIn("direct", self.command("analyze-apk.sh"))
        files = self.inventory("direct")
        self.assertIn("Entradas del índice: 20002", files["apk_diag.txt"])
        self.assertIn("activity: 1", files["components.txt"])
        self.assertIn("Permisos declarados: 1", files["components.txt"])
        self.assertIn('exported="true" explícito: 1', files["exported.txt"])
        self.assertIn("https: 1", files["urls.txt"])
        self.command("analyze-apk.sh", self.package_path)
        self.assertEqual(self.outputs(), files)

    def test_containers_split_metadata_and_all_libraries(self):
        data = package(
            {
                "base/base-master.apk": package({MANIFEST: XML, "classes.dex": b"example"}),
                "other/split.APK": package({"lib/arm64-v8a/libil2cpp.so": b"Unity Engine\0IL2CPP"}),
                "other/part.apk": package(
                    {
                        "assets/global-metadata.dat": b"Unity Engine",
                        "lib/x86/libother.so": "Kotlin Runtime".encode("utf-16le"),
                        "classes2.dex": b"second",
                    }
                ),
            }
        )
        for suffix in ("xapk", "apks"):
            path = self.lab / f"app [1].{suffix}"
            path.write_bytes(data)
            self.env["APK_PATH"] = str(path)
            self.command("analyze-apk.sh")
            files = self.inventory("container")
            for expected in ("APK procesados: 3", "DEX: 2", "IL2CPP: sí", "Metadatos IL2CPP: 1"):
                self.assertIn(expected, files["apk_diag.txt"])
            self.assertIn("Unity: 2", files["il2cpp_strings.txt"])
            self.assertIn("Kotlin: 1", files["native_strings.txt"])
            self.assertIn("Bibliotecas: 2", files["so.txt"])

    def test_partial_and_autodetect(self):
        (self.lab / "a.apk").write_bytes(package({"data": b"unrelated"}))
        (self.lab / "b.apk").write_bytes(b"truncated")
        for name in ("nested/classes2.dex", "lib/arm64-v8a/libother.so"):
            (self.lab / "c.apk").write_bytes(package({name: b"partial"}))
            self.command("analyze-apk.sh")
            files = self.inventory("partial")
            self.assertIn("No determinable", files["components.txt"])

    def test_jadx_optional_success_and_failure(self):
        self.stub(
            "jadx",
            """[[ $2 == --no-src && $3 == -d ]] || exit 1
mkdir "$4/resources"
echo '<manifest><application><service/></application></manifest>' > "$4/resources/AndroidManifest.xml"
""",
        )
        self.package_path.write_bytes(package({MANIFEST: b"AXML"}))
        self.command("analyze-apk.sh")
        self.assertIn("service: 1", self.inventory("direct")["components.txt"])
        self.stub("jadx", "exit 1")
        self.command("analyze-apk.sh")
        files = self.inventory("direct")
        self.assertIn("JADX falló", files["apk_diag.txt"])
        self.assertNotIn("service: 1", files["components.txt"])

    def test_invalid_input_does_not_publish_state(self):
        self.package_path.write_bytes(package({MANIFEST: XML}))
        self.command("analyze-apk.sh")
        (self.reports / "final.md").write_text("anterior")
        for data in (
            b"broken",
            package({"split.apk": b"broken"}),
            package({"../classes.dex": b"bad"}),
            package({"classes.dex": b"original"}).replace(b"original", b"modified"),
        ):
            self.package_path.write_bytes(data)
            self.command("analyze-apk.sh", self.package_path, success=False)
            self.assertFalse((self.reports / ".analyze_state").exists())
            self.assertFalse((self.reports / "final.md").exists())
            self.command("run-agent-report.sh", success=False)
        self.assertFalse((self.home / "classes.dex").exists())

    def test_busy_and_linked_directories(self):
        self.package_path.write_bytes(package({MANIFEST: XML}))
        fd = os.open(self.lab, os.O_DIRECTORY)
        with self.subTest("lock"):
            try:
                fcntl.flock(fd, fcntl.LOCK_EX)
                self.command("analyze-apk.sh", success=False)
                self.command("analiza.sh", success=False)
            finally:
                os.close(fd)
        self.reports.symlink_to(self.home)
        self.command("analyze-apk.sh", success=False)
        self.assertFalse((self.home / "apk_report.md").exists())

    def test_mobile_commands_direct_ollama_and_fallback(self):
        server = self.mock_server()
        self.package_path.write_bytes(package({MANIFEST: XML, "classes.dex": b"NO_PUBLICAR"}))
        self.reports.mkdir()
        (self.reports / "extra.txt").write_text("NO_PUBLICAR")
        noise = "<function=read>ruido</tool_call>\n<tool_call>ruido</tool_call>"
        server.reply = (200, json.dumps({"response": "# Resumen\n" + noise + "DEX: 1"}).encode())
        self.command(
            "-euc",
            """
entry=$PWD/start.sh
source "$entry" --local
first=$PATH
source "$entry" --local
[[ $PATH == "$first" && $PWD == "$REA_LAB" ]]
nexus-analyze && nexus-report
""",
        )
        self.assertEqual(len(server.calls), 1)
        path, data = server.calls[0]
        self.assertEqual(path, "/api/generate")
        self.assertEqual(set(data), {"model", "prompt", "options", "stream"})
        self.assertIs(data["stream"], False)
        self.assertEqual(data["model"], "model:1")
        self.assertNotIn("NO_PUBLICAR", data["prompt"])
        for name in REPORTS:
            self.assertIn(name, data["prompt"])
        final = self.reports / "final.md"
        self.assertEqual(final.read_text().strip(), "# Resumen\n\nDEX: 1")
        self.command("run-agent-report.sh", "--check")
        self.assertEqual(len(server.calls), 1)
        for reply in (
            (200, json.dumps({"response": noise}).encode()),
            (503, b"failure"),
            (200, b"not json"),
            (200, b'{"response":""}'),
        ):
            server.reply = reply
            self.command("run-agent-report.sh")
            result = final.read_text()
            self.assertIn("# Informe de respaldo", result)
            self.assertIn("DEX: 1", result)
            self.assertNotRegex(result, "ruido|function|tool_call|Resumen|failure|NO_PUBLICAR")
        self.assertEqual(len(server.calls), 5)
        self.command("-euc", "source ./start.sh --local && nexus-run app.apk")
        self.assertIn("respaldo", final.read_text())
        self.assertEqual(len(server.calls), 6)

    def test_explicit_zip_and_split_with_only_metadata(self):
        path = self.lab / "app.zip"
        path.write_bytes(
            package(
                {
                    "base.apk": package({"classes.dex": b"partial"}),
                    "split.apk": package({"assets/global-metadata.dat": b"IL2CPP"}),
                }
            )
        )
        self.command("analyze-apk.sh", path)
        files = self.inventory("container")
        self.assertIn("análisis parcial", files["apk_diag.txt"])
        self.assertIn("IL2CPP: 1", files["il2cpp_strings.txt"])

    def test_reanalysis_invalidates_final_and_keeps_unrelated_files(self):
        server = self.mock_server()
        server.reply = (200, b'{"response":"Resumen"}')
        self.package_path.write_bytes(package({MANIFEST: XML}))
        self.command("analiza.sh")
        (self.reports / "extra.txt").write_text("conservar")
        self.package_path.write_bytes(package({"classes.dex": b"partial"}))
        self.command("analyze-apk.sh")
        self.assertFalse((self.reports / "final.md").exists())
        self.assertEqual((self.reports / "extra.txt").read_text(), "conservar")
        self.assertIn("No determinable", self.inventory("partial")["components.txt"])

    def test_no_analysis_when_strings_fails(self):
        self.stub("strings", "exit 1")
        self.package_path.write_bytes(package({"classes.dex": b"partial"}))
        self.command("analiza.sh", self.package_path, success=False)
        self.assertFalse((self.reports / ".analyze_state").exists())
        self.assertFalse((self.reports / "final.md").exists())

    def test_integrity_check_does_not_send_incomplete_or_mixed_evidence(self):
        server = self.mock_server()
        self.package_path.write_bytes(package({MANIFEST: XML}))
        self.command("analyze-apk.sh")
        part = self.reports / "so.txt"
        original = part.read_bytes()
        for change in (b"Bibliotecas: 100", b"", None):
            if change is None:
                part.unlink()
            else:
                part.write_bytes(change)
            self.command("run-agent-report.sh", "--check", success=False)
            self.command("run-agent-report.sh", success=False)
            self.assertFalse((self.reports / "final.md").exists())
        part.write_bytes(original)
        self.assertIn("14 informes", self.command("run-agent-report.sh", "--check"))
        self.assertEqual(server.calls, [])

    def test_index_must_finish_and_match_before_grep(self):
        self.package_path.write_bytes(package({MANIFEST: XML, "classes.dex": b"example"}))
        self.stub("unzip", "echo AndroidManifest.xml")
        self.command("analyze-apk.sh", self.package_path, success=False)
        self.assertFalse((self.reports / ".analyze_state").exists())

    def test_bom_and_numeric_boolean(self):
        xml = XML.decode().replace('"true"', '"1"').encode("utf-16")
        self.package_path.write_bytes(package({MANIFEST: xml}))
        self.command("analyze-apk.sh")
        self.assertIn("explícito: 1", self.inventory("direct")["exported.txt"])

    def test_compare_manifest_counts_and_preserve_primary_on_jadx_failure(self):
        self.stub(
            "aapt2",
            """echo 'E: manifest (line=1)'
echo '  E: application (line=2)'
echo '    E: service (line=3)'""",
        )
        self.package_path.write_bytes(package({MANIFEST: b"AXML"}))
        for component, expected in (("service", "coinciden"), ("activity", "Discrepancia")):
            self.stub(
                "jadx",
                f"""mkdir "$4/resources"
echo '<manifest><application><{component}/></application></manifest>' > "$4/resources/AndroidManifest.xml"
""",
            )
            self.command("analyze-apk.sh")
            files = self.inventory("direct")
            self.assertIn(expected, files["apk_diag.txt"])
            self.assertIn("service: 1", files["components.txt"])
            self.assertIn("activity: 0", files["components.txt"])
        self.stub("jadx", "exit 1")
        self.command("analyze-apk.sh")
        files = self.inventory("direct")
        self.assertIn("JADX falló", files["apk_diag.txt"])
        self.assertIn("service: 1", files["components.txt"])

    def test_invalid_decoder_falls_back_without_publishing_raw_output(self):
        self.stub("aapt2", "echo NO_PUBLICAR; exit 1")
        self.stub("jadx", "echo NO_PUBLICAR; exit 1")
        self.package_path.write_bytes(package({MANIFEST: b"AXML", "classes.dex": b"example"}))
        output = self.command("analyze-apk.sh")
        self.assertNotIn("NO_PUBLICAR", output)
        self.assertIn("No determinable", self.inventory("direct")["components.txt"])

    def test_failed_aapt_install_does_not_publish_or_overwrite(self):
        self.stub("curl", 'printf %s invalid > "${!#}"')
        self.command("install-aapt2.sh", success=False)
        self.assertFalse((self.home / ".local/share/rea-lab/aapt2/aapt2").exists())

    def test_partial_foreign_shell_settings(self):
        self.package_path.write_bytes(package({"classes.dex": b"example"}))
        self.env.update(UNZIP="-l", ZIPINFO="-h", UNZIPOPT="-q", ZIPINFOOPT="-v")
        self.command("analyze-apk.sh")
        self.inventory("partial")

    def test_terminal_helpers_do_not_call_external_provider(self):
        self.command("venice.sh", success=False)
        self.assertIn("Falta VENICE_API_KEY", self.command("venice.sh", "--test", success=False))
        self.command("start.sh", success=False)
        self.command("run-agent-report.sh", "--bad", success=False)

    @unittest.skipUnless(
        os.getenv("TEST_ANDROID_JAR") and os.getenv("TEST_AAPT2"),
        "requiere plataforma Android y AAPT2 para compilar el APK de prueba",
    )
    def test_compiled_manifest_direct_and_split(self):
        aapt = Path(os.environ["TEST_AAPT2"]).resolve()
        (self.home / "aapt2").symlink_to(aapt)
        source = self.home / MANIFEST
        source.write_bytes(XML)
        subprocess.run(
            [
                aapt,
                "link",
                "-I",
                os.environ["TEST_ANDROID_JAR"],
                "--manifest",
                source,
                "-o",
                self.package_path,
            ],
            cwd=self.home,
            env=self.env,
            capture_output=True,
            check=True,
            timeout=20,
        )
        with zipfile.ZipFile(self.package_path) as z:
            self.assertFalse(z.read(MANIFEST).startswith(b"<"))
        container = self.lab / "app.apks"
        container.write_bytes(
            package(
                {
                    "base.apk": self.package_path.read_bytes(),
                    "split.apk": package({"classes.dex": b"example"}),
                }
            )
        )
        for mode, path in (("direct", self.package_path), ("container", container)):
            self.command("analyze-apk.sh", path)
            files = self.inventory(mode)
            self.assertIn("AAPT2: 1", files["apk_diag.txt"])
            self.assertIn("Permisos declarados: 1", files["components.txt"])
            self.assertIn("activity: 1", files["components.txt"])
            self.assertIn("service: 1", files["components.txt"])
            self.assertIn("explícito: 1", files["exported.txt"])
            self.command("run-agent-report.sh", "--check")

    def test_bootstrap_error_does_not_claim_ready(self):
        self.env["SKIP_OLLAMA"] = "invalid"
        result = self.command("-c", "source ./start.sh", success=False)
        self.assertNotIn("Listo", result)


if __name__ == "__main__":
    unittest.main()
