#!/usr/bin/env python3
"""Check an n8n node allowlist against a running instance and its workflows.

Two independent checks; give one or both:

``--nodes-json``
    The node catalogue the instance loaded (``/types/nodes.json``; open it in
    the browser while logged in and save it). Reports allowlist entries that did
    not load (misspelt name, missing package) and loaded nodes that are not in
    the allowlist (the filter did not apply).

``--workflows``
    Workflows exported with ``n8n export:workflow --all --output=<file>`` (one
    JSON array) or ``--separate --output=<dir>`` (one file per workflow).
    Reports every workflow that uses a node outside the allowlist: those
    workflows stop working when the new list is applied.

Standard library only. Exit codes: 0 ok, 1 findings, 2 usage error.

Example::

    python check_allowlist.py --configmap k8s/n8n-node-allowlist.yaml \
        --nodes-json nodes.json --workflows workflows.json
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from registry_to_configmap import AllowlistError, parse_configmap_lists  # noqa: E402

#: n8n adds an AI-tool variant ("<node>Tool") for nodes usable as agent tools.
TOOL_SUFFIX = "Tool"


def _is_allowed(node_type: str, include: set[str], exclude: set[str]) -> bool:
    if node_type in exclude:
        return False
    if node_type in include:
        return True
    # A generated tool variant follows its base node.
    return node_type.endswith(TOOL_SUFFIX) and node_type[: -len(TOOL_SUFFIX)] in include


def check_loaded(nodes_json: list, include: set[str], exclude: set[str]) -> list[str]:
    """Compare the loaded catalogue with the allowlist."""
    loaded = {n.get("name") for n in nodes_json if isinstance(n, dict) and n.get("name")}
    findings = []
    for missing in sorted(include - loaded):
        findings.append(f"not loaded (misspelt or package missing): {missing}")
    for extra in sorted(loaded):
        if not _is_allowed(extra, include, exclude):
            findings.append(f"loaded but not in the allowlist (filter not applied?): {extra}")
    return findings


def _load_workflows(path: Path) -> list[dict]:
    files = sorted(path.glob("*.json")) if path.is_dir() else [path]
    workflows: list[dict] = []
    for file in files:
        data = json.loads(file.read_text(encoding="utf-8"))
        workflows.extend(data if isinstance(data, list) else [data])
    return workflows


def check_workflows(workflows: list[dict], include: set[str], exclude: set[str]) -> list[str]:
    """List workflows that use node types outside the allowlist."""
    findings = []
    for wf in workflows:
        bad = sorted({
            node.get("type", "?")
            for node in wf.get("nodes", [])
            if not _is_allowed(node.get("type", ""), include, exclude)
        })
        if bad:
            state = "active" if wf.get("active") else "inactive"
            findings.append(
                f"workflow {wf.get('id', '?')} '{wf.get('name', '?')}' ({state}) uses: {', '.join(bad)}"
            )
    return findings


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Check an n8n node allowlist.")
    p.add_argument("--configmap", type=Path, required=True, help="generated ConfigMap file")
    p.add_argument("--nodes-json", type=Path, help="saved /types/nodes.json of the instance")
    p.add_argument("--workflows", type=Path, help="exported workflows (file or directory)")
    args = p.parse_args(argv)
    if not args.nodes_json and not args.workflows:
        p.error("give --nodes-json, --workflows or both")

    try:
        lists = parse_configmap_lists(args.configmap.read_text(encoding="utf-8"))
        include = set(lists.get("NODES_INCLUDE", []))
        exclude = set(lists.get("NODES_EXCLUDE", []))
        if not include:
            raise AllowlistError("the ConfigMap has no NODES_INCLUDE list")

        findings: list[str] = []
        if args.nodes_json:
            catalogue = json.loads(args.nodes_json.read_text(encoding="utf-8"))
            if not isinstance(catalogue, list):
                raise AllowlistError("--nodes-json must be the JSON array served by /types/nodes.json")
            findings += check_loaded(catalogue, include, exclude)
        if args.workflows:
            findings += check_workflows(_load_workflows(args.workflows), include, exclude)
    except (AllowlistError, OSError, json.JSONDecodeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    for line in findings:
        print(line)
    print(f"{len(findings)} finding(s)", file=sys.stderr)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
