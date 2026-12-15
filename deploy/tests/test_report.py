"""Casos de limpieza, publicación y privacidad del generador (sin red)."""

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "report", Path(__file__).resolve().parents[1] / "generate-report.py"
)
report = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(report)


class CleanTest(unittest.TestCase):
    def test_malformed_or_nested_markup(self):
        for block in (
            "<tool_call>ruido\n<function=read>ruido</function></tool_call>",
            "<function=read>ruido</tool_call>",
            "<TOOL_CALL id='x'>ruido</TOOL_CALL>",
            "&lt;function=read&gt;ruido&lt;/function&gt;",
            "<|tool_call|>ruido</|tool_call|>",
            "<think>ruido</think>",
            "\033[1;31m<function>x</function>\033[0m<|im_end|>",
        ):
            with self.subTest(block=block):
                self.assertEqual(report.clean(f"abc{block}xyz"), "abcxyz")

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
        self.marker.write_text("REA_INVENTORY_V1\n")
        self.main = self.reports / "apk_report.md"
        self.main.write_text("## Inventario\nDEX 1\n")
        self.final = self.reports / "final.md"

    def test_named_inputs_only(self):
        (self.reports / "extra.txt").write_text("ajeno")
        (self.reports / "so.txt").write_text("incluido")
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
        self.main.write_text("## Inventario\n<tool_call>ruido</tool_call>\nDEX 2")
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
