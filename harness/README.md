# `cluster-sandbox` — N65's experiment harness

Design docs: [`../docs/`](../docs/). Roadmap pointer:
`roadmap/projects/30-graduated/N65-cluster-sandbox/`. This directory
is **not** the product. It is the Phase-0 spike the foundation §8 calls for — the
manual assembly written down once, so that the open questions can be answered by
running them instead of by reading more code.

Everything here derives from N54's WU-51b harness
(`for-plan/importdb/m5/ha51b-docker`, outside this repo), which established the container substrate:
a host-built CUBRID tree bind-mounted read-only, a writable `$CUBRID` assembled
over it out of symlinks, and a stock `ubuntu:24.04` base with no engine
dependencies to install.

## What is here

| File | What it is |
|---|---|
| `Dockerfile` | the node image — 51b's, plus `iputils-ping` (required: see findings) and `iproute2` for the fault mechanisms |
| `entrypoint.sh` | one node's HA configuration, plus `HA_PING_HOSTS` and the `createdb` sentinel |
| `lib.sh` | the four-step assembly (`cs_up`) and the fault primitives (`cs_cut` / `cs_heal`) |
| `oq9-splitbrain.sh` | OQ9 — three arms. **Answered**, see `findings/oq9-splitbrain.md` |
| `oq7-lag.sh` | OQ7 — seven phases over one cluster. **Answered**, see `findings/oq7-lag.md` |
| `failback.sh` | **G8** — the semi-automatic failback script. This is the artifact for the technical team, not a tool |
| `failback-demo.sh` | drives a cluster into a failed-over state and runs `failback.sh` against it, so "runnable" is checkable |
| `powerloss.sh` | does a power loss leave a different pair from a SIGKILL? Four arms, `{default, suppress_fsync}` × `{kill, power}`, after a `preflight` that checks the instrument; two that crash at the master's next log fsync, `fsync` (before it) and its control `fsync-after`; the same with eight clients and group commit (`group`, `group-after`) and with the slave catching up (`lag`); five that tear a data page against the double write buffer (`dwb`, `torn-*`); and a crash right after `createdb`. See `docs/findings/power-loss.md` and `docs/findings/torn-page.md` |
| `pageinfo.py` | reads CUBRID data pages straight from a volume or the DWB file, and tears one heap page by hand for the `torn-*` arms |
| `Dockerfile.lazyfs` | the node image with [LazyFS](https://github.com/dsrhaslab/lazyfs) built in, pinned to a commit |
| `entrypoint-lazyfs.sh` | mounts LazyFS at `/db` over the host directory at `/db-root`, then runs `entrypoint.sh` |
| `lazyfs-ctl.sh` | `mount`, `umount`, and `send` a `lazyfs::` command and wait for the log to confirm it |

## Running

```bash
bash oq9-splitbrain.sh A|B|C     # ~4 min per arm
bash oq7-lag.sh                  # ~7 min
bash failback.sh --db hadb --current <node> --target <node> [--auto]
bash failback-demo.sh            # ~5 min: set up the failed-over state, then run failback.sh
bash powerloss.sh preflight      # ~1 min once the images exist: is LazyFS losing what it should, and only that
REPEATS=3 bash powerloss.sh all  # ~25 min: preflight, then four arms three times each
bash powerloss.sh arm default fsync 1        # ~70 s: power loss just before the master's log fsync
bash powerloss.sh arm default fsync-after 1  # the control: just after it
REPEATS=3 bash powerloss.sh torn # ~25 min: the five DWB arms
REPEATS=3 bash powerloss.sh group  # ~14 min: group and group-after, group_commit_interval_in_msecs=20
REPEATS=3 bash powerloss.sh lag    # ~8 min: the slave catching up when the master's power goes
REPEATS=3 bash powerloss.sh createdb  # ~4 min: a crash right after createdb, kill and power
bash powerloss.sh probe          # ~1 min: which pages of the data volume one checkpoint writes
```

### `powerloss.sh` settings

Every setting is an environment variable. The defaults are the ones the findings
used.

| Variable | Default | What it does |
|---|---|---|
| `ENGINE` | `/data/cub_sys/cubrid-develop/install.out` | the CUBRID install tree mounted read-only into the nodes |
| `REPEATS` | 1 | runs per arm in the batch modes `all`, `torn`, `group`, `lag` and `createdb` |
| `LOAD_S` | 12 | seconds of load before the crash |
| `KEEP` | 0 | 1 keeps each run's database directories under `out/powerloss/` |
| `SA_TIMEOUT` | 300 | seconds the old master's standalone restart may take; past that the run records `old_recovered=hung` and writes every process's state and stack to `hang.txt` |
| `CLIENTS` | 8 | clients in the `group` arms; every other arm has one |
| `GROUP_MS` | 20 | `group_commit_interval_in_msecs` in the `group` arms; 0 is the default setting |
| `LAG_ROWS`, `LAG_STOP_S`, `LAG_NET`, `LAG_PACKS` | 60000, 8, `delay 50ms rate 20mbit`, 3 | the `lag` arm: filler rows of 250 bytes, how long the slave's `copylogdb` is stopped, the slowed outgoing link of the master, and the DELAY packs to see before the crash is armed |
| `LOAD_SLEEP` | unset | seconds each client pauses after a row, for one commit a second |
| `PL_CONF_EXTRA` | unset | more settings, `name=value` separated by spaces, on both nodes |
| `PL_CONF_N1`, `PL_CONF_N2` | unset | the same, on the master or the slave only |
| `SAMPLE_N2` | 0 | 1 samples the slave's `max(i)` every 0.2 s into the run's `n2-samples.txt`; with `acked.t` it gives each row's apply delay |
| `GDB_APPLIER` | 0 | 1 attaches gdb from the host to the slave's `applylogdb` and logs its state at every `la_change_state` once the master is dead, into `applier-gdb.txt`. Needs gdb on the host, and works because the node processes run as the host user's uid |
| `RES`, `RES_TORN`, `RES_GROUP`, `RES_LAG`, `RES_CREATEDB` | `results/powerloss*.tsv` | the TSV each kind of arm appends its row to |

The applier probe in `docs/findings/power-loss.md` is one of the `kill` arms with
these set:

```bash
GDB_APPLIER=1 SAMPLE_N2=1 LOAD_SLEEP=1 PL_CONF_N2=group_commit_interval_in_msecs=20 \
  KEEP=1 RES=/tmp/applier.tsv bash powerloss.sh arm default kill 81
```

`powerloss.sh` runs its nodes with `--device /dev/fuse`, `--cap-add=SYS_ADMIN` and
`--security-opt apparmor=unconfined` as well, because the engine's database
directory is a FUSE mount inside the container. No other script here needs them.

Each script builds its own network and containers and removes them on exit.
Artifacts land under `out/`.

The node containers need `--cap-add=NET_ADMIN` and `--init`, and both are
requirements for the eventual provisioner rather than harness shortcuts.
`NET_ADMIN` because both fault mechanisms (`ip route add blackhole`,
`tc qdisc netem`) are route/qdisc operations. `--init` because without a reaping
PID 1, `cubrid heartbeat stop` never returns — see the requirements below.

## Requirements this harness has already produced

- **The partition verb must operate at route level, not interface level.**
  `docker network disconnect` cannot express "cut the peer but keep the ping host",
  and that distinction is the whole of OQ9.
- **`ping` belongs in the image.** `hb_check_ping` shells out to it; without it,
  every master demotes itself on any heartbeat loss.
- **Seeding must wait for a `createdb` completion signal, not for
  `databases.txt`.** The entry appears first, and copying then produces a slave
  that cannot recover.
- **A replication monitor needs a master-side reference.** `db_ha_apply_info` is
  written by `applylogdb`, so it cannot report a stall of the process writing it,
  and during a copy stall the lag it reports *falls*. See `findings/oq7-lag.md`.
- **`cubrid applyinfo -L` is the copied-log path, not the database directory**,
  and the error for getting it wrong also covers "catalog is empty".
- **The container needs a reaping PID 1 (`--init`).** `us_hb_deactivate` polls
  "is any `cub_server` still running" on a one-second sleep
  (`util_service.c:3995-4004`), and a zombie `cub_server` answers yes forever.
  Without an init process, `cubrid heartbeat stop` does all of its work — the
  master log says *Command execution: deactivate. Success.*, the peer is
  promoted — and then hangs in `hrtimer_nanosleep` indefinitely. Measured
  2026-08-27 at five minutes before it was killed.
- **Anything driving the switch must be bounded and judge by roles, not by exit
  status.** Following from the above: the command's return says nothing useful.
