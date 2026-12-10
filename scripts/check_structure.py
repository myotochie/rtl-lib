#!/usr/bin/env python3
"""Check that every IP folder follows the rtl-lib layout and the dependency rule.

Layout: docs/CONVENTIONS.md section 2. Dependencies: section 11 and scripts/ip_deps.py:
- every IP named in DEPS exists and the dependency graph has no cycle;
- an IP with dependencies has a `**Dependencies:**` line in its SPEC that names each of
  them with the version of the dependency's SPEC (a released version);
- every `entity work.X` and `use work.X` in rtl/ names a design unit of the IP itself or of
  one of its declared dependencies (no undeclared use, no tb/ or model/ file).
"""

import re
import sys
from pathlib import Path

from ip_deps import DEPS, all_deps

ROOT = Path(__file__).resolve().parent.parent
REQUIRED_DIRS = ("spec", "rtl", "tb", "formal", "results")
REQUIRED_FILES = ("README.md", "spec/SPEC.md")

UNIT_DECL = re.compile(r"^\s*(?:entity|package)\s+(\w+)\s+is\b", re.I | re.M)
UNIT_USE = re.compile(r"\b(?:entity\s+work\.(\w+)|use\s+work\.(\w+))", re.I)


def check_ip(ip_dir: Path) -> list[str]:
    errors = []
    for name in REQUIRED_DIRS:
        if not (ip_dir / name).is_dir():
            errors.append(f"{ip_dir.name}: missing folder '{name}/'")
    for name in REQUIRED_FILES:
        if not (ip_dir / name).is_file():
            errors.append(f"{ip_dir.name}: missing file '{name}'")
    return errors


def strip_comments(text: str) -> str:
    return re.sub(r"--.*", "", text)


def units_of(ip: str) -> set[str]:
    units = set()
    for f in (ROOT / "ip" / ip).glob("rtl/*.vhd"):
        units |= {u.lower() for u in UNIT_DECL.findall(strip_comments(f.read_text(encoding="utf-8")))}
    return units


def spec_version(ip: str) -> str | None:
    spec = ROOT / "ip" / ip / "spec" / "SPEC.md"
    if not spec.is_file():
        return None
    m = re.search(r"^\*\*Version:\*\*\s*(\S+)", spec.read_text(encoding="utf-8"), re.M)
    return m.group(1) if m else None


def check_deps(ips: list[str]) -> list[str]:
    errors = []
    for ip, deps in DEPS.items():
        if ip not in ips:
            errors.append(f"scripts/ip_deps.py: unknown IP '{ip}'")
        for dep in deps:
            if dep not in ips:
                errors.append(f"{ip}: unknown dependency '{dep}'")
    if errors:
        return errors

    for ip in ips:
        try:
            deps = all_deps(ip)
        except ValueError as e:
            return [str(e)]

        # SPEC declaration: "**Dependencies:** reg_bank 0.6.0, ..." (or "none").
        spec = ROOT / "ip" / ip / "spec" / "SPEC.md"
        text = spec.read_text(encoding="utf-8") if spec.is_file() else ""
        m = re.search(r"^\*\*Dependencies:\*\*\s*(.*)$", text, re.M)
        declared = dict(re.findall(r"`?(\w+)`?\s+(\d+\.\d+\.\d+)", m.group(1))) if m else {}
        if sorted(declared) != sorted(DEPS.get(ip, [])):
            if DEPS.get(ip):
                errors.append(f"{ip}: SPEC '**Dependencies:**' line must name exactly "
                              f"{', '.join(DEPS[ip])} with their versions")
            elif declared:
                errors.append(f"{ip}: SPEC declares dependencies that scripts/ip_deps.py does not list")
        for dep, version in declared.items():
            if dep in ips and spec_version(dep) != version:
                errors.append(f"{ip}: depends on {dep} {version}, but {dep} SPEC is version {spec_version(dep)}")

        # Design units used by the RTL.
        allowed = units_of(ip)
        for dep in deps:
            allowed |= units_of(dep)
        for f in sorted((ROOT / "ip" / ip).glob("rtl/*.vhd")):
            for a, b in UNIT_USE.findall(strip_comments(f.read_text(encoding="utf-8"))):
                unit = (a or b).lower()
                if unit not in allowed:
                    errors.append(f"{ip}: {f.name} uses work.{unit}, which is neither in {ip}/rtl "
                                  f"nor in a declared dependency")
    return errors


def main() -> int:
    errors = []

    if not (ROOT / "templates" / "ip_template").is_dir():
        errors.append("missing templates/ip_template/")

    ip_root = ROOT / "ip"
    ips = sorted(p for p in ip_root.iterdir() if p.is_dir()) if ip_root.is_dir() else []

    for ip_dir in ips:
        errors.extend(check_ip(ip_dir))
    errors.extend(check_deps([p.name for p in ips]))

    if errors:
        print("structure check FAILED:")
        for message in errors:
            print(f"  - {message}")
        return 1

    print(f"structure check OK ({len(ips)} IP folder(s), {len(DEPS)} with dependencies)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
