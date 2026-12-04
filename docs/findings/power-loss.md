---
title: A power loss against a process kill, measured on LazyFS
category: findings
project: cluster-sandbox
summary: Twenty-three runs on LazyFS, so that a power loss drops what was written and not fsynced. With default settings a power loss at a random moment left the same pair a SIGKILL did, six runs out of six, and a power loss aimed at the instant after the master wrote its log and before it fsynced it — the engine's SIGKILL sent 2–3 ms after LazyFS logged the trigger, with nothing in the server log after it — left the client, the new master and the old master holding exactly the same rows, eight runs out of eight, while a control crashed just after the fsync left the old master one unacknowledged row ahead, three out of three. That fits the code's sender, which packs unflushed pages but sends them only once the flush completes; the runs do not observe the sender itself. With the hidden suppress_fsync set, a SIGKILL still lost nothing, and a power loss left an old master that recovered without an error to the state before the workload, missing every one of 2165, 1900 and 2065 acknowledged commits that its own replica held. A power-loss verb is not worth its cost for default settings; the two default arms are worth keeping as regression checks.
created: 2026-12-04
updated: 2026-12-04
lang: en
---

# A power loss against a process kill

[`../design/04-faults.md`](../design/04-faults.md) §2 splits a graceful stop from
a crash because CUBRID flushes on one and not on the other. A crash has always
meant `node kill`, which is SIGKILL, and SIGKILL leaves the kernel's page cache
standing: whatever the engine wrote and did not fsync is still there when the
node comes back. A power loss takes that too.

So the question was whether the tool needs a third way to stop a node. Nothing
inside a container can drop the page cache for one node only, but a filesystem
that keeps unsynced data itself can drop its own. That is
[LazyFS](https://github.com/dsrhaslab/lazyfs): a FUSE filesystem whose cache is
the only copy of anything not yet fsynced, and whose `lazyfs::clear-cache`
discards it.

## What the engine predicts

Read from the develop build that was measured, 2026-09-02 (`5f3a30d09`); the line
numbers are that tree's.

| Path | What it does |
|---|---|
| A commit | waits for the log flush, with `log_async_commit` off, its default (`log_page_buffer.c:4021-4023`, `system_parameter.c:2811`) |
| The master's log flush | fsyncs the active log (`log_page_buffer.c:3715`), and only then advances `nxio_lsa` (`:3804`) |
| What the master sends the slave | it **packs** everything up to `eof_lsa` (`log_writer.c:2361`), pages at or past `nxio_lsa` included, marking those "not flushed yet" (`:2442-2444`); then, in its usual `FETCH` state, it **waits for the flush to complete** before it sends them (`:2731-2738`) |
| A flush whose fsync fails | ends in `logpb_fatal_error` without signalling that the flush completed (`log_page_buffer.c:3925-3931`) |
| `copylogdb` | fsyncs what it wrote before it asks for more (`log_writer.c:1111`) |

So with default settings an acknowledged commit should survive a power loss of
either node, and the slave should never hold log its master's disk lacks; only
the master's power was cut here. The second half has one exception in reading:
a sender serving a slave that has fallen behind is in the `DELAY` state, which
packs under the log critical section rather than waiting for a flush
(`log_writer.c:2705-2711`). That state was not exercised.

One hidden parameter takes the fsync away. `suppress_fsync=N` puts two gates in
front of the active log's fsync:

- **The flush path asks once.** It calls `fileio_synchronize` only when its own
  counter is a multiple of N, and that counter advances only inside that branch
  (`log_page_buffer.c:3711-3720`). For any N of 2 or more it asks on the first
  flush and never again. The one exception is a flush that completes a record
  split across pages, which asks again with no counter of its own (`:3778`).
- **Every fsync the server asks for passes one time in N.** `fileio_synchronize`
  returns without syncing unless a process-wide counter says otherwise
  (`file_io.c:4426-4450`, `4474`). That gate covers every volume and the double
  write buffer, and the engine's own checkpoint goes through it as well: its
  `fileio_synchronize_all` syncs each volume with `fileio_synchronize`
  (`file_io.c:4588`, `4624`).

`nxio_lsa` advances either way. That is the arm in which a power loss should
differ from a kill.

## Method

[`../../harness/powerloss.sh`](../../harness/powerloss.sh). A fresh two-node pair
for every run, `ha_copy_sync_mode` left unset (every node then runs `sync`), 128
MB data and 64 MB log volumes, and `/db` on LazyFS (commit `3edad01`, 1 GB cache)
over the host directory. A client commits one row per transaction on the master
for 12 s, and the master is crashed in mid-stream. Four arms:

| | kill | power |
|---|---|---|
| **default** | SIGKILL, then `cache-checkpoint` | SIGKILL, then `clear-cache` |
| **suppress** (`suppress_fsync=100` on both nodes) | the same | the same |

The two crash shapes differ in that one step. Both SIGKILL every engine process
first, so nothing writes after the moment of the crash. Then `kill` hands the
cache down, because the kernel would write a page cache back after a process
crash, and `power` discards it. Both then unmount and remount LazyFS, so the
kernel's own FUSE page cache cannot serve pages LazyFS has dropped.

Two more arms aim the power loss at one instant instead of a random one: the
master's next fsync of `hadb_lgat`, which LazyFS is told to crash at
(`lazyfs::crash::timing=…::op=fsync`). LazyFS then reports what is unsynced and
SIGKILLs itself (`lazyfs.cpp:97-165`), and the engine's fsync is left with
nobody to answer it.

| Arm | The crash | What it is for |
|---|---|---|
| **default / fsync** | `timing=before`: the log pages are written and not yet durable | the instant at which a slave could hold log its master's disk lacks |
| **default / fsync-after** | `timing=after`: LazyFS has synced them, the engine has not been told | the control: the commit being flushed is durable on the master and was never sent, so the old master should hold a row the new master lacks |

A real power loss stops the engine and its disk together. A watcher inside the
node, started and confirmed running before the crash is sent, takes the engine's
pids beforehand and SIGKILLs them the moment LazyFS logs the trigger. Every run
records both times. Both arms run with default settings only; with
`suppress_fsync` that fsync does not come.

Three sets of rows are compared afterwards: the rows whose commit **returned to
the client**, the rows on the **new master** (the promoted slave), and the rows on
the **old master** after its own restart recovery. The old master is read
standalone (`csql -S`) with `ha_mode` off, so that it neither rejoins nor gets
rebuilt before it is read. Both reads take `count(*)` first. On the new master a
read whose count and listed rows disagree is retried, and a run without two
valid reads that agree is void. On the old master a disagreement is recorded as
`old_recovered=no`, which no run of this pass showed.

Everything before the client starts is handed down to disk on both nodes with
`cache-checkpoint`, so the unsynced window is the workload's alone.

A run is **void** and not recorded when the crash step leaves an engine process
alive or `/db` will not unmount, when the slave never becomes active, or when
the pair does not form, and in the fsync arms when the crash does not fire. Two
runs of the four-arm pass did not form a pair (below), and were rerun; none of
the cited fsync runs was void.

**The instrument was checked before it was trusted.** A preflight writes 4096
bytes in eight ways, drops the cache and remounts:

| Write | Expected | Got |
|---|---|---|
| plain `write` | lost | 0 |
| `fsync` / `fdatasync` | kept | 4096 / 4096 |
| `O_SYNC` / `O_DSYNC` | kept | 4096 / 4096 |
| `fsync`, then rewritten in place without one | the synced version | 4096 bytes of the synced version |
| plain, then `cache-checkpoint` | kept | 4096 |
| plain, then an unmount only | lost | 0 |

A fault filesystem that dropped a durable write would report losses the engine
had a right not to suffer. The in-place row matters because that is how the
active log is written.

## Results

Twelve runs, raw in
[`../../harness/results/powerloss.tsv`](../../harness/results/powerloss.tsv) and
[`powerloss-console.txt`](../../harness/results/powerloss-console.txt).
*Failover* runs from the start of the crash step, so it includes the cache step
and the remount, until the slave reported `active`.

| Arm | Acked | Failover | Acked, missing on the new master | Acked, missing on the old master | Old master's recovery redid | Unsynced on the master at the crash |
|---|---|---|---|---|---|---|
| default / kill | 2079, 1632, 2098 | 9, 8, 9 s | 0, 0, 0 | 0, 0, 0 | 87, 68, 87 pages | 0.59–0.92 MB, in `hadb_lgar_t` only |
| default / power | 1504, 1998, 2108 | 9, 7, 8 s | 0, 0, 0 | 0, 0, 0 | 62, 84, 87 pages | 0.51–0.92 MB, in `hadb_lgar_t` only |
| suppress / kill | 755, 2379, 2216 | 8, 10, 8 s | 0, 0, 0 | 0, 0, 0 | 31, 98, 91 pages | 0.97–3.16 MB, in `hadb_lgar_t` and `hadb_lgat` |
| suppress / power | 2165, 1900, 2065 | 9, 10, 9 s | 0, 0, 0 | **2165, 1900, 2065** | **2, 2, 2 pages** | 2.47–2.90 MB, in `hadb_lgar_t` and `hadb_lgat` |

Every old master recovered without an error. The LazyFS cache stood at about
31.7% in every run, so no write went straight to disk because the cache was full,
which would have hidden a loss (`lazyfs.cpp:1172-1180`).

Two earlier passes, with the script before the guards described at the end (4
runs and 12), came out the same way on acknowledged commits in every run; one of
them also held the row described under *What was not observed*. Their data is not
committed.

### With default settings, a power loss lost nothing a kill did not

Six runs out of six: every acknowledged commit is on both nodes, and the old
master's recovery redid 62–87 log pages, as a kill's did. At the moment of the
crash the active log held **no** unsynced bytes. The one file that did was
`hadb_lgar_t`, the background archiving file, and recovery succeeded without it.

That is the commit path's promise, measured on the master: an acknowledged
commit had been made durable there, and was present on the slave, which was
never crashed. A power loss at a random moment says nothing about the one
instant at which a slave could be ahead of its master's disk. The next arm aims
at it.

### At the instant before the master's fsync, the slave held nothing the master lost

Eleven runs, raw in
[`../../harness/results/powerloss-fsync.tsv`](../../harness/results/powerloss-fsync.tsv) and
[`powerloss-fsync-console.txt`](../../harness/results/powerloss-fsync-console.txt).

| Arm | Acked | Failover | New master | Old master | Engine killed after the trigger | `hadb_lgat` unsynced at the crash | Old master's recovery redid |
|---|---|---|---|---|---|---|---|
| default / fsync | 1897–2411 | 7–10 s | = acked, 8 of 8 | = acked, 8 of 8 | 2–3 ms, 8 of 8 | 16 KB, 8 of 8 | 77–99 pages |
| default / fsync-after (control) | 2284–2391 | 7–9 s | = acked, 3 of 3 | **acked + 1**, 3 of 3 | 2–3 ms, 3 of 3 | none | 94–99 pages |

**The control did what it is for.** With the crash after LazyFS synced the page,
the old master held exactly one row that neither the client nor the new master
had, in all three runs: a commit made durable on the master, never acknowledged
and never sent. So there was a commit in flight at the fsync the crash met, and
the harness sees a difference between the nodes when there is one.

**At the instant before the fsync, the three sets were the same rows**, eight
runs out of eight: no acknowledged commit missing anywhere, nothing on the new
master that the old master lacked, and nothing the other way. The crash met the
instant it was aimed at: LazyFS reported one 16 KB log page of `hadb_lgat`
written and not fsynced each time. And the engine went with its disk, as nearly
as the harness can make it: the watcher sent its SIGKILL 2–3 ms after LazyFS
logged the trigger, and the server log holds nothing at or after the trigger in
any run, neither the failed fsync nor a `LOG FATAL ERROR`. That is consistent
with an engine that died still waiting in the fsync; no stack was taken to show
it.

By the control's measure, the commit being flushed at that instant is on neither
node, and the client was never told it committed. Why it never reached the slave
is the code reading, which these runs are consistent with and do not observe: the
sender had packed those pages and waits for the flush to complete before it sends
them (`log_writer.c:2731-2738`, `2765`), and the flush never completed. A power
loss at this instant left the same pair a kill does.

These runs do not show which state the sender was in. The slave's lag was not
recorded; with one client in sync mode it is expected to keep up, so the sender
is expected to be in `FETCH` rather than `DELAY`, but that is not measured.

### With `suppress_fsync`, a power loss leaves a master far behind its own replica

Three runs out of three. The old master came back, said
`Log recovery is finished`, and held **none** of the rows committed during the
workload, while the new master held all of them. Its recovery redid two log pages
and seventy-odd records, against 31–98 pages in every other run. Recovery started
from the checkpoint at page 171, as it did in all twelve runs, and found the log
ending right after it. Nothing in what the engine printed says that anything was
lost.

The kill arm with the same setting lost nothing, though up to 3.16 MB of the
active log was unsynced when it crashed, because a page cache that survives
writes it back.

The slave was not crashed, so it held every acknowledged commit, and the
cluster lost none. What the power loss took is the old master's own history,
2000-odd commits of it. What that old master does when it rejoins was not
measured.

How far back such a loss reaches is set by the last fsync of the log that got
through both gates. In these runs that was nothing during the workload: in all
six suppress runs, kill and power alike, the unsynced part of `hadb_lgat` began
at the same 4 KB block, 692. What bounded the loss was the harness's own
`cache-checkpoint` before the workload, which made the state at page 171
durable. In a deployment the bound would be whichever
fsync of the log happened to pass the process-wide gate, the engine's checkpoint
included, and this run cannot say how far back that is. Whether anyone runs with
this parameter is not known; it is hidden.

### `createdb` returns with two files unsynced

In all twelve runs, the report LazyFS gives right after `createdb` returned named
232 bytes: 93 in `hadb_vinf` and 139 in `hadb_lginf`. Both are written through
stdio with no fsync (`log_page_buffer.c:4524`, `4700-4714`). What a power loss at
that moment does to the new database was not tested.

### What was not observed

The old master never held a row the new master lacked in this pass. One earlier,
uncommitted run did: one row, committed on the master and never acknowledged.
Sync replication promises only acknowledged commits, and kept that promise in
every run.

## What this means for the tool

**Not a verb yet.** With default settings `power` and `kill` gave the same pair,
at a random moment and at the one instant aimed at, so a verb would be a second
name for one outcome. And it costs every node in the
cluster `--device /dev/fuse`, `CAP_SYS_ADMIN` and `apparmor=unconfined` on top of
`NET_ADMIN`, and puts all its I/O through user space, which timing measurements
such as [`switchover-threshold.md`](switchover-threshold.md) must not share.

**It is two regression checks.** No other test here can see either, because a
kill keeps what a power loss takes:

- `powerloss.sh arm default power` fails the day an acknowledged commit stops
  surviving a power loss of the master;
- `powerloss.sh arm default fsync` is meant to fail the day a slave can hold a
  commit its master's disk never got, such as if the sender stopped waiting for
  the flush. Its control shows less than that. `fsync-after` proves a commit is
  in flight at that fsync and that the harness sees a one-row difference between
  the nodes, but the difference it shows runs the other way, the old master
  ahead. Whether this arm would catch a slave ahead also depends on such a sender
  getting its pages out before the master's fsync, which was not measured.

**What could still make it a verb**, none of which was run:

- a slave that has fallen behind, so that the sender runs in its `DELAY` state;
- torn page writes against the double write buffer (LazyFS `torn-op`), which
  SIGKILL cannot produce at all;
- a power loss right after `createdb`, while `hadb_vinf` is unsynced.

`docs/requirements/` holds no field case about power loss or fsync. A case from
the tracker would move any of these up.

## What the harness got wrong first

- **`pkill -f` matched its own shell.** The crash ran as
  `sh -c "pkill -f /work/load.sh; pkill …"`, the first `pkill` killed the `sh`
  whose command line contained its pattern, and the second never ran. The engine
  lived on while its cache was cleared under it, and the run reported an old
  master that could not start. The pattern is `[/]work/load.sh` now, and a crash
  step that leaves an engine process alive, or a `/db` that will not unmount,
  voids the run.
- **An unmount drops the LazyFS cache.** `lfs_destroy` writes nothing back, so a
  kill has to checkpoint before it remounts or it is a power loss by another
  name. The preflight's last row exists for this.
- **A full cache writes through.** With no free page, LazyFS `pwrite`s to the
  backing file, and that data survives a `clear-cache` unsynced. Every run
  records the cache's usage for this reason.
- **The slave could start before it was configured.** Twice, both times when the
  master's `createdb` took two seconds, the slave's `heartbeat start` answered
  `The server was not configured for HA.` That line was read from its log before
  the reruns overwrote the run directories, so no committed file shows it. The
  likeliest cause is that it started before its entrypoint had written
  `ha.conf`. Setup now waits until both entrypoints report their configuration;
  the two void runs were rerun and formed a pair. In the first fsync pass one
  master then never reported its configuration within 60 s, and its container was
  gone before anyone looked; setup now prints the container's state and log when
  that happens. The cause of that one is not known, and it did not recur.
- **`paramdump` does not print hidden parameters**, so it cannot show
  `suppress_fsync` in force. The crash report does: `hadb_lgat` carries unsynced
  bytes in the suppress arms and in no other.
- **`csql -t -N` prints nothing for an empty result**, and nothing is also what a
  failure that wrote only to `csql.err` looks like. Both nodes are read with
  `count(*)` first.
- **The first write-up read the code wrongly in three places**, and a review
  against the source caught them: it said the master sends only flushed pages,
  that `suppress_fsync` meant one fsync and no more, and that the volume
  information file is opened `O_SYNC`. The measurements did not change; the
  explanations above are the corrected ones.
- **The second write-up overcorrected one of them.** Having found that the
  sender packs unflushed pages, it said the sender *sends* them, and called the
  instant before the master's fsync a window in which the slave could get ahead.
  Reading on found the wait for the flush, and the fsync arm measured the
  instant.
- **The engine outlived its filesystem, twice over.** The first watcher waited
  for LazyFS to disappear and was itself started by a `docker exec` that could
  lose the race to the crash: in its eight runs the engine reached
  `LOG FATAL ERROR` up to about 0.7 s after LazyFS was killed. The second started
  first and acted on the trigger line, but killed with `pkill -f`, which reads
  every process's command line and can wait on one stuck in a FUSE request: in
  its two trial runs the engine still logged its failed fsync 38 and 53 ms after
  the trigger (read from those runs' logs before their directories were reused,
  so no committed file shows it). The third kills pids taken
  beforehand. Those first eight runs gave the same rows as the final ones; they
  are not cited, because they did not test what a power loss is.
- **Without a control, "the same rows" could not be told from "nothing was in
  flight".** The `fsync-after` arm is that control.

## Limits

One build, one host (docker 29.9.3), three repeats per arm, eight for the fsync
arm and three for its control. In the fsync arms the engine's SIGKILL is sent
2–3 ms after LazyFS logs the trigger, not at the same instant; the engine logged
nothing in that time. The fsync arms aim at one client's commit under a light load;
a slave that has fallen behind, and several commits flushed together, were not
tried. Sync copy mode only;
`semisync` delays `copylogdb`'s flush by up to a second (`log_writer.c:1522`),
but those pages are in process memory, so a kill loses them as well and LazyFS
adds nothing there. A single-row autocommit workload of about 60–210 commits a
second. The old master was read once, standalone, and never rejoined.

```bash
REPEATS=3 bash harness/powerloss.sh all     # ~25 min, preflight included
for r in 1 2 3 4 5 6 7 8; do                # ~10 min
  RES=harness/results/powerloss-fsync.tsv bash harness/powerloss.sh arm default fsync $r
done
for r in 1 2 3; do                          # the control, ~4 min
  RES=harness/results/powerloss-fsync.tsv bash harness/powerloss.sh arm default fsync-after $r
done
```
