#!/usr/bin/env python3
"""Architecture guard for jig's dual-mode layers.

Enforces the dependency direction that keeps the web/RPC kernel embeddable
and independent of the local terminal/CLI shells:

    support -> protocol / provider / coding -> agent -> sdk / kernel
    support -> tui
    kernel + protocol + tui + agent -> frontends (cli is the composition root)

Checks:
  1. Every Zig file under src/ maps to a known layer.
  2. Relative imports only point at allowed layers for the importing file.
  3. Frontends never import each other except cli.zig (composition root).
  4. `src/kernel.zig` and `src/sdk.zig` import closures never reach
     `src/frontends/`, `src/tui/`, `src/root.zig`, or `src/main.zig`.
  5. No non-std/non-local imports, and no third-party Zig dependencies.
  6. `sdk/python/jig_sdk` imports only the Python standard library.

Run `python3 scripts/check_arch.py` or `zig build arch`.
"""

from __future__ import annotations

import ast
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")

ALLOWED = {
    "support": {"support"},
    "protocol": {"support"},
    "provider": {"support", "provider"},
    "coding": {"support", "coding"},
    "tui": {"support", "tui"},
    "agent": {"support", "provider", "coding", "agent"},
    "frontends": {"support", "protocol", "provider", "coding", "agent", "tui", "frontends"},
    "sdk": {"support", "provider", "coding", "agent"},
    "kernel": {"support", "protocol", "provider", "coding", "agent", "sdk"},
    "root": {"support", "protocol", "provider", "coding", "agent", "tui", "sdk", "kernel", "frontends"},
    "fuzz": {"support", "protocol", "provider", "coding", "agent", "tui", "sdk"},
    "lib": {"support", "protocol", "provider", "coding", "agent", "sdk", "kernel"},
    "main": set(),
}

# Allowed non-local import names per layer.
EXTERNAL_IMPORTS = {
    "support": {"std", "builtin", "build_options"},
    "protocol": {"std", "builtin", "build_options"},
    "provider": {"std", "builtin", "build_options"},
    "coding": {"std", "builtin", "build_options"},
    "tui": {"std", "builtin", "build_options"},
    "agent": {"std", "builtin", "build_options"},
    "frontends": {"std", "builtin", "build_options"},
    "sdk": {"std", "builtin", "build_options"},
    "kernel": {"std", "builtin", "build_options"},
    "root": {"std", "builtin", "build_options"},
    "fuzz": {"std", "builtin", "build_options"},
    "lib": {"std", "builtin", "build_options"},
    "main": {"std", "builtin", "build_options", "jig"},
}

IMPORT_RE = re.compile(r'@import\s*\(\s*"((?:\\.|[^"\\])*)"\s*\)')


def rel_path(path: str) -> str:
    return os.path.relpath(path, ROOT).replace(os.sep, "/")


def layer_of(rel: str) -> str:
    parts = rel.split("/")
    if len(parts) >= 3 and parts[0] == "src":
        directory = parts[1]
        if directory in ALLOWED:
            return directory
    if rel == "src/sdk.zig":
        return "sdk"
    if rel == "src/kernel.zig":
        return "kernel"
    if rel == "src/root.zig":
        return "root"
    if rel == "src/main.zig":
        return "main"
    if rel == "src/fuzz.zig":
        return "fuzz"
    if rel == "src/lib.zig":
        return "lib"
    return "unknown"


def code_mask(text: str) -> str:
    """Returns a copy of `text` with comments/strings blanked to spaces.

    Keeps byte offsets intact so `@import` positions found in the original can
    be checked against the mask. Handles `//` comments, `"..."` strings,
    `'...'` chars, and Zig multiline string literal lines (`\\...`).
    """
    out = list(text)
    n = len(text)
    i = 0
    line_start = True
    while i < n:
        c = text[i]
        if c == "\n":
            line_start = True
            i += 1
            continue
        if line_start:
            j = i
            while j < n and text[j] in " \t":
                j += 1
            if j + 1 < n and text[j] == "\\" and text[j + 1] == "\\":
                # Multiline string token: blank through end of line.
                while i < n and text[i] != "\n":
                    out[i] = " "
                    i += 1
                line_start = False
                continue
            if j >= n or text[j] != "\n":
                line_start = False

        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out[i] = " "
                i += 1
            continue
        if c == '"':
            out[i] = " "
            i += 1
            while i < n:
                out[i] = " "
                if text[i] == "\\" and i + 1 < n:
                    i += 1
                    out[i] = " "
                    i += 1
                    continue
                if text[i] == '"':
                    i += 1
                    break
                if text[i] == "\n":
                    i += 1
                    break
                i += 1
            continue
        if c == "'":
            out[i] = " "
            i += 1
            while i < n:
                out[i] = " "
                if text[i] == "\\" and i + 1 < n:
                    i += 1
                    out[i] = " "
                    i += 1
                    continue
                if text[i] == "'":
                    i += 1
                    break
                if text[i] == "\n":
                    i += 1
                    break
                i += 1
            continue
        i += 1
    return "".join(out)


def extract_imports(path: str) -> list[tuple[int, str]]:
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    mask = code_mask(text)
    found = []
    for match in IMPORT_RE.finditer(text):
        if mask[match.start()] != "@":
            continue
        line = text.count("\n", 0, match.start()) + 1
        found.append((line, match.group(1)))
    return found


def check_zig() -> tuple[list[str], int, int]:
    violations: list[str] = []
    graph: dict[str, list[tuple[int, str, str]]] = {}
    file_count = 0
    import_count = 0

    for dirpath, dirnames, filenames in os.walk(SRC):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for filename in sorted(filenames):
            if not filename.endswith(".zig"):
                continue
            path = os.path.join(dirpath, filename)
            rel = rel_path(path)
            file_count += 1
            layer = layer_of(rel)
            if layer == "unknown":
                violations.append(f"{rel}:1: source file is not in a known architecture layer")
                continue
            edges: list[tuple[int, str, str]] = []
            for line, name in extract_imports(path):
                import_count += 1
                if name.endswith(".zig"):
                    target = os.path.normpath(os.path.join(os.path.dirname(path), name))
                    target_rel = rel_path(target)
                    if not os.path.isfile(target):
                        violations.append(f"{rel}:{line}: import target does not exist: {name}")
                        continue
                    target_layer = layer_of(target_rel)
                    if target_layer == "unknown":
                        violations.append(f"{rel}:{line}: imports {target_rel} outside a known layer")
                        continue
                    if target_layer not in ALLOWED[layer]:
                        violations.append(
                            f"{rel}:{line}: layer '{layer}' may not import layer '{target_layer}' ({target_rel})"
                        )
                    if layer == "frontends":
                        importer = os.path.basename(rel)
                        if target_layer == "frontends" and importer != "cli.zig":
                            violations.append(
                                f"{rel}:{line}: frontends cross-import {target_rel} (only cli.zig is the composition root)"
                            )
                    if target_layer == "main":
                        violations.append(f"{rel}:{line}: may not import {target_rel}")
                    edges.append((line, target_rel, target_layer))
                else:
                    if name not in EXTERNAL_IMPORTS[layer]:
                        violations.append(f"{rel}:{line}: import '{name}' is not allowed in layer '{layer}'")
            graph[rel] = edges

    def closure(start: str) -> set[str]:
        seen: set[str] = set()
        stack = [start]
        while stack:
            current = stack.pop()
            for _, target, _ in graph.get(current, []):
                if target in seen:
                    continue
                seen.add(target)
                stack.append(target)
        return seen

    forbidden_for_kernel = {"frontends", "tui", "root", "main", "fuzz"}
    for entry, banned in (
        ("src/kernel.zig", forbidden_for_kernel),
        ("src/sdk.zig", {"frontends", "tui", "root", "main", "fuzz"}),
        ("src/lib.zig", {"frontends", "tui", "root", "main", "fuzz"}),
    ):
        for target in sorted(closure(entry)):
            tlayer = layer_of(target)
            if tlayer in banned:
                violations.append(
                    f"{entry}: import closure reaches forbidden layer '{tlayer}' via {target}"
                )

    # The root module is the only place allowed to aggregate the full library.
    for rel, edges in graph.items():
        if rel == "src/root.zig":
            continue
        for line, target, _ in edges:
            if target == "src/root.zig":
                violations.append(f"{rel}:{line}: only the build entry may import src/root.zig")

    return violations, file_count, import_count


def stdlib_names() -> set[str]:
    names = set(getattr(sys, "stdlib_module_names", ()))
    if not names:
        # Fallback for unusual Python builds; keep the check conservative.
        names = {
            "__future__", "asyncio", "base64", "collections", "contextlib", "dataclasses",
            "enum", "errno", "http", "inspect", "io", "json", "os", "pathlib", "queue",
            "secrets", "select", "signal", "socket", "ssl", "subprocess", "sys", "tempfile",
            "threading", "time", "types", "typing", "unittest", "urllib", "uuid",
        }
    return names


def check_python_sdk() -> tuple[list[str], int]:
    violations: list[str] = []
    sdk_dir = os.path.join(ROOT, "sdk", "python", "jig_sdk")
    if not os.path.isdir(sdk_dir):
        return violations, 0
    allowed = stdlib_names() | {"__future__"}
    file_count = 0
    for filename in sorted(os.listdir(sdk_dir)):
        if not filename.endswith(".py"):
            continue
        file_count += 1
        path = os.path.join(sdk_dir, filename)
        rel = rel_path(path)
        try:
            tree = ast.parse(open(path, "r", encoding="utf-8").read(), filename=path)
        except SyntaxError as exc:
            violations.append(f"{rel}:{exc.lineno}: Python syntax error: {exc.msg}")
            continue
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    root = alias.name.split(".")[0]
                    if root not in allowed:
                        violations.append(
                            f"{rel}:{node.lineno}: jig_sdk must stay zero-dependency (imports '{alias.name}')"
                        )
            elif isinstance(node, ast.ImportFrom):
                if node.level and node.level > 0:
                    continue
                root = (node.module or "").split(".")[0]
                if root and root not in allowed:
                    violations.append(
                        f"{rel}:{node.lineno}: jig_sdk must stay zero-dependency (imports '{node.module}')"
                    )
    return violations, file_count


def check_no_zig_deps() -> list[str]:
    violations: list[str] = []
    zon = os.path.join(ROOT, "build.zig.zon")
    if not os.path.isfile(zon):
        return violations
    text = open(zon, "r", encoding="utf-8").read()
    match = re.search(r"\.dependencies\s*=\s*\.\{", text)
    if match:
        # Find the matching closing brace (simple depth scan; ZON strings are quoted).
        i = match.end() - 1
        depth = 0
        in_string = False
        escape = False
        while i < len(text):
            ch = text[i]
            if in_string:
                if escape:
                    escape = False
                elif ch == "\\":
                    escape = True
                elif ch == '"':
                    in_string = False
            else:
                if ch == '"':
                    in_string = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        break
            i += 1
        body = text[match.end():i]
        if body.strip():
            violations.append("build.zig.zon: third-party Zig dependencies are not allowed in the kernel repository")
    return violations


def main() -> int:
    violations, zig_files, imports = check_zig()
    py_violations, py_files = check_python_sdk()
    violations.extend(py_violations)
    violations.extend(check_no_zig_deps())

    if violations:
        print("architecture violations:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1

    print(
        f"arch ok: {zig_files} Zig files, {imports} imports, "
        f"{py_files} Python SDK modules checked"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
