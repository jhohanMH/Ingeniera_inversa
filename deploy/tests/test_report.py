"""Casos de limpieza, publicación y privacidad del generador con HTTP local."""

import http.client
import importlib.util
import io
import json
import os
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest.mock import Mock, patch

SPEC = importlib.util.spec_from_file_location(
    "report", Path(__file__).resolve().parents[1] / "generate-report.py"
)
report = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(report)

import lab_reports as store


class CleanTest(unittest.TestCase):
    def test_malformed_or_nested_markup(self):
        for block in (
            "<tool_call>ruido\n<function=read>ruido</function></tool_call>",
            "<function=read>ruido</tool_call>",
            "<TOOL_CALL id='x'>ruido</TOOL_CALL>",
            "&lt;function=read&gt;ruido&lt;/function&gt;",
            "<|tool_call|>ruido</|tool_call|>",
            "<think>ruido</think>",
            "<|tool_call_start|>ruido<|tool_call_end|>",
            "<｜tool▁calls▁begin｜>ruido<｜tool▁calls▁end｜>",
            "<function_calls><x:invoke>ruido</x:invoke></function_calls>",
            "＜tool-use＞ruido＜/tool-use＞",
            "<to\u200bol_\u202ecall>ruido</tool_call>",
            r"\u003cfunction=read\u003eruido\x3c\/function\x3e",
            r"\<tool\_call\>ruido\<\/tool\_call\>",
            "&amp;amp;lt;tool_call&amp;amp;gt;ruido&lt;/tool_call&gt;",
            "\x1b]0;ruido\x07\x9b38;5;40m\x1b]8;;ruido\x1b\\",
            "\033[1;31m<function>x</function>\033[0m<|im_end|>",
        ):
            with self.subTest(block=block):
                self.assertEqual(report.clean(f"abc{block}xyz"), "abcxyz")

    def test_ambiguous_responses_are_discarded(self):
        for block in (
            "<tag>ruido</tag>",
            "<tool_call>ruido</parameter>ruido</tool_call>",
            "<|python_tag|>ruido",
            '[TOOL_CALLS] [{"name":"ruido"}]',
            '{"arguments":"ruido"}',
            "&amp;amp;amp;amp;lt;tool_call&gt;ruido",
        ):
            with self.subTest(block=block):
                self.assertEqual(report.clean(block), "")

    def test_truncated_or_empty_markup(self):
        self.assertEqual(report.clean("abc\n<function=read>ruido"), "abc")
        self.assertEqual(report.clean("abc\n<tool_call"), "abc")
        self.assertEqual(report.clean("\x60\x60\x60xml\n<tool_call/>\n\x60\x60\x60"), "")
        self.assertEqual(report.clean("```\n<tool_call>ruido</tool_call>\n```"), "")


class ResponseTest(unittest.TestCase):
    def test_reject_unexpected_values(self):
        for sample in (
            "Contraseña: [omitido]",
            "Bearer [omitido]",
            "api_key = [omitido]",
            "X" * 36,
            "app.\ud800",
            "https://example.invalid",
            "example.invalid",
            "com.example.app" + ".test",
            "copia-" + "app.apk",
            "sk-" + "X" * 12,
        ):
            with self.assertRaises(ValueError):
                report.validate_summary(sample, "")

    def test_allow_current_digest_generic_names_and_references(self):
        digest = "a" * 64
        context = f"SHA-256: {digest}\n"
        report.validate_summary(
            f"app.apk com.example.app reports/apk_report.md classes2.dex {digest}", context
        )
        with self.assertRaises(ValueError):
            report.validate_summary("b" * 64, context)


class HttpTest(unittest.TestCase):
    @staticmethod
    def response(body, headers=b""):
        sock = Mock()
        sock.makefile.return_value = io.BytesIO(b"HTTP/1.1 200 OK\r\n" + headers + b"\r\n" + body)
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            return report.read_response(response)

    def test_message_framing(self):
        body = b'{"response":"Resumen","done":true,"done_reason":"stop"}'
        length = f"Content-Length: {len(body)}\r\n".encode()
        chunked = b"Transfer-Encoding: chunked\r\n"
        chunk = f"{len(body):x}\r\n".encode() + body + b"\r\n"
        self.assertEqual(self.response(body, length), "Resumen")
        self.assertEqual(self.response(chunk + b"0\r\n\r\n", chunked), "Resumen")
        for header in (
            length + length,
            chunked + length,
            chunked + chunked,
            b"Content-Length: 999\r\n",
            b"Content-Length: 1048577\r\n",
            b"Content-Length: -1\r\n",
        ):
            with self.assertRaises(ValueError):
                self.response(body, header)
        with self.assertRaises(http.client.IncompleteRead):
            self.response(chunk, chunked)

    def test_incomplete_or_ambiguous_state(self):
        for state in (
            {"done": False},
            {"done": "false"},
            {"done_reason": "length"},
            {"done_reason": "load"},
            {"tool_calls": ["omitir"]},
            {"error": True},
        ):
            body = json.dumps({"response": "Resumen", **state}).encode()
            with self.assertRaises(ValueError):
                self.response(body)

    def test_slow_response_cannot_renew_total_deadline(self):
        class Drip(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                self.send_response(200)
                self.end_headers()
                try:
                    for _ in range(150):
                        self.wfile.write(b" ")
                        time.sleep(0.02)
                    self.wfile.write(b'{"response":"Resumen"}')
                except ConnectionError:
                    pass

        with HTTPServer(("127.0.0.1", 0), Drip) as server:
            server.timeout = 2
            worker = threading.Thread(target=server.handle_request, daemon=True)
            worker.start()
            url = f"http://127.0.0.1:{server.server_port}/api/generate"
            env = {"OLLAMA_TIMEOUT": "0.25", "OLLAMA_URL": url}
            with patch.dict(os.environ, env, clear=True):
                start = time.monotonic()
                with self.assertRaises((OSError, ValueError)):
                    report.call_ollama("Inventario")
                self.assertLess(time.monotonic() - start, 2)
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())


class ReportTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.lab = Path(tmp.name)
        env = patch.dict(os.environ, {"REA_LAB": tmp.name}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        self.reports = self.lab / "reports"
        self.reports.mkdir()
        self.marker = self.reports / ".analyze_state"
        self.main = self.reports / "apk_report.md"
        self.inputs = dict.fromkeys(report.REPORTS, "evidencia")
        self.inputs["apk_report.md"] = "## Inventario\nDEX 1"
        self.inputs["so.txt"] = "incluido"
        store.publish_inventory(self.reports, self.inputs)
        self.final = self.reports / "final.md"

    def test_named_inputs_only(self):
        (self.reports / "extra.txt").write_text("ajeno")
        self.final.write_text("anterior")
        _, context = report.evidence(self.reports)
        self.assertIn("incluido", context)
        self.assertNotIn("anterior", context)
        self.assertNotIn("ajeno", context)

    def test_require_current_analysis(self):
        self.marker.write_text("antiguo")
        with self.assertRaises(ValueError):
            report.evidence(self.reports)

    def test_modified_input_never_reaches_ollama(self):
        (self.reports / "so.txt").write_text("Bearer [omitido]")
        with patch.object(report, "call_ollama") as call:
            with self.assertRaises(ValueError):
                report.generate(self.reports)
            call.assert_not_called()
        self.assertFalse(self.final.exists())

    def test_reject_links(self):
        other = self.reports / "so.txt"
        other.unlink()
        other.symlink_to(self.main)
        with self.assertRaises(OSError):
            report.evidence(self.reports)
        other.unlink()
        os.link(self.main, other)
        with self.assertRaises(ValueError):
            report.evidence(self.reports)

    def test_directory_lock(self):
        with report.locked_reports(), self.assertRaises(BlockingIOError), report.locked_reports():
            self.fail("bloqueo ignorado")

    def test_offline_replaces_previous_report_without_contacting_remote(self):
        os.environ["OLLAMA_URL"] = "http://example.invalid/api/generate"
        self.final.write_text("anterior")
        self.inputs["apk_report.md"] = "## Inventario\n<tool_call>ruido</tool_call>\nDEX 2"
        store.publish_inventory(self.reports, self.inputs)
        with patch.object(report.http.client, "HTTPConnection") as connect:
            report.generate(self.reports)
            connect.assert_not_called()
        result = self.final.read_text()
        self.assertIn("respaldo", result)
        self.assertIn("DEX 2", result)
        self.assertNotRegex(result, "anterior|ruido|tool_call")
        self.assertEqual(self.final.stat().st_mode & 0o777, 0o600)

    def test_publish_failure_keeps_prior_file_intact(self):
        self.final.write_text("original")
        before = set(self.reports.iterdir())
        with patch.object(os, "replace", side_effect=OSError), self.assertRaises(OSError):
            report.publish(self.final, "cambio")
        self.assertEqual(self.final.read_text(), "original")
        self.assertEqual(set(self.reports.iterdir()), before)


if __name__ == "__main__":
    unittest.main()
