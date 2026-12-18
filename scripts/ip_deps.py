#!/usr/bin/env python3
"""Dependencies between IPs and the list of RTL files to compile for an IP.

An IP may use the rtl/ files of the IPs listed for it in DEPS, and nothing else
(docs/CONVENTIONS.md section 11). The scripts that compile an IP (run_sim.py,
mutation_check.py, lint.py, the Vivado drivers) take the file list from rtl_files(),
so that a dependency is compiled from its own folder, never copied.
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# IP -> IPs whose rtl/ files it uses. Order does not matter; the graph must be acyclic.
DEPS = {
    "irq_ctrl": ["reg_bank"],
    "timer_pwm": ["reg_bank"],
}


def compile_order(ip):
    """Packages first, then sub-entities, then the top entity (named like the IP)."""
    return lambda p: (0 if p.stem.endswith("_pkg") else 2 if p.stem == ip else 1, p.name)


def own_rtl(ip):
    """The rtl/ files of the IP itself, in compile order."""
    return sorted((ROOT / "ip" / ip).glob("rtl/*.vhd"), key=compile_order(ip))


def all_deps(ip, _stack=()):
    """Every IP that ip depends on, directly or not, each listed after its own dependencies.
    Raises ValueError on a cycle."""
    if ip in _stack:
        raise ValueError("dependency cycle: " + " -> ".join(_stack + (ip,)))
    out = []
    for dep in DEPS.get(ip, []):
        for d in all_deps(dep, _stack + (ip,)) + [dep]:
            if d not in out:
                out.append(d)
    return out


def rtl_files(ip):
    """RTL files to compile for ip: those of its dependencies first, then its own."""
    files = []
    for dep in all_deps(ip):
        files += own_rtl(dep)
    return files + own_rtl(ip)
