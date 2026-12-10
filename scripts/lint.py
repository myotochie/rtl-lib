#!/usr/bin/env python3
"""Lint: GHDL analysis and elaboration of the top entity of each IP (CONVENTIONS section 7).

Usage:
    python scripts/lint.py [ip_name ...]     # default: every folder in ip/

Per IP: `ghdl -i` of the RTL files of the IP and of its dependencies (scripts/ip_deps.py),
then `ghdl -m` of the top entity (named like the IP), in build/lint/<ip>.
The mcode backend does not support `ghdl -m -o`, so no executable is written.
"""

import shutil
import subprocess
import sys

from ip_deps import ROOT, rtl_files


def lint(ip):
    work = ROOT / "build" / "lint" / ip
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    files = [str(p) for p in rtl_files(ip)]
    for cmd in (["ghdl", "-i", "--std=08", f"--workdir={work}"] + files,
                ["ghdl", "-m", "--std=08", f"--workdir={work}", ip]):
        res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            print(f"{ip}: lint FAILED\n{res.stdout}{res.stderr}")
            return False
    print(f"{ip}: lint OK")
    return True


def main() -> int:
    if shutil.which("ghdl") is None:
        print("ghdl not found in PATH. Install GHDL and reopen the terminal.")
        return 2
    ips = sys.argv[1:] or sorted(p.name for p in (ROOT / "ip").iterdir() if p.is_dir())
    ok = all([lint(ip) for ip in ips])
    print("lint: VHDL OK" if ok else "lint: FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
