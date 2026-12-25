#!/usr/bin/env python3
"""Static repository invariant checks (stdlib only, Python 3.9+)."""
from __future__ import annotations

import argparse
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]

CODE_SUFFIXES = (".swift", ".c", ".m", ".mm", ".h")
C_IMPL_SUFFIXES = (".c", ".m", ".mm")
FORBIDDEN_LIGHT_IMPORTS = (
    "UIKit",
    "IOKit",
    "AVFoundation",
    "CoreLocation",
    "Vision",
    "ArchiveKit",
    "JavaScriptCore",
)
FORBIDDEN_LIGHT_DEPS = ("IcliPrivate", "IcliKit", "IcliProbe", "ArchiveKit")
C_KEYWORDS = frozenset({
    "if", "else", "for", "while", "do", "switch", "return", "sizeof", "typeof",
    "__typeof__", "alignof", "case", "goto", "break", "continue", "struct",
    "enum", "union", "typedef", "extern", "static", "inline", "const",
    "volatile", "NS_ENUM", "NS_OPTIONS",
})


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def relpath(path: Path, root: Path) -> str:
    return path.relative_to(root).as_posix()


def iter_files(directory: Path, suffixes: tuple[str, ...]) -> list[Path]:
    if not directory.is_dir():
        return []
    return sorted(p for p in directory.rglob("*") if p.is_file() and p.suffix in suffixes)


def strip_c(text: str, strip_strings: bool = False) -> str:
    """Replace C/ObjC comments (and optionally string interiors) with spaces, preserving length and newlines."""
    out: list[str] = []
    n = len(text)
    i = 0
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            out.append("  ")
            i += 2
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            out.append("  ")
            i += 2
            while i < n:
                if text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    out.append("  ")
                    i += 2
                    break
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
        elif ch in ('"', "'"):
            quote = ch
            out.append(quote)
            i += 1
            while i < n:
                c = text[i]
                if c == "\\" and i + 1 < n:
                    c2 = text[i + 1]
                    if strip_strings:
                        out.append(" ")
                        out.append("\n" if c2 == "\n" else " ")
                    else:
                        out.append(c)
                        out.append(c2)
                    i += 2
                    continue
                if c == quote:
                    out.append(quote)
                    i += 1
                    break
                out.append(c if (not strip_strings or c == "\n") else " ")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _scan_swift_string(text: str, start: int, hashes: int, strip_strings: bool, out: list[str]) -> int:
    """Scan a Swift string literal starting at the opening quote; return index right after closing delimiter."""
    n = len(text)
    multiline = text[start:start + 3] == '"""'
    qlen = 3 if multiline else 1
    closing = ('"' * qlen) + ("#" * hashes)
    out.append(text[start:start + qlen])
    i = start + qlen
    esc_prefix = "\\" + ("#" * hashes)
    while i < n:
        if text.startswith(closing, i):
            out.append(closing)
            return i + len(closing)
        if text.startswith(esc_prefix, i):
            after = i + len(esc_prefix)
            if after < n and text[after] == "(":
                # Keep interpolated Swift expression intact so code checks still inspect it.
                out.append(text[i:after + 1])
                i = _scan_swift_range(text, after + 1, strip_strings, out, stop_paren=True)
                continue
            if strip_strings:
                out.append(" " * len(esc_prefix))
                if after < n:
                    out.append("\n" if text[after] == "\n" else " ")
                    i = after + 1
                else:
                    i = after
            else:
                end_esc = min(n, after + 1)
                out.append(text[i:end_esc])
                i = end_esc
            continue
        c = text[i]
        out.append(c if (not strip_strings or c == "\n") else " ")
        i += 1
    return n


def _scan_swift_range(text: str, start: int, strip_strings: bool, out: list[str], stop_paren: bool) -> int:
    n = len(text)
    i = start
    paren_depth = 1 if stop_paren else 0
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            out.append("  ")
            i += 2
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            out.append("  ")
            i += 2
            depth = 1
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    out.append("  ")
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    out.append("  ")
                    depth -= 1
                    i += 2
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
            continue
        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            if j < n and text[j] == '"':
                out.append(text[i:j])
                i = _scan_swift_string(text, j, j - i, strip_strings, out)
                continue
        if ch == '"':
            i = _scan_swift_string(text, i, 0, strip_strings, out)
            continue
        if stop_paren:
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                paren_depth -= 1
                out.append(ch)
                if paren_depth == 0:
                    return i + 1
                i += 1
                continue
        out.append(ch)
        i += 1
    return n


def strip_swift(text: str, strip_strings: bool = False) -> str:
    """Replace Swift comments (and optionally string interiors) with spaces, preserving length and newlines."""
    out: list[str] = []
    _scan_swift_range(text, 0, strip_strings, out, stop_paren=False)
    return "".join(out)


def strip_code(path: Path, text: str, strip_strings: bool = False) -> str:
    if path.suffix == ".swift":
        return strip_swift(text, strip_strings=strip_strings)
    return strip_c(text, strip_strings=strip_strings)


def find_matching(masked: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    """Return index of matching close_ch for masked[open_idx] == open_ch, or -1."""
    depth = 0
    for i in range(open_idx, len(masked)):
        c = masked[i]
        if c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return -1


def find_c_function_bodies(masked: str, name: str | None = None) -> list[tuple[str, int, int]]:
    """Return (func_name, body_open_brace, body_close_brace) for top-level C/ObjC function definitions."""
    results: list[tuple[str, int, int]] = []
    n = len(masked)
    depth = 0
    i = 0
    while i < n:
        ch = masked[i]
        if ch == "{":
            depth += 1
            i += 1
            continue
        if ch == "}":
            depth = max(0, depth - 1)
            i += 1
            continue
        if ch == "#" and (i == 0 or masked[i - 1] == "\n"):
            while i < n and masked[i] != "\n":
                if masked[i] == "\\" and i + 1 < n and masked[i + 1] == "\n":
                    i += 2
                else:
                    i += 1
            continue
        if depth == 0 and ch == "(":
            # Skip function-pointer declarators like `(*name)` or blocks `(^name)`.
            k = i - 1
            while k >= 0 and masked[k].isspace():
                k -= 1
            if k >= 0 and (masked[k].isalnum() or masked[k] == "_"):
                end_id = k + 1
                while k >= 0 and (masked[k].isalnum() or masked[k] == "_"):
                    k -= 1
                ident = masked[k + 1:end_id]
                # Make sure something resembling a return type precedes ident on the same declaration.
                prefix = masked[max(0, k - 300):k + 1]
                last_sep = max(prefix.rfind(";"), prefix.rfind("}"), prefix.rfind("{"))
                lead_lines = [
                    ln.strip()
                    for ln in prefix[last_sep + 1:].splitlines()
                    if ln.strip() and not ln.lstrip().startswith(("#", "@end"))
                ]
                lead = " ".join(lead_lines).strip()
                if (
                    ident not in C_KEYWORDS
                    and not ident[0].isdigit()
                    and (name is None or ident == name)
                    and lead
                    and not lead.startswith("@")
                ):
                    close_p = find_matching(masked, i, "(", ")")
                    if close_p != -1:
                        j = close_p + 1
                        while j < n:
                            while j < n and masked[j].isspace():
                                j += 1
                            if masked.startswith("__attribute__", j) or masked.startswith("NS_FORMAT_FUNCTION", j):
                                p = masked.find("(", j)
                                if p == -1:
                                    break
                                cp = find_matching(masked, p, "(", ")")
                                if cp == -1:
                                    break
                                j = cp + 1
                                continue
                            break
                        if j < n and masked[j] == "{":
                            close_b = find_matching(masked, j, "{", "}")
                            if close_b != -1:
                                results.append((ident, j, close_b))
                                i = close_b + 1
                                continue
        i += 1
    return results


def find_swift_funcs(masked: str) -> list[tuple[str, int, int]]:
    """Return (func_name, body_open_brace, body_close_brace) for Swift `func` definitions."""
    results: list[tuple[str, int, int]] = []
    for m in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>)?\s*\(", masked):
        close_p = find_matching(masked, m.end() - 1, "(", ")")
        if close_p == -1:
            continue
        # Walk to body `{` skipping return type / `throws` / `where` clauses (without crossing another `;` or `}`).
        j = close_p + 1
        while j < len(masked):
            c = masked[j]
            if c == "{":
                close_b = find_matching(masked, j, "{", "}")
                if close_b != -1:
                    results.append((m.group(1), j, close_b))
                break
            if c in (";", "}"):
                break
            if c == "(":
                cp = find_matching(masked, j, "(", ")")
                if cp == -1:
                    break
                j = cp + 1
                continue
            j += 1
    return results


def find_parsable_commands(masked: str) -> list[tuple[str, int, int]]:
    """Return (qualified_name, body_open_brace, body_close_brace) for `struct ...: ... ParsableCommand`."""
    raw: list[tuple[str, str, int, int, str]] = []
    pat = re.compile(r"\b(struct|extension)\s+([A-Za-z_][A-Za-z0-9_.]*)\s*(?::\s*([^{]*))?\{")
    for m in pat.finditer(masked):
        open_b = m.end() - 1
        close_b = find_matching(masked, open_b, "{", "}")
        if close_b != -1:
            raw.append((m.group(1), m.group(2), open_b, close_b, m.group(3) or ""))
    raw.sort(key=lambda item: item[2])
    qualified: list[tuple[str, str, int, int, str]] = []
    for kind, name, ob, cb, conform in raw:
        parents = [q for _, q, pob, pcb, _ in qualified if pob < ob and cb < pcb]
        qname = f"{parents[-1]}.{name}" if parents else name
        qualified.append((kind, qname, ob, cb, conform))
    return [
        (q, ob, cb)
        for k, q, ob, cb, conform in qualified
        if k == "struct" and re.search(r"\bParsableCommand\b", conform)
    ]


def shallow_body(masked: str, open_b: int, close_b: int) -> str:
    """Return text directly inside open_b..close_b with nested `{...}` contents omitted."""
    out: list[str] = []
    depth = 0
    for i in range(open_b + 1, close_b):
        c = masked[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
        elif depth == 0:
            out.append(c)
    return "".join(out)


def enclosing_swift_func(funcs: list[tuple[str, int, int]], pos: int) -> str | None:
    best: tuple[int, str] | None = None
    for name, ob, cb in funcs:
        if ob < pos < cb:
            span = cb - ob
            if best is None or span < best[0]:
                best = (span, name)
    return best[1] if best else None


# ---------------------------------------------------------------------------
# Individual invariant checks
# ---------------------------------------------------------------------------

def check_package_manifest(root: Path, fail) -> None:
    path = root / "Package.swift"
    if not path.is_file():
        fail("Package.swift is missing")
        return
    src = read_text(path)
    nc = strip_swift(src, strip_strings=False)
    masked = strip_swift(src, strip_strings=True)

    def find_package_array(label: str) -> tuple[int, int] | None:
        pkg_m = re.search(r"\bPackage\s*\(", masked)
        if not pkg_m:
            return None
        pkg_open = pkg_m.end() - 1
        pkg_close = find_matching(masked, pkg_open, "(", ")")
        if pkg_close == -1:
            return None
        depth = 0
        i = pkg_open + 1
        pat = re.compile(rf"\b{label}\s*:\s*\[")
        while i < pkg_close:
            c = masked[i]
            if c in "([{":
                depth += 1
            elif c in ")]}":
                depth -= 1
            elif depth == 0 and masked.startswith(label, i):
                mm = pat.match(masked, i)
                if mm:
                    arr_open = mm.end() - 1
                    arr_close = find_matching(masked, arr_open, "[", "]")
                    if arr_close != -1:
                        return arr_open, arr_close
            i += 1
        return None

    plat = find_package_array("platforms")
    if not plat:
        fail("Package.swift missing platforms declaration")
    else:
        platforms_txt = nc[plat[0]:plat[1] + 1]
        for req in (r"\.iOS\s*\(\s*\.v15\s*\)", r"\.tvOS\s*\(\s*\.v15\s*\)"):
            if not re.search(req, platforms_txt):
                fail(f"Package.swift platforms missing required floor matching {req}")

    prod = find_package_array("products")
    if not prod:
        fail("Package.swift missing products declaration")
    else:
        products_txt = nc[prod[0]:prod[1] + 1]
        for kind, pname in (
            ("library", "IcliKit"),
            ("library", "IcliSystem"),
            ("library", "IcliLaunch"),
            ("executable", "icli"),
        ):
            if not re.search(rf"\.{kind}\s*\(\s*name\s*:\s*\"{pname}\"", products_txt):
                fail(f"Package.swift products missing .{kind}(name: \"{pname}\", ...)")

    tarr = find_package_array("targets")
    if not tarr:
        fail("Package.swift missing targets declaration")
        return
    ts, te = tarr

    target_pat = re.compile(
        r"\.(executableTarget|testTarget|systemLibrary|binaryTarget|plugin|target)\s*\("
    )
    light_targets = {"IcliSystemPrivate", "IcliSystem", "IcliLaunchPrivate", "IcliLaunch"}
    target_count = 0
    for m in target_pat.finditer(masked, ts + 1, te):
        target_count += 1
        kind = m.group(1)
        end_p = find_matching(masked, m.end() - 1, "(", ")")
        if end_p == -1:
            continue
        block_nc = nc[m.end() - 1:end_p + 1]
        block_masked = masked[m.end() - 1:end_p + 1]
        nm = re.search(r'\bname\s*:\s*"([^"]+)"', block_nc)
        tname = nm.group(1) if nm else "<unnamed>"

        if re.search(r"\bunsafeFlags\b", block_masked):
            if not (kind == "executableTarget" and tname == "icli"):
                fail(
                    f"Package.swift:{line_of(src, m.start())}: .{kind}(name: \"{tname}\") "
                    "must not use unsafeFlags (only .executableTarget(name: \"icli\") may)"
                )

        if tname in light_targets:
            for fw in FORBIDDEN_LIGHT_IMPORTS:
                if re.search(rf'\.linkedFramework\s*\(\s*"{fw}"', block_nc):
                    fail(f"Package.swift: target {tname} must not link framework {fw}")
            for dep in FORBIDDEN_LIGHT_DEPS:
                if re.search(rf'"{dep}"', block_nc):
                    fail(f"Package.swift: target {tname} must not depend on {dep}")

        if tname == "IcliProbe":
            if re.search(r'\.linkedFramework\s*\(\s*"JavaScriptCore"', block_nc):
                fail("Package.swift: target IcliProbe must not link JavaScriptCore")

    if target_count < 4:
        fail(f"Package.swift: suspiciously few targets parsed ({target_count})")


def check_target_isolation(root: Path, fail) -> None:
    forbidden = set(FORBIDDEN_LIGHT_IMPORTS)
    swift_imp = re.compile(
        r"(?m)^[ \t]*(?:@[A-Za-z_][A-Za-z0-9_]*[ \t]+)*import[ \t]+"
        r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?"
        r"([A-Za-z_][A-Za-z0-9_]*)\b"
    )
    c_imp = re.compile(r'(?m)^[ \t]*#[ \t]*(?:import|include)[ \t]*[<"]([^>"/]+)(?:/[^>"]*)?[>"]')
    at_imp = re.compile(r"(?m)^[ \t]*@import[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b")

    for subdir in ("Sources/IcliSystem", "Sources/IcliSystemPrivate", "Sources/IcliLaunch", "Sources/IcliLaunchPrivate"):
        for path in iter_files(root / subdir, CODE_SUFFIXES):
            src = read_text(path)
            nc = strip_code(path, src, strip_strings=False)
            pats = (swift_imp,) if path.suffix == ".swift" else (c_imp, at_imp)
            for pat in pats:
                for m in pat.finditer(nc):
                    mod = m.group(1)
                    if mod in forbidden:
                        fail(f"{relpath(path, root)}:{line_of(src, m.start())}: forbidden import of {mod}")

    rbs_bbs = re.compile(r"\b(RunningBoardServices|BackBoardServices)\b")
    for subdir in ("Sources/IcliSystem", "Sources/IcliSystemPrivate"):
        for path in iter_files(root / subdir, CODE_SUFFIXES):
            src = read_text(path)
            nc = strip_code(path, src, strip_strings=False)
            for m in rbs_bbs.finditer(nc):
                fail(f"{relpath(path, root)}:{line_of(src, m.start())}: forbidden reference to {m.group(1)}")

    lock_forbidden = re.compile(
        r"\b(?:icli_running_board_init|runningBoardInit|runningBoardFocalApplication|"
        r"runningBoardFocal|RunningBoardServices|RunningBoard)\b"
    )
    found_lock_status = False
    for path in iter_files(root / "Sources/IcliLaunchPrivate", C_IMPL_SUFFIXES):
        src = read_text(path)
        nc = strip_c(src, strip_strings=False)
        masked = strip_c(src, strip_strings=True)
        for fn in ("icli_lock_status", "launchInit"):
            for _, ob, cb in find_c_function_bodies(masked, fn):
                if fn == "icli_lock_status":
                    found_lock_status = True
                for m in lock_forbidden.finditer(nc, ob, cb):
                    fail(
                        f"{relpath(path, root)}:{line_of(src, m.start())}: "
                        f"{fn}() must not reference {m.group(0)}"
                    )
    if not found_lock_status:
        fail("icli_lock_status() definition not found in Sources/IcliLaunchPrivate")


def check_probe_no_jsc_link(root: Path, fail) -> None:
    msg_pat = re.compile(r"\[\s*(JSContext|JSValue|JSVirtualMachine)\s")
    dot_pat = re.compile(r"\b(JSContext|JSValue|JSVirtualMachine)\s*\.\s*(class|new)\b")
    for path in iter_files(root / "Sources/IcliProbe", (".m",)):
        src = read_text(path)
        masked = strip_c(src, strip_strings=True)
        for pat in (msg_pat, dot_pat):
            for m in pat.finditer(masked):
                fail(
                    f"{relpath(path, root)}:{line_of(src, m.start())}: "
                    f"direct JavaScriptCore reference ({m.group(0).strip()}) would link the framework"
                )

    ctx = root / "Sources/IcliProbe/IcliProbeContext.m"
    if not ctx.is_file():
        fail("Sources/IcliProbe/IcliProbeContext.m is missing")
        return
    src = read_text(ctx)
    nc = strip_c(src, strip_strings=False)
    for m in re.finditer(r"\bfileSystemRepresentation\b", nc):
        fail(
            f"Sources/IcliProbe/IcliProbeContext.m:{line_of(src, m.start())}: "
            "must not call fileSystemRepresentation (use getFileSystemRepresentation:maxLength:)"
        )


def check_no_forbidden_process_or_stdin(root: Path, fail) -> None:
    patterns = (
        ("NSTask", re.compile(r"\bNSTask\b")),
        ("posix_spawn", re.compile(r"\bposix_spawn\w*\b")),
        ("Process()", re.compile(r"\bProcess\s*\(")),
        ("popen(", re.compile(r"\bpopen\s*\(")),
        ("system(", re.compile(r"\bsystem\s*\(")),
        ("fork(", re.compile(r"\bfork\s*\(")),
        ("vfork(", re.compile(r"\bvfork\s*\(")),
        ("readDataToEndOfFile", re.compile(r"\breadDataToEndOfFile\b")),
    )
    for path in iter_files(root / "Sources", CODE_SUFFIXES):
        src = read_text(path)
        masked = strip_code(path, src, strip_strings=True)
        for label, pat in patterns:
            for m in pat.finditer(masked):
                fail(f"{relpath(path, root)}:{line_of(src, m.start())}: forbidden {label}")


def check_json_serialization_safety(root: Path, fail) -> None:
    # 1. Core ObjC JSON helpers must check isValidJSONObject: before dataWithJSONObject:.
    for rel, helper in (
        ("Sources/IcliPrivate/IcliJSON.h", "icli_json"),
        ("Sources/IcliSystemPrivate/SystemJSON.h", "icli_system_json"),
    ):
        path = root / rel
        if not path.is_file():
            fail(f"{rel} is missing")
            continue
        masked = strip_c(read_text(path), strip_strings=True)
        bodies = find_c_function_bodies(masked, helper)
        if not bodies:
            fail(f"{rel}: helper {helper}() not found")
            continue
        _, ob, cb = bodies[0]
        body = masked[ob:cb]
        vm = re.search(r"\bisValidJSONObject\s*:", body)
        dm = re.search(r"\bdataWithJSONObject\s*:", body)
        if not vm or not dm or vm.start() >= dm.start():
            fail(f"{rel}: {helper}() must check isValidJSONObject: before dataWithJSONObject:")

    # 2. All NSJSONSerialization dataWithJSONObject: callers in ObjC targets.
    objc_allow = {
        # Existing fixed-schema dictionary caller (Launch.m does not include SystemJSON.h).
        ("Sources/IcliLaunchPrivate/Launch.m", "frontJSON"),
    }
    objc_call = re.compile(r"\bNSJSONSerialization\s+dataWithJSONObject\s*:")
    for subdir in ("Sources/IcliPrivate", "Sources/IcliSystemPrivate", "Sources/IcliLaunchPrivate", "Sources/IcliProbe"):
        for path in iter_files(root / subdir, (".c", ".m", ".mm", ".h")):
            src = read_text(path)
            masked = strip_c(src, strip_strings=True)
            if "dataWithJSONObject" not in masked:
                continue
            rel = relpath(path, root)
            c_funcs = find_c_function_bodies(masked)
            for m in objc_call.finditer(masked):
                pos = m.start()
                enclosing = None
                enclosing_body = ""
                for fname, ob, cb in c_funcs:
                    if ob < pos < cb:
                        enclosing = fname
                        enclosing_body = masked[ob:pos]
                        break
                if enclosing_body and re.search(r"\bisValidJSONObject\s*:", enclosing_body):
                    continue
                if enclosing is None:
                    # ObjC method: inspect back to the start of the enclosing `-`/`+` method header.
                    prev_meth = max(
                        (mm.start() for mm in re.finditer(r"(?m)^[+-]\s*\(", masked[:pos])),
                        default=-1,
                    )
                    if prev_meth != -1 and re.search(r"\bisValidJSONObject\s*:", masked[prev_meth:pos]):
                        continue
                if (rel, enclosing) in objc_allow:
                    continue
                fail(
                    f"{rel}:{line_of(src, pos)}: NSJSONSerialization dataWithJSONObject: "
                    "without prior isValidJSONObject: in the same function"
                )

    # 3. All Swift JSONSerialization.data(withJSONObject: callers.
    swift_allow = {
        # Existing audited fixed-schema callers (no arbitrary user/private-API payloads).
        ("Sources/IcliKit/Apps/Installation.swift", "installIPA"),
        ("Sources/IcliKit/Device/PasscodeLedger.swift", "encode"),
        ("Sources/icli/ProbeCommands.swift", "printProbeLine"),
    }
    swift_call = re.compile(r"\bJSONSerialization\s*\.\s*data\s*\(\s*withJSONObject\s*:")
    for path in iter_files(root / "Sources", (".swift",)):
        src = read_text(path)
        masked = strip_swift(src, strip_strings=True)
        if "JSONSerialization" not in masked:
            continue
        rel = relpath(path, root)
        lines = masked.splitlines()
        funcs = find_swift_funcs(masked)
        for m in swift_call.finditer(masked):
            lno = line_of(src, m.start())
            window = "\n".join(lines[max(0, lno - 6):lno])
            if re.search(r"\bisValidJSONObject\b", window):
                continue
            fn = enclosing_swift_func(funcs, m.start())
            if (rel, fn) in swift_allow:
                continue
            fail(
                f"{rel}:{lno}: JSONSerialization.data(withJSONObject: without "
                "isValidJSONObject guard within 5 preceding lines"
            )


def check_arc_ownership_annotations(root: Path, fail) -> None:
    priv = root / "Sources/IcliPrivate/IcliPrivate.m"
    if not priv.is_file():
        fail("Sources/IcliPrivate/IcliPrivate.m is missing")
    else:
        src = read_text(priv)
        nc = strip_c(src, strip_strings=False)
        decls = list(re.finditer(
            r"(?m)(?:OBJC_EXTERN|extern|static)?[^;{}]*\bUIImage\s*\*\s*_UICreateScreenUIImage\s*\([^;{}]*;",
            nc,
        ))
        if not decls:
            fail("Sources/IcliPrivate/IcliPrivate.m: _UICreateScreenUIImage declaration not found")
        for m in decls:
            if "NS_RETURNS_RETAINED" not in m.group(0):
                fail(
                    f"Sources/IcliPrivate/IcliPrivate.m:{line_of(src, m.start())}: "
                    "_UICreateScreenUIImage must keep NS_RETURNS_RETAINED"
                )

    launch = root / "Sources/IcliLaunchPrivate/Launch.m"
    if not launch.is_file():
        fail("Sources/IcliLaunchPrivate/Launch.m is missing")
    else:
        src = read_text(launch)
        nc = strip_c(src, strip_strings=False)
        assigned = set(re.findall(
            r'\b([A-Za-z_][A-Za-z0-9_]*)\s*=\s*dlsym\s*\([^,]+,\s*"SBSCopyFrontmostApplicationDisplayIdentifier"\s*\)',
            nc,
        ))
        for default_name in ("pSBSCopyFrontmost", "pSBSCopyFrontmostApplicationDisplayIdentifier"):
            if re.search(rf"\(\s*\*\s*{default_name}\s*\)", nc):
                assigned.add(default_name)
        if not assigned:
            fail("Sources/IcliLaunchPrivate/Launch.m: SBSCopyFrontmostApplicationDisplayIdentifier pointer not found")
        for ptr in sorted(assigned):
            decls = list(re.finditer(rf"[^;{{}}]*\(\s*\*\s*{re.escape(ptr)}\s*\)[^;{{}}]*;", nc))
            if not decls:
                fail(f"Sources/IcliLaunchPrivate/Launch.m: declaration for {ptr} not found")
            for m in decls:
                if "NS_RETURNS_RETAINED" not in m.group(0):
                    fail(
                        f"Sources/IcliLaunchPrivate/Launch.m:{line_of(src, m.start())}: "
                        f"{ptr} must keep NS_RETURNS_RETAINED"
                    )


def check_catalyst_has_include_guards(root: Path, fail) -> None:
    required = (
        ("Sources/IcliPrivate/Capture.m", "<net/bpf.h>"),
        ("Sources/IcliPrivate/IcliPrivate.m", "<IOKit/hidsystem/IOHIDEventSystemClient.h>"),
        ("Sources/IcliPrivate/IcliPrivate.m", "<IOKit/hid/IOHIDUsageTables.h>"),
    )
    for rel, header in required:
        path = root / rel
        if not path.is_file():
            fail(f"{rel} is missing")
            continue
        nc = strip_c(read_text(path), strip_strings=False)
        pos_guard = re.compile(r"(?<!!)\b__has_include\s*\(\s*" + re.escape(header) + r"\s*\)")
        neg_guard = re.compile(r"!\s*__has_include\s*\(\s*" + re.escape(header) + r"\s*\)")
        inc_pat = re.compile(r"^[ \t]*#[ \t]*(?:include|import)[ \t]*" + re.escape(header))
        if_pat = re.compile(r"^[ \t]*#[ \t]*(if|ifdef|ifndef|elif|else|endif)\b(.*)$")
        stack: list[bool] = []
        saw_guarded = False
        for lno, line in enumerate(nc.splitlines(), 1):
            im = if_pat.match(line)
            if im:
                kind, rest = im.group(1), im.group(2)
                if kind == "if":
                    stack.append(bool(pos_guard.search(rest)) and not bool(neg_guard.search(rest)))
                elif kind in ("ifdef", "ifndef"):
                    stack.append(False)
                elif kind == "elif":
                    if stack:
                        stack[-1] = bool(pos_guard.search(rest)) and not bool(neg_guard.search(rest))
                elif kind == "else":
                    if stack:
                        stack[-1] = False
                elif kind == "endif":
                    if stack:
                        stack.pop()
                continue
            if inc_pat.match(line):
                if any(stack):
                    saw_guarded = True
                else:
                    fail(f"{rel}:{lno}: include of {header} is not guarded by __has_include({header})")
        if not saw_guarded:
            fail(f"{rel}: missing __has_include({header}) guard")


def check_destructive_and_lock_guards(root: Path, fail) -> None:
    force_pat = re.compile(r"\b(?:requireForce|forceRequired)\b")
    root_pat = re.compile(r"\bgeteuid\s*\(\s*\)\s*==\s*0\b")
    lock_bypass_pat = re.compile(r"\bemitLocked\s*\(|\blocked\s*:\s*true\b|\ballowWhenLocked\s*:\s*true\b")

    cache: dict[str, tuple[str, str, list[tuple[str, int, int]]]] = {}

    def load_swift(rel: str):
        if rel not in cache:
            p = root / rel
            if not p.is_file():
                cache[rel] = ("", "", [])
                return None
            src = read_text(p)
            masked = strip_swift(src, strip_strings=True)
            cache[rel] = (src, masked, find_swift_funcs(masked))
        item = cache[rel]
        return item if item[0] else None

    for rel, fn in (
        ("Sources/IcliKit/Apps/Apps.swift", "killApp"),
        ("Sources/IcliKit/Apps/Apps.swift", "uninstallApp"),
        ("Sources/IcliKit/Apps/Apps.swift", "unregisterApp"),
        ("Sources/IcliKit/Apps/Apps.swift", "unregisterAppsInDirectory"),
        ("Sources/IcliKit/Filesystem.swift", "removePath"),
        ("Sources/IcliKit/Device/SystemControl.swift", "requestReboot"),
        ("Sources/IcliKit/Device/SystemControl.swift", "requestShutdown"),
    ):
        loaded = load_swift(rel)
        if not loaded:
            fail(f"{rel} is missing")
            continue
        _, masked, funcs = loaded
        matches = [masked[ob:cb] for n, ob, cb in funcs if n == fn]
        if not matches:
            fail(f"{rel}: destructive function {fn}() not found")
        elif not any(force_pat.search(body) for body in matches):
            fail(f"{rel}: {fn}() must guard execution with requireForce/forceRequired")

    for rel, cmd_name in (
        ("Sources/icli/SecurityCommands.swift", "Sec.Keychain.Delete"),
        ("Sources/icli/PasscodeCommands.swift", "Device.Passcode.Forget"),
        ("Sources/icli/AppCommands.swift", "App.Uninstall"),
    ):
        loaded = load_swift(rel)
        if not loaded:
            fail(f"{rel} is missing")
            continue
        _, masked, funcs = loaded
        cmds = {q: (ob, cb) for q, ob, cb in find_parsable_commands(masked)}
        if cmd_name not in cmds:
            fail(f"{rel}: command struct {cmd_name} not found")
            continue
        cob, ccb = cmds[cmd_name]
        runs = [masked[fob:fcb] for n, fob, fcb in funcs if n == "run" and cob < fob and fcb < ccb]
        if not runs or not any(force_pat.search(r) for r in runs):
            fail(f"{rel}: {cmd_name}.run() must enforce requireForce/forceRequired")

    for rel, fn in (
        ("Sources/IcliKit/Device/SystemControl.swift", "requestReboot"),
        ("Sources/IcliKit/Device/SystemControl.swift", "requestShutdown"),
        ("Sources/IcliKit/Device/SystemControl.swift", "setAccountPassword"),
        ("Sources/IcliKit/Services.swift", "kickstartService"),
        ("Sources/IcliKit/Apps/Installation.swift", "installIPA"),
        ("Sources/IcliKit/Apps/Installation.swift", "uninstallManagedApp"),
        ("Sources/IcliKit/Apps/ContainerInstallation.swift", "installIPAInContainer"),
        ("Sources/IcliKit/Apps/ContainerInstallation.swift", "uninstallContainerApp"),
        ("Sources/IcliKit/Host/Packages.swift", "acquireLock"),
    ):
        loaded = load_swift(rel)
        if not loaded:
            fail(f"{rel} is missing")
            continue
        _, masked, funcs = loaded
        matches = [masked[ob:cb] for n, ob, cb in funcs if n == fn]
        if not matches:
            fail(f"{rel}: privileged function {fn}() not found")
        elif not any(root_pat.search(body) for body in matches):
            fail(f"{rel}: {fn}() must check geteuid() == 0")

    # Envelope.run must only be called from Icli.swift inside Sources/icli/.
    for path in iter_files(root / "Sources/icli", (".swift",)):
        rel = relpath(path, root)
        if rel == "Sources/icli/Icli.swift":
            continue
        src = read_text(path)
        masked = strip_swift(src, strip_strings=True)
        for m in re.finditer(r"\bEnvelope\s*\.\s*run\b", masked):
            fail(f"{rel}:{line_of(src, m.start())}: call emit()/emitLocked() instead of Envelope.run directly")

    # Screen/UI/Input/Button lock-state allowlist: only Screen.Shot, Screen.Info, Button.Wake may run while locked.
    allowed_screen_locked = {"Screen.Shot", "Screen.Info", "Button.Wake"}
    screen = load_swift("Sources/icli/ScreenCommands.swift")
    if screen:
        src, masked, funcs = screen
        cmds = find_parsable_commands(masked)
        for q, cob, ccb in cmds:
            if q in allowed_screen_locked:
                continue
            for n, fob, fcb in funcs:
                if n == "run" and cob < fob and fcb < ccb:
                    # Only inspect `run()` owned directly by this struct (not a nested subcommand).
                    if any(cob < nob < fob and fcb < ncb < ccb for _, nob, ncb in cmds):
                        continue
                    for m in lock_bypass_pat.finditer(masked, fob, fcb):
                        fail(
                            f"Sources/icli/ScreenCommands.swift:{line_of(src, m.start())}: "
                            f"{q} must not bypass the lock gate ({m.group(0).strip()})"
                        )

    # Interactive/destructive App commands that must remain gated when locked.
    apps_cmd = load_swift("Sources/icli/AppCommands.swift")
    if apps_cmd:
        src, masked, funcs = apps_cmd
        cmds = {q: (ob, cb) for q, ob, cb in find_parsable_commands(masked)}
        for q in ("App.Kill", "App.Uninstall", "App.Install", "App.Launch", "App.Open"):
            if q not in cmds:
                continue
            cob, ccb = cmds[q]
            for n, fob, fcb in funcs:
                if n == "run" and cob < fob and fcb < ccb:
                    for m in lock_bypass_pat.finditer(masked, fob, fcb):
                        fail(
                            f"Sources/icli/AppCommands.swift:{line_of(src, m.start())}: "
                            f"{q} must not bypass the lock gate ({m.group(0).strip()})"
                        )


def check_release_notes(root: Path, fail) -> None:
    plist_path = root / "Resources/Info.plist"
    if not plist_path.is_file():
        fail("Resources/Info.plist is missing")
        return
    try:
        info = plistlib.loads(plist_path.read_bytes())
    except Exception as exc:
        fail(f"Resources/Info.plist is unreadable: {exc}")
        return
    version = info.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        fail(f"Resources/Info.plist CFBundleShortVersionString is invalid: {version!r}")
        return
    notes = root / "docs" / "releases" / f"{version}.md"
    if not notes.is_file():
        fail(f"release notes missing: docs/releases/{version}.md")
    elif not read_text(notes).strip():
        fail(f"release notes empty: docs/releases/{version}.md")


def check_markdown_links(root: Path, fail) -> None:
    skip_dirs = {".git", ".build", ".swiftpm", "node_modules"}
    root_resolved = root.resolve()
    inline_code = re.compile(r"(`+)(?:(?!\1).)*?\1")
    link_pat = re.compile(r"\[[^\]]*\]\(([^)\n]+)\)")
    md_files = sorted(
        p for p in root.rglob("*.md")
        if p.is_file() and not any(part in skip_dirs for part in p.relative_to(root).parts)
    )
    for md in md_files:
        text = read_text(md)
        in_fence = False
        fence_char = ""
        for lno, line in enumerate(text.splitlines(), 1):
            stripped = line.lstrip()
            if stripped.startswith(("```", "~~~")):
                marker = stripped[:3]
                if not in_fence:
                    in_fence = True
                    fence_char = marker
                elif stripped.startswith(fence_char):
                    in_fence = False
                continue
            if in_fence:
                continue
            cleaned = inline_code.sub("", line)
            for m in link_pat.finditer(cleaned):
                raw = m.group(1).strip()
                if raw.startswith("<") and raw.endswith(">"):
                    raw = raw[1:-1].strip()
                target = raw.split(None, 1)[0] if raw else ""
                if not target or target.startswith(("http://", "https://", "mailto:", "#")):
                    continue
                path_part = unquote(target.split("#", 1)[0].split("?", 1)[0])
                if not path_part:
                    continue
                resolved = (md.parent / path_part).resolve()
                if not resolved.exists():
                    fail(f"{relpath(md, root)}:{lno}: broken markdown link {target!r}")
                    continue
                try:
                    resolved.relative_to(root_resolved)
                except ValueError:
                    fail(f"{relpath(md, root)}:{lno}: markdown link escapes repository: {target!r}")


def check_no_secrets_or_local_paths(root: Path, fail) -> None:
    scope = ["Sources", "scripts", "docs", "README.md", "Package.swift", "Makefile"]
    files: list[Path] = []
    if (root / ".git").exists():
        proc = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z", "--", *scope],
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0:
            for item in proc.stdout.split(b"\x00"):
                if item:
                    p = root / os.fsdecode(item)
                    if p.is_file():
                        files.append(p)
        else:
            fail(f"git ls-files failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
            return
    else:
        for entry in scope:
            p = root / entry
            if p.is_file():
                files.append(p)
            elif p.is_dir():
                files.extend(sorted(f for f in p.rglob("*") if f.is_file()))

    # Built via concatenation so this script never embeds the literal forbidden tokens.
    patterns = (
        ("absolute local path", re.compile("/" + "Users/")),
        ("private key block", re.compile("BEGIN " + r"[A-Z0-9 ]*" + "PRIVATE KEY")),
        ("GitHub personal access token", re.compile("gh" + "p_")),
        ("GitHub OAuth token", re.compile("gh" + "o_")),
    )
    for path in files:
        raw = path.read_bytes()
        if b"\x00" in raw:
            continue
        text = raw.decode("utf-8", errors="replace")
        for lno, line in enumerate(text.splitlines(), 1):
            for label, pat in patterns:
                if pat.search(line):
                    fail(f"{relpath(path, root)}:{lno}: contains forbidden {label}")


def _extract_header_functions(header: Path) -> list[str]:
    nc = strip_c(read_text(header), strip_strings=False)
    lines: list[str] = []
    skip_cont = False
    for line in nc.splitlines():
        if skip_cont:
            skip_cont = line.rstrip().endswith("\\")
            continue
        if line.lstrip().startswith("#"):
            skip_cont = line.rstrip().endswith("\\")
            continue
        lines.append(line)
    body = "\n".join(lines)
    body = re.sub(r"\btypedef\s+(?:struct|enum|union)\b[^{;]*\{[^}]*\}\s*[A-Za-z_][A-Za-z0-9_]*\s*;", " ", body, flags=re.S)
    body = re.sub(r"\b(?:struct|enum|union)\b[^{;]*\{[^}]*\}\s*;", " ", body, flags=re.S)
    body = re.sub(r"\btypedef\b[^;]*;", " ", body, flags=re.S)
    body = re.sub(r"@class\b[^;]*;", " ", body)
    body = re.sub(r'\bextern\s+"C"\s*\{', " ", body)

    names: list[str] = []
    for stmt in body.split(";"):
        s = stmt.strip().lstrip("}").strip()
        if not s or "(" not in s:
            continue
        open_p = s.find("(")
        head = s[:open_p].rstrip()
        m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)$", head)
        if m and m.group(1) not in C_KEYWORDS:
            names.append(m.group(1))
    return names


def check_c_header_functions_defined(root: Path, fail) -> None:
    header_dirs = (
        "Sources/IcliPrivate/include",
        "Sources/IcliSystemPrivate/include",
        "Sources/IcliLaunchPrivate/include",
        "Sources/IcliProbe/include",
    )
    declared: dict[str, str] = {}
    for hdir in header_dirs:
        for header in iter_files(root / hdir, (".h",)):
            for fn in _extract_header_functions(header):
                declared[fn] = relpath(header, root)

    for required_fn in ("icli_boot_info_json", "icli_file_md5"):
        if required_fn not in declared:
            fail(f"expected C declaration {required_fn} not found in public include headers")

    if len(declared) < 50:
        fail(f"suspiciously few C declarations parsed from public headers ({len(declared)})")

    defined: set[str] = set()
    for path in iter_files(root / "Sources", (".c", ".m", ".mm", ".h")):
        masked = strip_c(read_text(path), strip_strings=True)
        for fn, _, _ in find_c_function_bodies(masked):
            defined.add(fn)

    for fn in sorted(declared):
        if fn not in defined:
            fail(f"{declared[fn]}: declared function {fn}() has no definition under Sources/")


def check_entitlements_invariants(root: Path, fail) -> None:
    ent = root / "Resources/icli.entitlements"
    if not ent.is_file():
        fail("Resources/icli.entitlements is missing")
        return
    try:
        profile = plistlib.loads(ent.read_bytes())
    except Exception as exc:
        fail(f"Resources/icli.entitlements is unreadable: {exc}")
        return
    if "com.apple.locationd.preauthorized" in profile:
        fail("Resources/icli.entitlements must not contain com.apple.locationd.preauthorized")
    if profile.get("keychain-access-groups") != ["icli.test"]:
        fail(
            "Resources/icli.entitlements keychain-access-groups must stay ['icli.test'], "
            f"got {profile.get('keychain-access-groups')!r}"
        )

    sec = root / "Sources/icli/SecurityCommands.swift"
    if sec.is_file():
        nc = strip_swift(read_text(sec), strip_strings=False)
        if not re.search(r'\bdefaultKeychainGroup\s*=\s*"icli\.test"', nc):
            fail('Sources/icli/SecurityCommands.swift must keep defaultKeychainGroup = "icli.test"')


def check_cli_output_options(root: Path, fail) -> None:
    allow = {("ProbeCommands.swift", "Probe")}
    for path in iter_files(root / "Sources/icli", (".swift",)):
        masked = strip_swift(read_text(path), strip_strings=True)
        for q, ob, cb in find_parsable_commands(masked):
            sh = shallow_body(masked, ob, cb)
            if re.search(r"\bfunc\s+run\s*\(", sh) and "OutputOptions" not in sh:
                if (path.name, q) not in allow:
                    fail(f"{relpath(path, root)}: leaf ParsableCommand {q} must embed OutputOptions (--human)")


def check_envelope_and_errors(root: Path, fail) -> None:
    env = root / "Sources/IcliKit/Envelope.swift"
    if not env.is_file():
        fail("Sources/IcliKit/Envelope.swift is missing")
    else:
        masked = strip_swift(read_text(env), strip_strings=True)
        if not re.search(r"\bfunc\s+run\s*\(\s*allowWhenLocked\s*:\s*Bool\s*=\s*false\b", masked):
            fail("Envelope.swift: Envelope.run must default allowWhenLocked to false")
        if not re.search(r"\bif\s*!\s*allowWhenLocked\s*\{\s*throw\s+IcliError\.locked\s*\}", masked):
            fail("Envelope.swift: applyLockPolicy must throw IcliError.locked when !allowWhenLocked")
        if not re.search(r"\bcase\s+\.locked\s*:\s*exit\s*\(\s*2\s*\)", masked):
            fail("Envelope.swift: IcliError.locked must exit with status 2")
        if not re.search(r"\bdefault\s*:\s*exit\s*\(\s*1\s*\)", masked):
            fail("Envelope.swift: default error path must exit with status 1")
        if not re.search(r"\bmin\s*\(\s*max\s*\(\s*status\s*,\s*1\s*\)\s*,\s*255\s*\)", masked):
            fail("Envelope.swift: exit() must clamp nonzero exit status to 1...255")

    errs = root / "Sources/IcliSystem/Errors.swift"
    if errs.is_file():
        nc = strip_swift(read_text(errs), strip_strings=False)
        for case_name, code in (("locked", "device_locked"), ("forceRequired", "force_required")):
            if not re.search(rf'\bcase\s+\.{case_name}\s*:\s*(?:return\s+)?"{code}"', nc):
                fail(f"Errors.swift: IcliError.{case_name} must map to \"{code}\"")


def check_passcode_guards(root: Path, fail) -> None:
    pc = root / "Sources/IcliKit/Device/Passcode.swift"
    if not pc.is_file():
        fail("Sources/IcliKit/Device/Passcode.swift is missing")
    else:
        pc_src = read_text(pc)
        nc = strip_swift(pc_src, strip_strings=False)
        masked = strip_swift(pc_src, strip_strings=True)
        if not re.search(r"\bpasscodeFailureCeiling\s*=\s*3\b", masked):
            fail("Passcode.swift: passcodeFailureCeiling must remain 3")
        if not re.search(r"\bdefaultPasscodeFailureLimit\s*=\s*3\b", masked):
            fail("Passcode.swift: defaultPasscodeFailureLimit must remain 3")
        for case_name, val in (("unlocked", 0), ("rejected", 3), ("rejectedCached", 4), ("refused", 5), ("systemError", 6)):
            if not re.search(rf"\b{case_name}\s*=\s*{val}\b", masked):
                fail(f"Passcode.swift: PasscodeUnlockStatus.{case_name} must equal {val}")

        funcs = find_swift_funcs(masked)
        unlocks = [(ob, cb) for n, ob, cb in funcs if n == "unlockDevice"]
        if not unlocks:
            fail("Passcode.swift: unlockDevice() not found")
        else:
            ob, cb = unlocks[0]
            body = nc[ob:cb]
            if not re.search(r"\bdefer\s*\{\s*wipe\s*\(\s*&\s*passcode\s*\)\s*\}", body):
                fail("Passcode.swift: unlockDevice() must defer wiping passcode bytes")
            ordered_steps = (
                ("unlocked check", r"lockState\s*==\s*0\s*\|\|\s*lockState\s*==\s*3"),
                ("cached digest check", r"state\.contains\s*\(\s*digest\s*\)"),
                ("backoff check", r'"backoff_seconds"'),
                ("permanently_blocked check", r'"permanently_blocked"'),
                ("limit check", r"remaining\s*<=\s*0"),
                ("--check guard", r"\bif\s+checkOnly\b"),
                ("keybag unlock call", r"\bicli_keybag_unlock\s*\("),
            )
            last_pos = -1
            last_label = ""
            for label, pat in ordered_steps:
                m = re.search(pat, body)
                if not m:
                    fail(f"Passcode.swift: unlockDevice() missing {label}")
                    break
                if m.start() < last_pos:
                    fail(f"Passcode.swift: unlockDevice() guard out of order ({label} before {last_label})")
                    break
                last_pos = m.start()
                last_label = label

    cmd = root / "Sources/icli/PasscodeCommands.swift"
    if cmd.is_file():
        src = read_text(cmd)
        masked = strip_swift(src, strip_strings=True)
        funcs = find_swift_funcs(masked)
        rpf = [masked[ob:cb] for n, ob, cb in funcs if n == "readProtectedFile"]
        if not rpf:
            fail("PasscodeCommands.swift: readProtectedFile() not found")
        else:
            body = rpf[0]
            for req in ("O_NOFOLLOW", "S_IFREG", "geteuid", "st_uid == 0", "0o077", "4096"):
                if req not in body:
                    fail(f"PasscodeCommands.swift: readProtectedFile() missing {req} check")
        cmds = {q: (ob, cb) for q, ob, cb in find_parsable_commands(masked)}
        if "Device.Passcode.Unlock" in cmds:
            ob, cb = cmds["Device.Passcode.Unlock"]
            sh = shallow_body(masked, ob, cb)
            if re.search(r"@(?:Argument|Option)\b[^\n]*\bvar\s+passcode\b", sh):
                fail("PasscodeCommands.swift: Passcode.Unlock must never accept a passcode via argv")


def check_probe_symbol_prefix(root: Path, fail) -> None:
    objc_type = re.compile(r"(?m)^@(interface|implementation|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\))?")
    for path in iter_files(root / "Sources/IcliProbe", (".m", ".h")):
        src = read_text(path)
        masked = strip_c(src, strip_strings=True)
        for m in objc_type.finditer(masked):
            kind, name, category = m.group(1), m.group(2), m.group(3)
            target = category if category else name
            if not target.startswith("IcliProbe"):
                fail(
                    f"{relpath(path, root)}:{line_of(src, m.start())}: "
                    f"@{kind} {target} must start with IcliProbe"
                )
        for fn, ob, _ in find_c_function_bodies(masked):
            # Look backwards from the function's parameter list to check for `static`.
            sig_start = max(masked.rfind(";", 0, ob), masked.rfind("}", 0, ob), masked.rfind("\n#", 0, ob)) + 1
            sig = masked[sig_start:ob]
            if re.search(r"\bstatic\b", sig):
                continue
            if not (fn.startswith("icli_probe_") or fn.startswith("IcliProbe")):
                fail(f"{relpath(path, root)}:{line_of(src, ob)}: exported probe function {fn} must use icli_probe_/IcliProbe prefix")

        # Check top-level non-static global variable declarations ending with `;` in `.m` files.
        if path.suffix == ".m":
            depth = 0
            in_objc = False
            for lno, line in enumerate(masked.splitlines(), 1):
                s = line.strip()
                if s.startswith(("@interface", "@implementation", "@protocol")):
                    in_objc = True
                elif s.startswith("@end"):
                    in_objc = False
                if depth == 0 and not in_objc and s.endswith(";") and not s.startswith(("#", "@", "static", "typedef", "extern", "//")):
                    if "(" not in s and not s.startswith(("struct ", "enum ", "union ")):
                        # Strip trailing initializers and inspect declared identifiers.
                        decl = s[:-1]
                        parts = [p.split("=", 1)[0].strip() for p in decl.split(",")]
                        for part in parts:
                            dm = re.search(r"([A-Za-z_][A-Za-z0-9_]*)$", part)
                            if dm:
                                gname = dm.group(1)
                                if not (gname.startswith("IcliProbe") or gname.startswith("icli_probe_")):
                                    fail(
                                        f"{relpath(path, root)}:{lno}: exported probe global {gname} "
                                        "must use icli_probe_/IcliProbe prefix"
                                    )
                depth += line.count("{") - line.count("}")


def check_no_template_placeholders(root: Path, fail) -> None:
    docs = root / "docs"
    if not docs.is_dir():
        return
    ios_pat = re.compile(r"\b" + "IOS_" + r"(?:RESULT|REBOOTS|DETAIL)\b")
    todo_pat = re.compile(r"\b" + "TODO_" + r"FILL\b")
    for md in sorted(docs.rglob("*.md")):
        if not md.is_file():
            continue
        rel = relpath(md, root)
        for lno, line in enumerate(read_text(md).splitlines(), 1):
            for m in todo_pat.finditer(line):
                fail(f"{rel}:{lno}: unreplaced template placeholder {m.group(0)}")
            for m in ios_pat.finditer(line):
                fail(f"{rel}:{lno}: unreplaced template placeholder {m.group(0)}")


def check_syslog_levels_sync(root: Path, fail) -> None:
    sf = root / "Sources/IcliKit/Host/SyslogFilter.swift"
    hc = root / "Sources/icli/HostCommands.swift"
    if not sf.is_file() or not hc.is_file():
        fail("SyslogFilter.swift or HostCommands.swift is missing")
        return
    sf_nc = strip_swift(read_text(sf), strip_strings=False)
    m = re.search(r"\bstatic\s+let\s+levels\s*=\s*\[([^\]]+)\]", sf_nc)
    if not m:
        fail("SyslogFilter.swift: SyslogFilter.levels not found")
        return
    levels = re.findall(r'"([a-z]+)"', m.group(1))
    if not levels:
        fail("SyslogFilter.swift: SyslogFilter.levels is empty")
        return
    hc_nc = strip_swift(read_text(hc), strip_strings=False)
    hm = re.search(r'@Option\s*\(\s*help\s*:\s*"([^"]+)"\s*\)\s*var\s+level\b', hc_nc)
    if not hm:
        fail("HostCommands.swift: Log.Syslog --level option help not found")
        return
    help_text = hm.group(1)
    for lvl in levels:
        if not re.search(rf"\b{re.escape(lvl)}\b", help_text):
            fail(f"HostCommands.swift: --level help text is missing SyslogFilter level {lvl!r}")


def check_license_packaging(root: Path, fail) -> None:
    for rel in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        p = root / rel
        if not p.is_file() or not p.read_bytes().strip():
            fail(f"{rel} is missing or empty")
    lic_dir = root / "Resources/Licenses"
    txts = sorted(lic_dir.glob("*.txt")) if lic_dir.is_dir() else []
    if not txts:
        fail("Resources/Licenses has no .txt license files")
    for t in txts:
        if not t.read_bytes().strip():
            fail(f"{relpath(t, root)} is empty")
    build_deb = root / "packaging/build-deb.sh"
    if not build_deb.is_file():
        fail("packaging/build-deb.sh is missing")
    else:
        txt = read_text(build_deb)
        for token in ("usr/share/doc/icli", "Resources/Licenses/", "THIRD_PARTY_NOTICES.md", "LICENSE"):
            if token not in txt:
                fail(f"packaging/build-deb.sh missing license packaging reference: {token}")


def check_testhost_scene_manifest(root: Path, fail) -> None:
    plist_path = root / "Tests/TestHost/Info.plist"
    if not plist_path.is_file():
        fail("Tests/TestHost/Info.plist is missing")
    else:
        try:
            info = plistlib.loads(plist_path.read_bytes())
        except Exception as exc:
            fail(f"Tests/TestHost/Info.plist is unreadable: {exc}")
        else:
            manifest = info.get("UIApplicationSceneManifest")
            if not isinstance(manifest, dict) or not manifest:
                fail("Tests/TestHost/Info.plist missing non-empty UIApplicationSceneManifest")
    fixtures = root / "scripts/build-install-fixtures.sh"
    if fixtures.is_file():
        txt = read_text(fixtures)
        if "Tests/TestHost/Info.plist" not in txt:
            fail("scripts/build-install-fixtures.sh no longer derives fixture Info.plist from Tests/TestHost/Info.plist")
        if re.search(r"\.pop\s*\(\s*['\"]UIApplicationSceneManifest['\"]", txt):
            fail("scripts/build-install-fixtures.sh must not strip UIApplicationSceneManifest")


def check_archive_and_filesystem_limits(root: Path, fail) -> None:
    archive = root / "Sources/IcliPrivate/Archive.m"
    if not archive.is_file():
        fail("Sources/IcliPrivate/Archive.m is missing")
    else:
        nc = strip_c(read_text(archive), strip_strings=False)
        if not re.search(r"\bkArchiveByteLimit\s*=\s*(?:8ULL\s*\*\s*1024\s*\*\s*1024\s*\*\s*1024|8589934592)\b", nc):
            fail("Archive.m: kArchiveByteLimit must remain 8 GiB")
        if not re.search(r"\bkArchiveEntryLimit\s*=\s*400000\b", nc):
            fail("Archive.m: kArchiveEntryLimit must remain 400000")

    fs = root / "Sources/IcliKit/Filesystem.swift"
    if not fs.is_file():
        fail("Sources/IcliKit/Filesystem.swift is missing")
    else:
        src = read_text(fs)
        nc = strip_swift(src, strip_strings=False)
        masked = strip_swift(src, strip_strings=True)
        funcs = find_swift_funcs(masked)
        rf = [(ob, cb) for n, ob, cb in funcs if n == "readFile"]
        if not rf:
            fail("Filesystem.swift: readFile() not found")
        else:
            body = nc[rf[0][0]:rf[0][1]]
            if not re.search(r"512\s*\*\s*1024|524_?288", body):
                fail("Filesystem.swift: readFile() default limit must remain 524288 (512 KiB)")
            if not re.search(r"64\s*\*\s*1024\s*\*\s*1024|67_?108_?864", body):
                fail("Filesystem.swift: readFile() maximum limit must remain 64 MiB")
        rm = [(ob, cb) for n, ob, cb in funcs if n == "removePath"]
        if not rm:
            fail("Filesystem.swift: removePath() not found")
        else:
            body = nc[rm[0][0]:rm[0][1]]
            for protected in ('"/var"', '"/var/jb"', '"/private/var"', "JailbreakRoot.current.jbroot"):
                if protected not in body:
                    fail(f"Filesystem.swift: removePath() must keep protected root {protected}")

    ci = root / "Sources/IcliKit/Apps/ContainerInstallation.swift"
    if not ci.is_file():
        fail("Sources/IcliKit/Apps/ContainerInstallation.swift is missing")
    else:
        nc = strip_swift(read_text(ci), strip_strings=False)
        if not re.search(r'\bcontainerMarker\s*=\s*"_icli"', nc):
            fail('ContainerInstallation.swift: containerMarker must remain "_icli"')
        mm = re.search(r"\bmanagedMarkers\s*=\s*\[([^\]]+)\]", nc)
        if not mm:
            fail("ContainerInstallation.swift: managedMarkers not found")
        else:
            items = mm.group(1)
            for marker in ('"_VPhone"', '"_TrollStore"', '"_TrollStoreLite"'):
                if marker not in items:
                    fail(f"ContainerInstallation.swift: managedMarkers missing {marker}")
            if "containerMarker" not in items and '"_icli"' not in items:
                fail('ContainerInstallation.swift: managedMarkers missing "_icli"')


def check_assemble_release_rerun_refs(root: Path, fail) -> None:
    script = root / "scripts/assemble-release.py"
    makefile = root / "Makefile"
    if not script.is_file():
        fail("scripts/assemble-release.py is missing")
        return
    txt = read_text(script)
    m = re.search(r"## 重跑\s*```sh\s*\n(.*?)\n```", txt, flags=re.S)
    if not m:
        return
    make_targets: set[str] = set()
    if makefile.is_file():
        for tm in re.finditer(r"(?m)^([A-Za-z0-9_.-]+)\s*:", read_text(makefile)):
            make_targets.add(tm.group(1))
    for line in m.group(1).splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("make "):
            parts = line.split()[1:]
            target = next((p for p in parts if "=" not in p and not p.startswith("-")), None)
            if target and target not in make_targets:
                fail(f"scripts/assemble-release.py rerun snippet references missing Makefile target {target!r}")
        elif line.startswith("./scripts/"):
            rel = line.split()[0][2:]
            target_path = root / rel
            if not target_path.is_file():
                fail(f"scripts/assemble-release.py rerun snippet references missing script {rel}")
            elif not os.access(target_path, os.X_OK):
                fail(f"scripts/assemble-release.py rerun snippet script is not executable: {rel}")
        elif line.startswith("python3 scripts/"):
            rel = line.split()[1]
            if not (root / rel).is_file():
                fail(f"scripts/assemble-release.py rerun snippet references missing script {rel}")


def check_module_surface_and_placement(root: Path, fail) -> None:
    """Keep IcliSystem scoped to read-only system-state modules and out of IcliKit internals."""
    allowed_system_files = {
        "Apps.swift", "Device.swift", "Errors.swift", "Host.swift",
        "JailbreakRoot.swift", "Jetsam.swift", "JSONSafe.swift",
        "LaunchdPlistPaths.swift", "Services.swift",
    }
    sys_dir = root / "Sources/IcliSystem"
    internal_helpers = ("bridgeJSON", "requireForce", "ensure", "poll", "appDicts", "processDicts", "errnoMessage")
    for path in iter_files(sys_dir, (".swift",)):
        if path.relative_to(sys_dir).as_posix() not in allowed_system_files:
            fail(f"{relpath(path, root)}: unexpected module in IcliSystem (filesystem/app helpers belong in IcliKit; update allowlist only intentionally)")
        masked = strip_swift(read_text(path), strip_strings=True)
        for name in internal_helpers:
            if re.search(rf"\bpublic\s+func\s+{name}\b", masked):
                fail(f"{relpath(path, root)}: do not widen IcliKit internal helper {name}() into public IcliSystem API")


def check_fs_and_env_lock_policy(root: Path, fail) -> None:
    """Match sibling lock-state policy: FS content commands require unlocked; Env leaves allow locked."""
    fs_locked_allow = {
        "FS.PlistSet", "FS.Mkdir", "FS.Rm", "FS.Link",
        "FS.Chmod", "FS.Chown", "FS.Copy", "FS.Move",
    }
    fs_path = root / "Sources/icli/FileSystemCommands.swift"
    if fs_path.is_file():
        masked = strip_swift(read_text(fs_path), strip_strings=True)
        for q, ob, cb in find_parsable_commands(masked):
            sh = shallow_body(masked, ob, cb)
            if not re.search(r"\bfunc\s+run\s*\(", sh):
                continue
            full_body = masked[ob + 1 : cb]
            allows_locked = bool(re.search(r"\bemitLocked\s*\(|allowWhenLocked\s*:\s*true\b", full_body))
            if q in fs_locked_allow and not allows_locked:
                fail(f"Sources/icli/FileSystemCommands.swift: {q} should allow locked execution via emitLocked")
            elif q not in fs_locked_allow and allows_locked:
                fail(f"Sources/icli/FileSystemCommands.swift: {q} must stay unlocked-only (use emit, not emitLocked)")
    host_path = root / "Sources/icli/HostCommands.swift"
    if host_path.is_file():
        masked = strip_swift(read_text(host_path), strip_strings=True)
        for q, ob, cb in find_parsable_commands(masked):
            if not q.startswith("Env."):
                continue
            sh = shallow_body(masked, ob, cb)
            full_body = masked[ob + 1 : cb]
            if re.search(r"\bfunc\s+run\s*\(", sh) and not re.search(r"\bemitLocked\s*\(|allowWhenLocked\s*:\s*true\b", full_body):
                fail(f"Sources/icli/HostCommands.swift: {q} must allow locked execution via emitLocked")


CHECKS = (
    ("package_manifest", check_package_manifest),
    ("target_isolation", check_target_isolation),
    ("probe_no_jsc_link", check_probe_no_jsc_link),
    ("no_forbidden_process_or_stdin", check_no_forbidden_process_or_stdin),
    ("json_serialization_safety", check_json_serialization_safety),
    ("arc_ownership_annotations", check_arc_ownership_annotations),
    ("catalyst_has_include_guards", check_catalyst_has_include_guards),
    ("destructive_and_lock_guards", check_destructive_and_lock_guards),
    ("release_notes", check_release_notes),
    ("markdown_links", check_markdown_links),
    ("no_secrets_or_local_paths", check_no_secrets_or_local_paths),
    ("c_header_functions_defined", check_c_header_functions_defined),
    ("entitlements_invariants", check_entitlements_invariants),
    ("cli_output_options", check_cli_output_options),
    ("envelope_and_errors", check_envelope_and_errors),
    ("passcode_guards", check_passcode_guards),
    ("probe_symbol_prefix", check_probe_symbol_prefix),
    ("no_template_placeholders", check_no_template_placeholders),
    ("syslog_levels_sync", check_syslog_levels_sync),
    ("license_packaging", check_license_packaging),
    ("testhost_scene_manifest", check_testhost_scene_manifest),
    ("archive_and_filesystem_limits", check_archive_and_filesystem_limits),
    ("assemble_release_rerun_refs", check_assemble_release_rerun_refs),
    ("module_surface_and_placement", check_module_surface_and_placement),
    ("fs_and_env_lock_policy", check_fs_and_env_lock_policy),
)


def run_all(root: Path) -> list[tuple[str, str]]:
    failures: list[tuple[str, str]] = []
    for name, fn in CHECKS:
        fn(root, lambda msg, _name=name: failures.append((_name, msg)))
    return failures


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root to check")
    args = parser.parse_args(argv)
    failures = run_all(args.root.resolve())
    if failures:
        for name, msg in failures:
            print(f"FAIL [{name}] {msg}", file=sys.stderr)
        print(f"FAILED {len(failures)} invariant violation(s) across {len(CHECKS)} checks", file=sys.stderr)
        return 1
    print(f"PASS all {len(CHECKS)} repository invariant checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
