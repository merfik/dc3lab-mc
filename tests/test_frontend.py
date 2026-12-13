#!/usr/bin/env python3
"""Static guardrails for the no-build DC3 Console frontend."""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PUBLIC = ROOT / "public"
FORBIDDEN_JS = (
    "innerHTML",
    "outerHTML",
    "insertAdjacentHTML",
    "document.write",
    "eval(",
    "new Function",
)
FORBIDDEN_FRAMEWORKS = re.compile(r"\b(react|vue|angular|svelte|jquery|bootstrap|tailwind|fuxa)\b", re.IGNORECASE)
LAB_LITERALS = re.compile(
    r"(10\.255\.0\.|br-dc3-|tier3-dc|srv-main-|srv-standby-|bms-node-|mmr-[ab]|fw-[ab]|spine-[ab]|leaf-[ab]|dc3_lab|vbmc)"
)
SECRET_PATTERNS = ("BMC_PASS", "BMC_USER", "BEGIN OPENSSH", "PRIVATE KEY")


class FrontendStaticTests(unittest.TestCase):
    def setUp(self) -> None:
        self.html = (PUBLIC / "index.html").read_text(encoding="utf-8")
        self.js_files = sorted((PUBLIC / "js").glob("*.js"))
        self.css_files = sorted((PUBLIC / "css").glob("*.css"))

    def test_required_files_exist(self) -> None:
        for relative in (
            "index.html",
            "css/styles.css",
            "js/app.js",
            "js/api.js",
            "js/format.js",
            "js/render.js",
            "js/topology.js",
        ):
            with self.subTest(relative=relative):
                self.assertTrue((PUBLIC / relative).is_file(), relative)
        for relative in ("server/dc3_ui.py", "schema/snapshot.schema.json", "run.sh", "README.md"):
            with self.subTest(relative=relative):
                self.assertTrue((ROOT / relative).is_file(), relative)

    def test_no_framework_or_build_artifacts(self) -> None:
        self.assertFalse((ROOT / "package.json").exists())
        self.assertFalse((ROOT / "node_modules").exists())
        self.assertFalse((ROOT / "dist").exists())
        text = "\n".join([self.html, *[path.read_text(encoding="utf-8") for path in self.js_files]])
        self.assertIsNone(FORBIDDEN_FRAMEWORKS.search(text))

    def test_no_dom_html_sinks(self) -> None:
        for path in self.js_files:
            text = path.read_text(encoding="utf-8")
            for marker in FORBIDDEN_JS:
                with self.subTest(file=path.name, marker=marker):
                    self.assertNotIn(marker, text)
        self.assertNotIn("innerHTML", self.html)

    def test_no_hardcoded_lab_values_in_public_assets(self) -> None:
        for path in [PUBLIC / "index.html", *self.js_files, *self.css_files]:
            text = path.read_text(encoding="utf-8")
            with self.subTest(file=path.name):
                self.assertIsNone(LAB_LITERALS.search(text), LAB_LITERALS.search(text))

    def test_no_secrets_or_external_urls(self) -> None:
        for path in [PUBLIC / "index.html", *self.js_files, *self.css_files]:
            text = path.read_text(encoding="utf-8")
            # The SVG namespace is an identifier, not a network request.
            checked = text.replace("http://www.w3.org/2000/svg", "")
            for pattern in SECRET_PATTERNS:
                with self.subTest(file=path.name, pattern=pattern):
                    self.assertNotIn(pattern, text)
            with self.subTest(file=path.name, pattern="external URL"):
                self.assertNotRegex(checked, r"https?://")

    def test_imports_resolve(self) -> None:
        for path in self.js_files:
            text = path.read_text(encoding="utf-8")
            for specifier in re.findall(r'from\s+"(\./[^"]+\.js)"', text):
                with self.subTest(file=path.name, specifier=specifier):
                    self.assertTrue((path.parent / specifier).is_file())

    def test_index_references_local_assets_only(self) -> None:
        self.assertIn('href="/css/styles.css"', self.html)
        self.assertIn('src="/js/app.js"', self.html)
        self.assertNotRegex(self.html, r"<script(?![^>]*\bsrc=)[^>]*>")
        self.assertNotRegex(self.html, r"\bon[a-z]+\s*=")

    def test_run_script_standards(self) -> None:
        text = (ROOT / "run.sh").read_text(encoding="utf-8")
        self.assertTrue(text.startswith("#!/usr/bin/env bash\n"))
        self.assertIn("set -euo pipefail", text)
        self.assertIn('${BASH_SOURCE[0]}', text)
        self.assertNotIn("/opt/qemu", text)
        self.assertTrue((ROOT / "run.sh").stat().st_mode & 0o111)

    def test_server_is_read_only_by_construction(self) -> None:
        server_text = (ROOT / "server" / "dc3_ui.py").read_text(encoding="utf-8")
        collector_text = (ROOT / "server" / "lab_status.py").read_text(encoding="utf-8")
        self.assertNotIn("shell=True", server_text)
        self.assertNotIn("os.system", server_text)
        self.assertIn('"status-json"', collector_text)
        self.assertIn("def do_POST", server_text)
        self.assertIn("METHOD_NOT_ALLOWED", server_text)
        for method in ("do_PUT", "do_PATCH", "do_DELETE"):
            self.assertIn(method, server_text)

    def test_schema_is_valid_json(self) -> None:
        schema = json.loads((ROOT / "schema" / "snapshot.schema.json").read_text(encoding="utf-8"))
        self.assertEqual(schema["title"], "DC3 Console snapshot")
        self.assertEqual(schema["properties"]["schema_version"]["const"], "1.0")
        self.assertTrue(schema["properties"]["read_only"]["const"])

    def test_docs_and_fixtures_exist(self) -> None:
        for relative in (
            "docs/api.md",
            "docs/fixtures.md",
            "docs/testing.md",
            "docs/patch.md",
            "patches/README.md",
            "patches/0001-project-status-json.patch",
        ):
            with self.subTest(relative=relative):
                self.assertTrue((ROOT / relative).is_file(), relative)
        for name in ("all-running.json", "partial.json", "faults.json", "power-loss.json", "empty.json"):
            with self.subTest(name=name):
                self.assertTrue((ROOT / "fixtures" / name).is_file(), name)


if __name__ == "__main__":
    unittest.main()
