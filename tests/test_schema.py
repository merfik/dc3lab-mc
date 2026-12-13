#!/usr/bin/env python3
"""Schema and fixture consistency tests for DC3 Console.

The lab host is not required. The test suite validates the JSON Schema subset
used by schema/snapshot.schema.json without third-party packages.
"""

from __future__ import annotations

import json
import re
import unittest
from datetime import datetime
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = ROOT / "schema" / "snapshot.schema.json"
FIXTURE_DIR = ROOT / "fixtures"
FIXTURES = sorted(FIXTURE_DIR.glob("*.json"))
SECRET_PATTERNS = (
    "BMC_PASS",
    "BMC_USER",
    "BEGIN OPENSSH",
    "PRIVATE KEY",
    "config.local.sh",
    ".state/seeds",
)


def json_type(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, int):
        return "integer"
    if isinstance(value, float):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def resolve_ref(root: dict[str, Any], ref: str) -> dict[str, Any]:
    if not ref.startswith("#/"):
        raise ValueError(f"unsupported $ref: {ref}")
    target: Any = root
    for part in ref[2:].split("/"):
        target = target[part]
    if not isinstance(target, dict):
        raise ValueError(f"$ref does not resolve to an object: {ref}")
    return target


def validate(instance: Any, schema: dict[str, Any], root: dict[str, Any], path: str = "$") -> list[str]:
    errors: list[str] = []

    if "$ref" in schema:
        return validate(instance, resolve_ref(root, schema["$ref"]), root, path)

    expected = schema.get("type")
    if expected is not None:
        allowed = expected if isinstance(expected, list) else [expected]
        actual = json_type(instance)
        if actual not in allowed and not (actual == "integer" and "number" in allowed):
            errors.append(f"{path}: expected type {allowed}, got {actual}")
            return errors

    if "const" in schema and instance != schema["const"]:
        errors.append(f"{path}: expected const {schema['const']!r}, got {instance!r}")

    if "enum" in schema and instance not in schema["enum"]:
        errors.append(f"{path}: {instance!r} not in enum {schema['enum']!r}")

    if isinstance(instance, dict):
        required = schema.get("required", [])
        for key in required:
            if key not in instance:
                errors.append(f"{path}: missing required property {key!r}")
        properties = schema.get("properties", {})
        for key, value in instance.items():
            if key in properties:
                errors.extend(validate(value, properties[key], root, f"{path}.{key}"))
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}: unexpected property {key!r}")
            elif isinstance(schema.get("additionalProperties"), dict):
                errors.extend(validate(value, schema["additionalProperties"], root, f"{path}.{key}"))

    if isinstance(instance, list):
        if "minItems" in schema and len(instance) < schema["minItems"]:
            errors.append(f"{path}: expected at least {schema['minItems']} items")
        if "maxItems" in schema and len(instance) > schema["maxItems"]:
            errors.append(f"{path}: expected at most {schema['maxItems']} items")
        item_schema = schema.get("items")
        if isinstance(item_schema, dict):
            for index, item in enumerate(instance):
                errors.extend(validate(item, item_schema, root, f"{path}[{index}]"))

    if isinstance(instance, str):
        if "minLength" in schema and len(instance) < schema["minLength"]:
            errors.append(f"{path}: shorter than minLength {schema['minLength']}")
        if schema.get("format") == "date-time":
            try:
                datetime.fromisoformat(instance.replace("Z", "+00:00"))
            except ValueError:
                errors.append(f"{path}: not an ISO date-time: {instance!r}")

    if isinstance(instance, (int, float)) and not isinstance(instance, bool):
        if "minimum" in schema and instance < schema["minimum"]:
            errors.append(f"{path}: below minimum {schema['minimum']}")
        if "maximum" in schema and instance > schema["maximum"]:
            errors.append(f"{path}: above maximum {schema['maximum']}")

    return errors


def load_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


class SchemaTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.schema = load_json(SCHEMA_PATH)
        cls.fixtures = {path.name: load_json(path) for path in FIXTURES}

    def test_schema_is_valid_json(self) -> None:
        self.assertEqual(self.schema.get("$schema"), "https://json-schema.org/draft/2020-12/schema")
        self.assertEqual(self.schema.get("type"), "object")
        self.assertIn("$defs", self.schema)

    def test_every_fixture_matches_schema(self) -> None:
        self.assertTrue(self.fixtures, "no fixtures found")
        for name, fixture in self.fixtures.items():
            with self.subTest(fixture=name):
                errors = validate(fixture, self.schema, self.schema)
                self.assertEqual(errors, [], f"{name}: {errors}")

    def test_fixtures_are_read_only_and_mock(self) -> None:
        for name, fixture in self.fixtures.items():
            with self.subTest(fixture=name):
                self.assertTrue(fixture["read_only"])
                self.assertEqual(fixture["schema_version"], "1.0")
                self.assertTrue(fixture["lab"]["mock"])

    def test_fixtures_contain_no_secret_patterns(self) -> None:
        for name, fixture in self.fixtures.items():
            text = json.dumps(fixture)
            for pattern in SECRET_PATTERNS:
                with self.subTest(fixture=name, pattern=pattern):
                    self.assertNotIn(pattern, text)

    def test_fixture_relationships_are_consistent(self) -> None:
        for name, fixture in self.fixtures.items():
            with self.subTest(fixture=name):
                node_ids = [node["id"] for node in fixture["nodes"]]
                self.assertEqual(len(node_ids), len(set(node_ids)), "duplicate node id")
                network_names = {network["name"] for network in fixture["networks"]}
                self.assertEqual(len(network_names), len(fixture["networks"]), "duplicate network name")
                for link in fixture["links"]:
                    self.assertIn(link["source"], node_ids)
                    self.assertIn(link["network"], network_names)
                for node in fixture["nodes"]:
                    self.assertEqual(node["oob_ip"], next(
                        (entry["ip"] for entry in node["networks"] if entry["name"] == "oob"),
                        None,
                    ))
                    for entry in node["networks"]:
                        self.assertIn(entry["name"], network_names)

    def test_fixture_summaries_match_nodes(self) -> None:
        for name, fixture in self.fixtures.items():
            with self.subTest(fixture=name):
                summary = fixture["summary"]
                running = sum(1 for node in fixture["nodes"] if node["state"] == "running")
                stopped = sum(1 for node in fixture["nodes"] if node["state"] in ("stopped", "undefined"))
                active_faults = sum(1 for fault in fixture["faults"] if fault["active"])
                self.assertEqual(summary["nodes_total"], len(fixture["nodes"]))
                self.assertEqual(summary["nodes_running"], running)
                self.assertEqual(summary["nodes_stopped"], stopped)
                self.assertEqual(summary["faults_active"], active_faults)
                self.assertEqual(summary["partial"], bool(fixture["errors"]))

    def test_rejects_wrong_schema_version(self) -> None:
        fixture = json.loads(json.dumps(self.fixtures["all-running.json"]))
        fixture["schema_version"] = "2.0"
        self.assertTrue(validate(fixture, self.schema, self.schema))

    def test_rejects_missing_nodes(self) -> None:
        fixture = json.loads(json.dumps(self.fixtures["all-running.json"]))
        del fixture["nodes"]
        errors = validate(fixture, self.schema, self.schema)
        self.assertTrue(any("nodes" in error for error in errors), errors)

    def test_rejects_unknown_property(self) -> None:
        fixture = json.loads(json.dumps(self.fixtures["all-running.json"]))
        fixture["unexpected"] = True
        errors = validate(fixture, self.schema, self.schema)
        self.assertTrue(any("unexpected" in error for error in errors), errors)

    def test_secret_scanner_catches_known_marker(self) -> None:
        text = "demo BMC_PASS value"
        hits = [pattern for pattern in SECRET_PATTERNS if re.search(re.escape(pattern), text)]
        self.assertEqual(hits, ["BMC_PASS"])


if __name__ == "__main__":
    unittest.main()
