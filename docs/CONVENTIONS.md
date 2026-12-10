# Conventions

These rules apply to every IP in the library. A rule that is broken must be justified in the IP's spec.

## 1. Lifecycle

Each IP goes through six steps, and each step leaves a file in the repository:

| Step | Output | Location |
|---|---|---|
| Specification | `SPEC.md`: interfaces, corner cases, target metrics | `spec/` |
| Architecture | the chosen design and the alternatives discarded, one page | `spec/SPEC.md` |
| RTL | lint-clean synthesizable code | `rtl/` |
| Verification | testbench, assertions, coverage numbers | `tb/`, `formal/` |
| Measured PPA | fmax, area, power, with the script that produced them | `results/` |
| Limits | what does not work, bugs found, next steps | `spec/SPEC.md` |

The spec is written and reviewed before the RTL. A pull request that adds RTL without a spec is rejected.

## 2. Folder layout of an IP

```
ip/<ip_name>/
├── README.md
├── spec/SPEC.md
├── rtl/
├── tb/
├── formal/
└── results/
```

`make check` fails if an IP folder is missing one of these entries.

## 3. Naming

- Files, entities, modules and signals use `snake_case`. One module or entity per file, and the file name equals its name.
- Port suffixes: `_i` input, `_o` output, `_io` bidirectional.
- Active-low signals end with `_n` (before the port suffix): `rst_n_i`.
- Registered signal: `_q`. Next-state value: `_d`.
- Constants, generics and parameters use `UPPER_CASE`: `WIDTH`, `DEPTH`.
- Clock: `clk_i`. One clock per module unless the spec explains why.
- A VHDL package lives in its own file whose name ends in `_pkg` (`sync_fifo_pkg.vhd`). Package files are compiled first.

## 4. Reset

- Default: synchronous, active-low reset `rst_n_i`.
- One reset per clock domain, synchronized outside the IP.
- An asynchronous reset is allowed only in reset synchronizers and must be stated in the spec.

## 5. Handshake (valid/ready)

- A transfer happens on a rising clock edge when `valid` and `ready` are both high.
- `valid` must not depend combinationally on `ready`.
- Once `valid` is high, it stays high and the data stays stable until the transfer happens.
- Ports are named `<channel>_valid_i/o`, `<channel>_ready_o/i`, `<channel>_data_i/o`.

## 6. Parameters

- Every parameter has a documented legal range in the spec.
- Illegal values are caught by an assertion at elaboration time.

## 7. Style and lint

- VHDL-2008. No unintended latches.
- `ghdl -a --std=08` (full analysis) must pass.
- Waivers are listed in the IP's spec with a reason.

## 8. Results

Every number in `results/` comes with the exact command that reproduces it, in the same folder.
A number without a reproduction command is not accepted.

## 9. Versioning

- The repository uses SemVer. Releases are tagged `vMAJOR.MINOR.PATCH`.
- Every release has an entry in `CHANGELOG.md`.
- The README status table is updated in the same pull request as the change it reports.


## 10. Definition of done

An IP is released only when every line below is true. A line that cannot be met is listed as an
exception in the IP's `SPEC.md`, with a reason and a tracking issue.

1. **Spec frozen before RTL.** `SPEC.md` is complete and reviewed before any file in `rtl/` exists.
2. **Legal parameters only.** Every illegal parameter value is rejected by an elaboration assertion.
3. **Clean analysis.** `ghdl -a --std=08` passes on all files of the IP, in CI.
4. **Self-checking verification.** The testbench compares against a reference model (scoreboard)
   and prints `TEST PASSED` only if no check failed. No waveform inspection is needed to judge a run.
5. **Assertions.** Every protocol rule in the spec has an assertion in the testbench or the RTL.
6. **Coverage that fails the test.** Each coverage item of the verification plan is counted, and
   the test fails if one is never reached.
7. **Mutation check.** A reproducible script injects known bugs one at a time. Every mutant must be
   caught. The script and its result file are in the repository.
8. **Formal proofs, or a documented exception.** The safety properties of the spec are proven, or
   the spec says why not.
9. **Measured results.** Area and fmax come from a script in `scripts/`. Each number in `results/`
   has its reproduction command next to it.
10. **Limits written down.** The spec lists what does not work and what was not verified.
11. **Release.** CHANGELOG entry, README status table updated, CI green on `main`, tag `vX.Y.Z` pushed.
## 11. Dependencies between IPs

An IP may instantiate another IP of the library (for example `irq_ctrl` uses `reg_bank` as its
bus front end). The rules:

1. **Declared.** The dependency is listed in `scripts/ip_deps.py` (`DEPS`) and on the
   `**Dependencies:**` line at the top of the IP's `SPEC.md`, with the version of the dependency
   (`**Dependencies:** reg_bank 0.6.0`). An IP without dependencies needs no such line.
2. **Released.** The version named is the one in the dependency's `SPEC.md`, which is a released
   version. A change to the dependency is a change to its own `SPEC.md`, released on its own.
3. **RTL only, unmodified.** Only the files in the dependency's `rtl/` are used, compiled from their
   own folder: the top entity and its package. No copy, no edit, no `tb/` or `model/` file, no
   internal sub-entity.
4. **No cycle.** The dependency graph is acyclic.
5. **Compiled by the scripts.** `run_sim.py`, `mutation_check.py`, `lint.py` and the Vivado drivers
   take their file list from `ip_deps.rtl_files()`: the dependencies first, in their compile order,
   then the IP. Mutants are injected only in the IP's own files.
6. **Verified as a whole.** The IP's testbench checks the IP through its own ports, including the
   behavior that comes from the dependency. CI simulates every IP, so a change to a dependency
   reruns the tests of every IP that uses it.

`scripts/check_structure.py` checks rules 1, 2, 3 (every `entity work.X` and `use work.X` in `rtl/`
names a unit of the IP or of a declared dependency) and 4.
