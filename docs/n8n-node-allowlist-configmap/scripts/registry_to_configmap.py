#!/usr/bin/env python3
"""Generate the n8n node allowlist ConfigMap from a node registry (TOML).

The registry is the source of truth. This script reads its approved ``[[node]]``
entries, turns them into the JSON list that n8n expects in ``NODES_INCLUDE``,
checks the result and writes a Kubernetes ConfigMap. The ConfigMap is what the
n8n pods read at start-up (see the guide, chapter 4).

Standard library only. Python 3.11 or later (``tomllib``).

Examples
--------
Generate or update the ConfigMap file::

    python registry_to_configmap.py registry.toml \
        --custom-package n8n-nodes-example \
        --source-ref "registry@1a2b3c4" \
        --output k8s/n8n-node-allowlist.yaml

Fail if the committed file is not what the registry produces (for CI)::

    python registry_to_configmap.py registry.toml \
        --custom-package n8n-nodes-example \
        --source-ref "registry@1a2b3c4" \
        --output k8s/n8n-node-allowlist.yaml --check

Exit codes: 0 ok, 1 checks failed or file out of date, 2 usage error.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

#: n8n's own default for NODES_EXCLUDE. Written explicitly so that the two
#: dangerous nodes stay blocked even if someone adds them to the registry.
DEFAULT_EXCLUDE = [
    "n8n-nodes-base.executeCommand",
    "n8n-nodes-base.localFileTrigger",
]

#: Placeholder prefix the registry uses for nodes of the custom package.
CUSTOM_PREFIX = "CUSTOM."

#: <npm package>.<node name>; the package may be scoped (@scope/name).
NODE_TYPE_RE = re.compile(
    r"^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*\.[A-Za-z][A-Za-z0-9]*$"
)
PACKAGE_RE = re.compile(r"^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$")
#: Kubernetes object names (RFC 1123 subdomain, simplified).
K8S_NAME_RE = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$")

ANNOTATION_PREFIX = "node-allowlist"


class AllowlistError(Exception):
    """A check failed. The message says what to fix."""


@dataclass
class Allowlist:
    include: list[str]
    exclude: list[str]
    kinds: dict[str, int] = field(default_factory=dict)
    skipped: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)


# --------------------------------------------------------------------------
# Registry -> allowlist
# --------------------------------------------------------------------------

def build_allowlist(
    registry: dict,
    custom_package: str,
    extra_types: list[str] | None = None,
    exclude: list[str] | None = None,
) -> Allowlist:
    """Return the sorted allowlist for the approved nodes of ``registry``.

    Raises AllowlistError when the registry cannot produce a safe list.
    """
    if not PACKAGE_RE.match(custom_package):
        raise AllowlistError(f"invalid custom package name: {custom_package!r}")

    exclude = list(DEFAULT_EXCLUDE if exclude is None else exclude)
    nodes = registry.get("node", [])
    if not isinstance(nodes, list):
        raise AllowlistError("the registry has no [[node]] array")

    types: set[str] = set()
    kinds: dict[str, int] = {}
    skipped: list[str] = []
    warnings: list[str] = []
    errors: list[str] = []

    for index, node in enumerate(nodes, start=1):
        raw_type = node.get("type")
        if not isinstance(raw_type, str) or not raw_type.strip():
            errors.append(f"[[node]] #{index} has no type")
            continue
        raw_type = raw_type.strip()
        status = node.get("status")
        if status != "approved":
            skipped.append(f"{raw_type} (status={status})")
            continue

        node_type = raw_type
        if node_type.startswith(CUSTOM_PREFIX):
            node_type = f"{custom_package}.{node_type[len(CUSTOM_PREFIX):]}"

        if not NODE_TYPE_RE.match(node_type):
            errors.append(
                f"[[node]] #{index}: {raw_type!r} is not a node type "
                "(<npm package>.<node name>, e.g. n8n-nodes-base.if)"
            )
            continue
        if node_type in types:
            warnings.append(f"duplicate entry: {node_type}")
        types.add(node_type)
        kind = str(node.get("component_kind", "?"))
        kinds[kind] = kinds.get(kind, 0) + 1

    for extra in extra_types or []:
        if not NODE_TYPE_RE.match(extra):
            errors.append(f"extra type {extra!r} is not a node type")
        else:
            types.add(extra)

    blocked = sorted(types & set(exclude))
    if blocked:
        errors.append(
            "approved in the registry but blocked by NODES_EXCLUDE "
            f"(exclude wins, fix the registry): {', '.join(blocked)}"
        )
    if not types and not errors:
        errors.append(
            "no approved nodes: an empty NODES_INCLUDE would load EVERY node"
        )
    if errors:
        raise AllowlistError("\n".join(errors))

    return Allowlist(sorted(types), exclude, kinds, skipped, warnings)


def read_extra_file(path: Path) -> list[str]:
    """One node type per line; blank lines and # comments are ignored."""
    lines = path.read_text(encoding="utf-8").splitlines()
    return [ln.strip() for ln in lines if ln.strip() and not ln.strip().startswith("#")]


# --------------------------------------------------------------------------
# ConfigMap rendering and parsing (our own format, no YAML library needed)
# --------------------------------------------------------------------------

def _json_block(items: list[str], indent: str) -> str:
    """A JSON array with one item per line, so Git diffs show one node per line."""
    if not items:
        return f"{indent}[]"
    body = ",\n".join(f"{indent}  {json.dumps(item)}" for item in items)
    return f"{indent}[\n{body}\n{indent}]"


def render_configmap(
    allowlist: Allowlist,
    name: str,
    source_ref: str,
    registry_sha256: str,
    namespace: str | None = None,
) -> str:
    """Render the ConfigMap YAML. Deterministic: same input, same bytes."""
    if not K8S_NAME_RE.match(name):
        raise AllowlistError(f"invalid ConfigMap name: {name!r}")
    if namespace is not None and not K8S_NAME_RE.match(namespace):
        raise AllowlistError(f"invalid namespace: {namespace!r}")
    meta_ns = f"  namespace: {namespace}\n" if namespace else ""
    return (
        "# Generated by registry_to_configmap.py. Do not edit by hand:\n"
        "# change the node registry and generate it again.\n"
        "apiVersion: v1\n"
        "kind: ConfigMap\n"
        "metadata:\n"
        f"  name: {name}\n"
        f"{meta_ns}"
        "  labels:\n"
        "    app.kubernetes.io/name: n8n\n"
        "    app.kubernetes.io/component: node-allowlist\n"
        "  annotations:\n"
        f"    {ANNOTATION_PREFIX}/source-ref: {json.dumps(source_ref)}\n"
        f"    {ANNOTATION_PREFIX}/registry-sha256: {json.dumps(registry_sha256)}\n"
        f"    {ANNOTATION_PREFIX}/node-count: {json.dumps(str(len(allowlist.include)))}\n"
        "data:\n"
        "  NODES_INCLUDE: |-\n"
        f"{_json_block(allowlist.include, '    ')}\n"
        "  NODES_EXCLUDE: |-\n"
        f"{_json_block(allowlist.exclude, '    ')}\n"
    )


def parse_configmap_lists(text: str) -> dict[str, list[str]]:
    """Read NODES_INCLUDE / NODES_EXCLUDE back from a rendered ConfigMap.

    Accepts the block form written by render_configmap and the one-line form
    ``KEY: '["a","b"]'``. Raises AllowlistError if a value is not a JSON array
    of strings, because n8n would silently ignore it.
    """
    result: dict[str, list[str]] = {}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        match = re.match(r"^(\s*)(NODES_INCLUDE|NODES_EXCLUDE):\s*(.*)$", lines[i])
        if not match:
            i += 1
            continue
        indent, key, rest = len(match.group(1)), match.group(2), match.group(3).strip()
        if rest in ("|", "|-", ">", ">-"):
            block = []
            i += 1
            while i < len(lines) and (
                not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > indent
            ):
                block.append(lines[i])
                i += 1
            raw = "\n".join(block)
        else:
            raw = rest[1:-1] if rest[:1] in "'\"" and rest[-1:] == rest[:1] else rest
            i += 1
        try:
            value = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise AllowlistError(f"{key} is not valid JSON ({exc}); n8n would ignore it") from exc
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise AllowlistError(f"{key} must be a JSON array of strings")
        result[key] = value
    return result


# --------------------------------------------------------------------------
# Change guard
# --------------------------------------------------------------------------

def compare(previous: list[str], current: list[str]) -> tuple[list[str], list[str]]:
    """Return (added, removed), each sorted."""
    prev, curr = set(previous), set(current)
    return sorted(curr - prev), sorted(prev - curr)


def guard_removals(removed: list[str], max_removed: int, allow: bool) -> None:
    """Stop a large removal unless it is explicitly allowed.

    A registry file that is truncated or half-merged looks like "many nodes
    removed". Removing nodes breaks every workflow that uses them.
    """
    if len(removed) > max_removed and not allow:
        raise AllowlistError(
            f"{len(removed)} node types would be removed (limit {max_removed}): "
            f"{', '.join(removed)}\nIf this is intended, run again with --allow-removals."
        )


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Generate the n8n node allowlist ConfigMap from the node registry.",
    )
    p.add_argument("registry", type=Path, help="path to registry.toml")
    p.add_argument("--custom-package", required=True,
                   help="npm package of your custom nodes; replaces the CUSTOM. prefix")
    p.add_argument("--output", type=Path, required=True, help="ConfigMap file to write or check")
    p.add_argument("--source-ref", required=True,
                   help="where the registry came from, e.g. 'registry@<commit>'")
    p.add_argument("--name", default="n8n-node-allowlist", help="ConfigMap name")
    p.add_argument("--namespace", help="write metadata.namespace (optional)")
    p.add_argument("--extra", type=Path, help="text file with extra node types, one per line")
    p.add_argument("--exclude", help="NODES_EXCLUDE as a JSON array (default: n8n's default)")
    p.add_argument("--max-removals", type=int, default=5,
                   help="refuse to remove more node types than this (default 5)")
    p.add_argument("--allow-removals", action="store_true",
                   help="accept removals above --max-removals")
    p.add_argument("--check", action="store_true",
                   help="do not write; exit 1 if --output differs from the generated content")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(argv)
    err = sys.stderr
    try:
        raw = args.registry.read_bytes()
        try:
            registry = tomllib.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
            raise AllowlistError(f"cannot read {args.registry}: {exc}") from exc

        exclude = None
        if args.exclude is not None:
            exclude = json.loads(args.exclude)
            if not isinstance(exclude, list) or not all(isinstance(v, str) for v in exclude):
                raise AllowlistError("--exclude must be a JSON array of strings")

        extra = read_extra_file(args.extra) if args.extra else None
        allowlist = build_allowlist(registry, args.custom_package, extra, exclude)
        content = render_configmap(
            allowlist, args.name, args.source_ref,
            hashlib.sha256(raw).hexdigest(), args.namespace,
        )
        # Self-check: what n8n will parse must be exactly what we meant.
        parsed = parse_configmap_lists(content)
        if parsed.get("NODES_INCLUDE") != allowlist.include:
            raise AllowlistError("internal error: rendered NODES_INCLUDE does not round-trip")

        previous: list[str] = []
        current_lists: dict[str, list[str]] | None = None
        current_text = args.output.read_text(encoding="utf-8") if args.output.exists() else None
        if current_text is not None:
            current_lists = parse_configmap_lists(current_text)
            previous = current_lists.get("NODES_INCLUDE", [])
        added, removed = compare(previous, allowlist.include)
        # Only the two lists matter to n8n. A registry change that does not
        # touch approved nodes (policies, comments) is not a change here, and
        # the file keeps the source-ref of the registry that last changed it.
        same_lists = current_lists == {
            "NODES_INCLUDE": allowlist.include, "NODES_EXCLUDE": allowlist.exclude}

        print(f"{len(allowlist.include)} node types | by component_kind: {allowlist.kinds}", file=err)
        for item in allowlist.skipped:
            print(f"  skipped: {item}", file=err)
        for item in allowlist.warnings:
            print(f"  warning: {item}", file=err)
        for item in added:
            print(f"  + {item}", file=err)
        for item in removed:
            print(f"  - {item}", file=err)

        if args.check:
            if not same_lists:
                print(f"OUT OF DATE: {args.output} does not match the registry", file=err)
                return 1
            print(f"up to date: {args.output}", file=err)
            return 0

        if same_lists:
            print(f"no change: {args.output}", file=err)
            return 0
        if current_text is not None:
            guard_removals(removed, args.max_removals, args.allow_removals)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(content)
        print(f"written: {args.output}", file=err)
        return 0
    except AllowlistError as exc:
        print(f"ERROR: {exc}", file=err)
        return 1
    except (OSError, json.JSONDecodeError) as exc:
        print(f"ERROR: {exc}", file=err)
        return 2


if __name__ == "__main__":
    sys.exit(main())
