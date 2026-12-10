"""Tests for the allowlist scripts. Standard library only.

Run from the guide folder:  python -m unittest discover -s tests -v
"""

from __future__ import annotations

import io
import json
import sys
import tempfile
import tomllib
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "scripts"))

import check_allowlist as chk  # noqa: E402
import registry_to_configmap as gen  # noqa: E402

EXAMPLE_REGISTRY = HERE.parent / "examples" / "registry.example.toml"
EXAMPLE_CONFIGMAP = HERE.parent / "examples" / "n8n-node-allowlist.configmap.yaml"
PKG = "n8n-nodes-example"


def registry(*nodes: dict) -> dict:
    return {"node": list(nodes)}


def node(type_: str, status: str = "approved", kind: str = "node") -> dict:
    return {"type": type_, "status": status, "component_kind": kind}


def run(func, argv):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = func(argv)
    return code, out.getvalue(), err.getvalue()


class BuildAllowlistTests(unittest.TestCase):
    def test_keeps_only_approved_and_sorts(self):
        result = gen.build_allowlist(
            registry(node("n8n-nodes-base.set"), node("n8n-nodes-base.if"),
                     node("n8n-nodes-base.github", status="pending")), PKG)
        self.assertEqual(result.include, ["n8n-nodes-base.if", "n8n-nodes-base.set"])
        self.assertEqual(result.skipped, ["n8n-nodes-base.github (status=pending)"])

    def test_replaces_custom_prefix(self):
        result = gen.build_allowlist(registry(node("CUSTOM.ticketReader", kind="node (custom)")), PKG)
        self.assertEqual(result.include, ["n8n-nodes-example.ticketReader"])

    def test_scoped_package_is_valid(self):
        result = gen.build_allowlist(registry(node("@n8n/n8n-nodes-langchain.agent")), PKG)
        self.assertEqual(result.include, ["@n8n/n8n-nodes-langchain.agent"])

    def test_rejects_display_names_and_typos(self):
        for bad in ("If", "n8n-nodes-base", "n8n-nodes-base.If Node", "n8n nodes.if", "x.1abc"):
            with self.subTest(bad=bad), self.assertRaises(gen.AllowlistError):
                gen.build_allowlist(registry(node(bad)), PKG)

    def test_rejects_empty_list_because_n8n_would_load_everything(self):
        with self.assertRaisesRegex(gen.AllowlistError, "EVERY node"):
            gen.build_allowlist(registry(node("n8n-nodes-base.if", status="pending")), PKG)

    def test_rejects_node_blocked_by_exclude(self):
        with self.assertRaisesRegex(gen.AllowlistError, "executeCommand"):
            gen.build_allowlist(registry(node("n8n-nodes-base.executeCommand")), PKG)

    def test_duplicates_are_warned_once(self):
        result = gen.build_allowlist(registry(node("n8n-nodes-base.if"), node("n8n-nodes-base.if")), PKG)
        self.assertEqual(result.include, ["n8n-nodes-base.if"])
        self.assertEqual(len(result.warnings), 1)

    def test_invalid_custom_package(self):
        with self.assertRaises(gen.AllowlistError):
            gen.build_allowlist(registry(node("n8n-nodes-base.if")), "Bad Package")


class RenderAndParseTests(unittest.TestCase):
    def test_round_trip_and_valid_json(self):
        allow = gen.build_allowlist(registry(node("n8n-nodes-base.if"), node("CUSTOM.x")), PKG)
        text = gen.render_configmap(allow, "n8n-node-allowlist", "registry@abc", "0" * 64)
        parsed = gen.parse_configmap_lists(text)
        self.assertEqual(parsed["NODES_INCLUDE"], ["n8n-nodes-base.if", "n8n-nodes-example.x"])
        self.assertEqual(parsed["NODES_EXCLUDE"], gen.DEFAULT_EXCLUDE)

    def test_deterministic(self):
        allow = gen.build_allowlist(registry(node("n8n-nodes-base.if")), PKG)
        a = gen.render_configmap(allow, "n8n-node-allowlist", "r", "h")
        b = gen.render_configmap(allow, "n8n-node-allowlist", "r", "h")
        self.assertEqual(a, b)

    def test_parse_one_line_form(self):
        text = "data:\n  NODES_INCLUDE: '[\"n8n-nodes-base.if\"]'\n"
        self.assertEqual(gen.parse_configmap_lists(text)["NODES_INCLUDE"], ["n8n-nodes-base.if"])

    def test_parse_rejects_what_n8n_would_ignore(self):
        for value in ("n8n-nodes-base.if,n8n-nodes-base.set", "'{\"a\": 1}'", "'[1, 2]'"):
            with self.subTest(value=value), self.assertRaises(gen.AllowlistError):
                gen.parse_configmap_lists(f"data:\n  NODES_INCLUDE: {value}\n")

    def test_invalid_names(self):
        allow = gen.build_allowlist(registry(node("n8n-nodes-base.if")), PKG)
        with self.assertRaises(gen.AllowlistError):
            gen.render_configmap(allow, "Bad_Name", "r", "h")


class GuardTests(unittest.TestCase):
    def test_compare(self):
        self.assertEqual(gen.compare(["a", "b"], ["b", "c"]), (["c"], ["a"]))

    def test_guard_blocks_large_removal(self):
        with self.assertRaisesRegex(gen.AllowlistError, "--allow-removals"):
            gen.guard_removals(["a", "b", "c"], max_removed=2, allow=False)
        gen.guard_removals(["a", "b", "c"], max_removed=2, allow=True)
        gen.guard_removals(["a"], max_removed=2, allow=False)


class CliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.reg = self.tmp / "registry.toml"
        self.out = self.tmp / "k8s" / "allowlist.yaml"

    def write_registry(self, types):
        body = "".join(f'[[node]]\ntype = "{t}"\nstatus = "approved"\n\n' for t in types)
        self.reg.write_text(body, encoding="utf-8")

    def gen(self, *extra):
        return run(gen.main, [str(self.reg), "--custom-package", PKG, "--source-ref", "r@1",
                              "--output", str(self.out), *extra])

    def test_write_then_check(self):
        self.write_registry(["n8n-nodes-base.if"])
        self.assertEqual(self.gen()[0], 0)
        self.assertEqual(self.gen("--check")[0], 0)
        self.write_registry(["n8n-nodes-base.if", "n8n-nodes-base.set"])
        code, _, err = self.gen("--check")
        self.assertEqual(code, 1)
        self.assertIn("OUT OF DATE", err)

    def test_registry_change_without_node_change_is_no_change(self):
        self.write_registry(["n8n-nodes-base.if"])
        self.gen()
        before = self.out.read_text(encoding="utf-8")
        self.reg.write_text(self.reg.read_text(encoding="utf-8") + "\n# policy edit\n", encoding="utf-8")
        code, _, err = run(gen.main, [str(self.reg), "--custom-package", PKG, "--source-ref", "r@2",
                                      "--output", str(self.out)])
        self.assertEqual(code, 0)
        self.assertIn("no change", err)
        self.assertEqual(self.out.read_text(encoding="utf-8"), before)
        self.assertEqual(self.gen("--check")[0], 0)

    def test_check_does_not_write(self):
        self.write_registry(["n8n-nodes-base.if"])
        self.assertEqual(self.gen("--check")[0], 1)
        self.assertFalse(self.out.exists())

    def test_removal_guard_on_cli(self):
        self.write_registry([f"n8n-nodes-base.n{i}" for i in range(10)])
        self.assertEqual(self.gen()[0], 0)
        before = self.out.read_text(encoding="utf-8")
        self.write_registry(["n8n-nodes-base.n0"])
        code, _, err = self.gen()
        self.assertEqual(code, 1)
        self.assertIn("would be removed", err)
        self.assertEqual(self.out.read_text(encoding="utf-8"), before)
        self.assertEqual(self.gen("--allow-removals")[0], 0)

    def test_broken_toml(self):
        self.reg.write_text("[[node]\ntype=", encoding="utf-8")
        self.assertEqual(self.gen()[0], 1)

    def test_lf_line_endings(self):
        self.write_registry(["n8n-nodes-base.if"])
        self.gen()
        self.assertNotIn(b"\r\n", self.out.read_bytes())


class ExampleTests(unittest.TestCase):
    def test_example_configmap_is_up_to_date(self):
        code, _, err = run(gen.main, [
            str(EXAMPLE_REGISTRY), "--custom-package", PKG, "--source-ref", "registry@example",
            "--output", str(EXAMPLE_CONFIGMAP), "--check"])
        self.assertEqual(code, 0, err)

    def test_example_registry_parses(self):
        tomllib.loads(EXAMPLE_REGISTRY.read_text(encoding="utf-8"))


class CheckAllowlistTests(unittest.TestCase):
    INCLUDE = {"n8n-nodes-base.if", "@n8n/n8n-nodes-langchain.agent", "n8n-nodes-example.x"}
    EXCLUDE = set(gen.DEFAULT_EXCLUDE)

    def test_loaded_matches(self):
        catalogue = [{"name": t} for t in self.INCLUDE] + [{"name": "n8n-nodes-example.xTool"}]
        self.assertEqual(chk.check_loaded(catalogue, self.INCLUDE, self.EXCLUDE), [])

    def test_loaded_reports_missing_and_unfiltered(self):
        catalogue = [{"name": "n8n-nodes-base.if"}, {"name": "n8n-nodes-base.ssh"}]
        findings = chk.check_loaded(catalogue, self.INCLUDE, self.EXCLUDE)
        self.assertTrue(any("not loaded" in f and "agent" in f for f in findings))
        self.assertTrue(any("filter not applied" in f and "ssh" in f for f in findings))

    def test_workflows(self):
        wfs = [
            {"id": "1", "name": "ok", "nodes": [{"type": "n8n-nodes-base.if"}]},
            {"id": "2", "name": "bad", "active": True,
             "nodes": [{"type": "n8n-nodes-base.if"}, {"type": "n8n-nodes-base.ssh"}]},
        ]
        findings = chk.check_workflows(wfs, self.INCLUDE, self.EXCLUDE)
        self.assertEqual(len(findings), 1)
        self.assertIn("'bad' (active) uses: n8n-nodes-base.ssh", findings[0])

    def test_cli(self):
        tmp = Path(tempfile.mkdtemp())
        nodes = tmp / "nodes.json"
        nodes.write_text(json.dumps([{"name": "n8n-nodes-base.if"}]), encoding="utf-8")
        wf_dir = tmp / "wf"
        wf_dir.mkdir()
        (wf_dir / "a.json").write_text(json.dumps(
            {"id": "a", "name": "A", "nodes": [{"type": "n8n-nodes-base.if"}]}), encoding="utf-8")
        code, out, _ = run(chk.main, ["--configmap", str(EXAMPLE_CONFIGMAP),
                                      "--nodes-json", str(nodes), "--workflows", str(wf_dir)])
        self.assertEqual(code, 1)  # the example lists more nodes than this catalogue
        self.assertIn("not loaded", out)
        code, out, _ = run(chk.main, ["--configmap", str(EXAMPLE_CONFIGMAP), "--workflows", str(wf_dir)])
        self.assertEqual(code, 0, out)


if __name__ == "__main__":
    unittest.main()
