# Syscheck as a container side-car - plan

## Changes

|Version   |Author             |Date        |Comment                      |
|----------|-------------------|------------|-----------------------------|
| 0.1      | Henrik Andreasson | 2026-10-09 | Initial plan                |


## Summary

The syscheck core is plain bash and most outputs already go over the network, so it can run as a side-car without major changes.
The work is in packaging, scheduling, configuration, output, and selecting which checks make sense.
About half of the checks assume they run on the host and either need pod-level support or do not belong in a pod at all.


## 1. Runtime image

The existing `Dockerfile` is a build/test image (gcc, ruby, fpm). A side-car needs a separate, small runtime image, e.g. `Dockerfile.sidecar`:

* Base: `debian:stable-slim`
* Packages used by the scripts:
    * `bash`
    * `util-linux` (`getopt`, `logger`)
    * `procps` (`ps`, used by `lib/proc_checker.sh`)
    * `curl` or `wget` (whichever `CHECKTOOL` is set to)
    * `openssl`
    * `mariadb-client` (checks 12/18/38 and the backup scripts)
    * `python3` (`lib/cmp_dates.py`)
    * `jq` if needed
* Copy the repo to `/opt/syscheck` and set `ENV SYSCHECK_HOME=/opt/syscheck`


## 2. Scheduling

There is no cron in the container. `syscheck.sh` runs once and exits, so something has to call it periodically:

* Simplest: an `entrypoint.sh` running `while true; do syscheck.sh; sleep "$SYSCHECK_INTERVAL"; done`
* If related scripts also need their own schedules (backups etc.): use `supercronic` with a crontab
* On Kubernetes 1.29+: run it as a native side-car (an `initContainer` with `restartPolicy: Always`) so it starts before the app and stops after it


## 3. Configuration

* `config/*.conf` are sourced shell files with hard-coded values, and `common.conf` can hold passwords.
  Mount them from a ConfigMap and a Secret.
* Better: convert the values to the `${VAR:-default}` form (some already use it, e.g. `EJBCA_HOME`) so they can be set with environment variables.
* `scripts-enabled/` is a directory of symlinks. The entrypoint should build those symlinks from an environment variable, e.g. `SYSCHECK_ENABLED="02 08 10 19 44"`.


## 4. Writable paths

syscheck writes to several places. Point them at an `emptyDir` so the root filesystem can be read-only:

* `$SYSCHECK_HOME/var/` (`last_status`, `syscheck-on-hold`)
* `/tmp` (e.g. `/tmp/ejbcahealth.log` in sc_02)
* `/var/tmp/syscheck2.log`
* `/var/log/syscheck-logbook.log`

Ideally move `var/` out of `SYSCHECK_HOME` via a new setting, so code and config can be mounted read-only.


## 5. Output

There is no syslog daemon in the container, so the `logger` call in `lib/printlogmess.sh` has nowhere to go (no `/dev/log`). Options:

* Container logs (best fit): set `SENDTOSYSLOG=0`, `PRINTTOSCREEN=1` and `PRINTTOSCREEN_OUTPUTTYPE=JSON`.
  Screen output already goes to stderr, so it ends up in `kubectl logs` where Fluent Bit or Vector can pick it up.
  It would be cleaner to add an explicit `PRINTTOSTDOUT` setting rather than reuse the `-s` screen mode.
* Remote syslog: let `logger` send directly to a server with `logger -n host -P 514 -T`. Needs a small change in `printlogmess.sh`.
* Icinga or OP5 HTTP: already works unchanged.
* Log file: write to a file on a shared volume and run a log-shipper side-car next to it.


## 6. Host identity

The `HOSTNAME` field in the output comes from `hostname` (`lib/printlogmess.sh`), which in Kubernetes is the pod name and changes on every redeploy.
Make it overridable, e.g. `HOST=${SYSCHECK_HOSTNAME:-$(hostname)}`, and set it from the Downward API or to a stable name.


## 7. Which checks make sense

A side-car shares the app's network namespace, so `localhost` reaches the main container.
It does **not** share processes or the filesystem by default.

| Category | Scripts | Notes |
|---|---|---|
| Work as is (network) | 02 ejbca, 08 CRL, 10 OCSP, 18 sqlselect, 19 alive, 33 healthchecker, 34 redis, 37 jnlp, 38 mysql connections, 44 cert from webserver | Set `EJBCA_HOSTNAME=localhost` etc. |
| Need pod changes | 07, 12, 15, 16, 30, 40 (process checks via `proc_checker.sh`) | Need `shareProcessNamespace: true`, and checking by process name since the pid files live in the app container's filesystem |
| | 01 diskusage | Only sees volumes mounted into the side-car, so mount the same PVCs |
| | 20 errors in EJBCA log | Needs the log directory on a shared volume |
| | 03 memory | Reads node-wide `/proc/meminfo`, which is misleading. Should read the pod cgroup values (`memory.current` / `memory.max`) instead |
| Do not belong in a pod | 04/05 PC/SC, 06/14/35 RAID, 31/36 HP/Dell health, 09 firewall, 17 NTP, 28 VIP | Node or infrastructure concerns: use a DaemonSet or regular node monitoring |
| Related scripts | 904/931/938/941 backups | Work over the network, but are better run as a Kubernetes `CronJob` than in a side-car |
| | 909-912 VIP/CA activation, 920/942 restore | Not applicable, or should be one-off Jobs |


## 8. Security

* Verify that no enabled check needs root, then run with `runAsNonRoot` and drop all capabilities.
* DB passwords and SSH keys (906/915) come from Secrets, not files baked into the image.
* Add a liveness probe that checks `var/last_status` has been updated recently, so a stuck loop gets restarted.


## Suggested minimum

1. A runtime Dockerfile plus an entrypoint that builds `scripts-enabled/` from an environment variable and runs the loop.
2. A stdout/JSON output option and an overridable hostname.
3. A configurable writable var path.
4. A sample pod spec under `misc/` with the side-car, `emptyDir` volumes, a ConfigMap and Secret, and optional `shareProcessNamespace`.
5. A docs page listing which checks are supported in a side-car.


## Alternative

If only the network checks are needed, a Kubernetes `CronJob` that calls the service is simpler than a side-car and needs no changes to the app's pod.
