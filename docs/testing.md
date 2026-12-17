# Syscheck container test suite

## Changes

|Version   |Author             |Date        |Comment                      |
|----------|-------------------|------------|-----------------------------|
| 1.0      | Henrik Andreasson | 2026-09-28 | Initial version             |


## Overview

`test/containers/` is an end-to-end test suite built on
[pytest](https://docs.pytest.org/) and
[testcontainers](https://testcontainers-python.readthedocs.io/). Every
`sc_*` check and every `related` script is run inside a throwaway Debian
container laid out like a real install (`/opt/syscheck`), and the tests assert
on the messages the script prints.

What a script talks to decides how it is tested:

| Strategy     | Used when                                                                  | Example                  |
|--------------|----------------------------------------------------------------------------|--------------------------|
| **REAL-OS**  | the script reads state the container really has (`df`, processes, syslog) | `sc_01`, `sc_07`         |
| **REAL-SVC** | the dependency has an official image (MariaDB, Redis, sshd, MinIO)        | `sc_18`, `sc_34`, `904`  |
| **MOCK-SRV** | an HTTP API whose answers the test controls                               | `sc_02`, `sc_37`         |
| **FAKE-BIN** | vendor hardware tooling that cannot be containerised (`omreport`, `lunacm`) | `sc_35`, `sc_39`       |
| **FIXTURE**  | the script parses a file (log, CRL, certificate)                          | `sc_08`, `sc_20`         |

`test/containers/PLAN.md` records the strategy chosen for each script and
`test/containers/REPORT.md` the coverage and the defects found.


## Layout

```
test/containers/
  run.sh                 entry point: creates .venv/ and runs pytest
  requirements.txt       python dependencies
  pytest.ini             pytest settings (--strict-markers)
  Dockerfile.syscheck    base image the scripts run in
  syscheck_harness.py    container lifecycle, exec helpers, log parsers, service helpers
  conftest.py            shared fixtures: syscheck, syscheck_network, mariadb_node, sshd_node
  test_sc_NN_*.py        one file per sc_ check
  test_9NN_*.py          one file per related script
  test_*.py              cross-cutting suites (syscheck.sh, shared library, packaging, ansible, ...)
  *_sample_output.txt    captured real tool output used by FAKE-BIN tests
  PLAN.md / REPORT.md    test plan, coverage and findings
```


## Running the suite

### Requirements

* Docker, reachable by the current user (`docker ps` must work).
* `python3` with `python3-venv`.
* Network access the first time, to pull `debian:trixie-slim`, `mariadb:11`,
  `redis:7` etc. and to install the python packages.

!!! note
    In the dev container the Docker engine may be missing even though the
    container is privileged. Install `docker-ce` as in
    `.devcontainer/Dockerfile` and run `.devcontainer/start-docker.sh`. A shell
    started before the `docker` group existed is not in it; use
    `sg docker -c './run.sh'` for that first session.

### Commands

`run.sh` passes all its arguments straight to pytest.

```bash
cd test/containers

./run.sh                                  # everything (~15 minutes)
./run.sh -q                               # everything, terse output
./run.sh test_sc_01_diskusage.py -v       # one script's suite
./run.sh test_sc_34_redis.py::test_a_live_server_answers_pong   # one test
./run.sh -k diskusage                     # select by keyword
./run.sh -m known_bug                     # only the open-defect tests
./run.sh -m "not slow"                    # skip suites that start extra containers
./run.sh -x --lf                          # re-run last failures, stop at the first
```

On first use `run.sh` creates `.venv/` and installs `requirements.txt`. To pick
up changed requirements, delete `.venv/` and run again.

### Reports

```bash
./run.sh --junitxml=report.xml                      # JUnit XML, for CI
./run.sh --html=report.html --self-contained-html   # standalone HTML page
```

### Reading the result

A healthy run looks like:

```
553 passed, 18 xfailed in 952.03s (0:15:52)
```

* **passed** — the script behaves as the test says it should.
* **xfailed** — an open, known defect. The test asserts the *correct*
  behaviour and is marked `xfail(strict=True)` with the defect id in the reason.
* **XPASS (strict) / failed** on an xfail test — the defect has been fixed.
  Remove the `xfail` marker and mark the defect fixed in `REPORT.md`.

### How it works

* The image is built once from `Dockerfile.syscheck` and cached by Docker.
* The repository is mounted read-only at `/src` and copied into
  `/opt/syscheck`, the same layout as an installed package. Your working tree is
  what gets tested — there is no need to build or install anything first.
* One syscheck container is started per session. Before each test the
  `syscheck` fixture calls `reset()`, which restores `config/`, `lang/`, `lib/`,
  `scripts-*/` and `related-*/` from `/src`, clears `var/last_status`, the logs,
  syslog, `/usr/local/bin` and the tmpfs mounts, and kills stray processes.
* Service containers (MariaDB, Redis, sshd, HTTP mock, OCSP responder) are
  started on a shared Docker network and addressed by container name.

Containers left over after an interrupted run can be found with
`docker ps -a` and removed with `docker rm -f`.


## Adding a test

### To an existing suite

Open the script's file (`test_sc_NN_*.py` or `test_9NN_*.py`) and add a
function whose name starts with `test_` and says what behaviour it pins:

```python
def test_error_when_usage_is_above_the_error_limit(syscheck, filled):
    syscheck.set_script_config("01", config((FS_A, 10, 5)))
    run = syscheck.run_script("sc_01_diskusage.sh")

    msg = run.only()
    assert msg.level == "E"
    assert msg.errno == "012"
```

Assert on parsed fields, not on raw output lines: those contain a date and a
hostname. Use `run.describe()` as the assertion message so a failure shows
what the script actually printed.

### A suite for a new script

1. Create `test/containers/test_sc_NN_<name>.py` (for a check) or
   `test_9NN_<name>.py` (for a related script). pytest collects any
   `test_*.py`, so nothing needs registering.
2. Start with a module docstring saying what the script does and which
   strategy (REAL-OS, REAL-SVC, ...) the suite uses and why.
3. Write a small `config(...)` helper that renders `config/NN.conf` from
   arguments, and set it per test with `syscheck.set_script_config("NN", ...)`.
   That file is sourced after `common.conf`, so it can override common settings
   too. `reset()` puts the original back afterwards.
4. Cover at least: the OK path, each WARN/ERROR path, the boundary of every
   threshold, and the dependency being absent or unreachable.
5. If the suite starts extra containers, add `pytestmark = pytest.mark.slow`.
6. Add a row for the script to `PLAN.md` and a section to `REPORT.md`.

A minimal suite:

```python
"""End-to-end tests for scripts-available/sc_19_alive.sh.

REAL-OS: the script only emits a heartbeat, so the message is the contract.
"""

from __future__ import annotations

SCRIPT = "sc_19_alive.sh"


def test_emits_a_single_heartbeat(syscheck):
    run = syscheck.run_script(SCRIPT)

    msg = run.only()
    assert msg.level == "I"
    assert msg.errno == "193"
    assert msg.text == "I'm alive", run.describe()
```

`run_script` looks in `scripts-available/` by default. Related scripts and
other files are given as a path relative to the install root:

```python
run = syscheck.run_script("related-available/917_archive_file.sh", "/tmp/src/access.log")
```

### Harness reference

`syscheck` is a `SyscheckContainer` (see `syscheck_harness.py`):

| Method                          | Purpose                                                         |
|---------------------------------|-----------------------------------------------------------------|
| `set_script_config(id, text)`   | replace `config/<id>.conf`                                      |
| `run_script(name, *args, env=)` | run with `--screen`, return a `ScriptRun`                       |
| `install_fake_bin(name, body)`  | drop an executable into `/usr/local/bin` (first on `PATH`)      |
| `start_process(name)`           | start a long-lived process, returns its pid                     |
| `free_pid()`                    | a pid not in use, for stale-pidfile cases                       |
| `fill_filesystem(mount, pct)`   | fill `/mnt/tfs_a` or `/mnt/tfs_b` to a percentage               |
| `exec(cmd)` / `bash(script)`    | run arbitrary commands; `.check()` raises on non-zero exit      |
| `write_file` / `read_file` / `file_exists` | files inside the container                           |
| `last_status()` / `file_log()` / `syslog()` | the non-screen output sinks                         |

A `ScriptRun` has `.exit_code`, `.stdout`, `.stderr`, `.messages` (each with
`level`, `errno`, `index`, `scriptid`, `scriptname`, `text`), `.levels`,
`.errnos`, `.only()` (asserts exactly one message) and `.describe()`.

Service helpers, each returning a container handle and the name to reach it by
on the test network:

| Helper                 | Starts                                              |
|------------------------|-----------------------------------------------------|
| `start_mariadb_node`   | `mariadb:11` (also the session fixture `mariadb_node`) |
| `start_redis_node`     | `redis:7` with `requirepass`                        |
| `start_sshd_node`      | key-only sshd (also the session fixture `sshd_node`) |
| `start_http_server`    | a mock HTTP server serving `{path: {status, body, delay}}`; `set_routes()` changes answers without a restart |
| `start_ocsp_responder` | a real `openssl ocsp` responder over a generated CA |

Scope a service fixture to the module when the tests only read from it, and
stop it in a `finally`:

```python
@pytest.fixture(scope="module")
def redis_node(syscheck_network):
    tc, name = start_redis_node(syscheck_network, password=PASSWORD)
    try:
        yield name
    finally:
        tc.stop()
```

Tests that need to stop or break a service should start a private one rather
than touching the shared one.

### Fake binaries

For vendor tools, install a fake that replays output:

```python
syscheck.install_fake_bin("omreport", f"cat <<'EOF'\n{FIXTURE}\nEOF\n")
```

Fixtures must come from **real** tool output where at all possible (see the
`*_sample_output.txt` files). If a fixture is reconstructed, mark it
`# UNVERIFIED SHAPE` so the gap is visible. If the script's behaviour depends on
how it calls the tool, have the fake record its argv to a file and assert on
that.

### Documenting a defect

When a test shows the script is wrong, write the test for the *correct*
behaviour and mark it:

```python
@pytest.mark.known_bug
@pytest.mark.xfail(strict=True, reason="Dnn: short description of the defect")
def test_the_behaviour_the_script_should_have(syscheck):
    ...
```

Give the defect the next free `Dnn` id and describe it in `REPORT.md`. When the
script is fixed the test XPASSes, strict mode turns that into a failure, and
the marker is removed.

### New markers or dependencies

* Markers are registered in `conftest.py` (`pytest_configure`); `pytest.ini`
  uses `--strict-markers`, so an unregistered marker is an error.
* Python packages go in `requirements.txt` (then delete `.venv/`).
* OS packages a script needs go in `Dockerfile.syscheck`; the image is rebuilt
  automatically on the next run.
* Shared fixtures go in `conftest.py`; new service helpers in
  `syscheck_harness.py`.


## Removing tests

### A single test

Delete the function. If it was an `xfail`, update the defect in `REPORT.md`
(fixed, won't fix, or gone with the script).

### Skipping instead of deleting

To keep a test but not run it, e.g. while a dependency is unavailable:

```python
@pytest.mark.skip(reason="no access to HP hardware to capture output")
```

Prefer `xfail(strict=True)` for anything that is a known defect — a skip hides
the moment it gets fixed.

### A suite, when its script is removed

When a script is deleted from syscheck, remove everything that belonged to it
in the same change. For example, deleting `sc_43_rittal_rack_sensors.sh` meant:

1. `scripts-available/sc_NN_*.sh` (or `related-available/9NN_*.sh`) and any
   link in `scripts-enabled/` / `related-enabled/`.
2. `config/NN.conf` and `lang/NN.*`.
3. The ansible role's tasks/templates/defaults for it, and its keys in
   `test_ansible_templates.py`.
4. `test/containers/test_sc_NN_*.py` and any `*_sample_output.txt` it used.
5. Harness helpers, fixtures, `Dockerfile.syscheck` packages and
   `requirements.txt` entries that **only** that suite used. Check with
   `grep -rn <helper> test/containers` before removing.
6. The script's row in `PLAN.md` (strike it through with a note) and a note in
   `REPORT.md` that its open defects went with it.
7. References in `docs/` (`syscheck-scripts.md`, `related-scripts.md`).

Then run the full suite. `test_packaging.py` checks install-wide invariants
(every script answers `--scriptid`, ids are unique, every error code used has a
description) and `test_ansible_templates.py` renders the ansible templates, so
a half-removed script tends to show up there.

```bash
./run.sh -q
```
