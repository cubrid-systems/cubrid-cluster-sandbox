---
title: A torn data page against the double write buffer, made by hand on LazyFS
category: findings
project: cluster-sandbox
summary: Nineteen runs on LazyFS that tear one heap page by hand, at 4 KiB granularity, at the instant after the double write buffer is fsynced and before the page is written home. With the first quarter new, the DWB restored the page and nothing was lost, three runs out of three; with the two middle quarters new, the DWB left the page and redo rebuilt it, three out of three. With the first and last quarters new, the page passed the DWB's only check, that the LSA at its head equals the one at its tail, recovery left it exactly as torn, and the old master restarted with no error anywhere while 427–465 rows read back with a NULL primary key and count(*) still gave every acknowledged row; only checkdb found it, three out of three. The control without a DWB lost 354–1390 rows from a sequential read, seven out of seven, with errors in the message log only. The promoted slave held every acknowledged row in all nineteen. One restart of the control did not end in two and a half hours and was not caught; six more did, and the harness now bounds that step and takes stacks. Not a verb, since the tear cannot be aimed without editing the volume by hand; two regression checks, and one engine gap recorded.
created: 2026-12-04
updated: 2026-12-04
lang: en
---

# A torn data page against the double write buffer

[`power-loss.md`](power-loss.md) left torn page writes as one thing that could
still make a power-loss verb worth having, because a SIGKILL cannot produce
them. The engine writes a 16 KiB data page with one `pwrite`, but a disk
persists it in smaller units, so a power loss in the middle of that write can
leave a page that is partly the new version and partly the old one. CUBRID's
double write buffer (DWB) is there for this case. This pass tears one heap page
in four ways and reads what restart recovery makes of it.

## What the engine predicts

Read from the develop build that was measured (`5f3a30d09`); the line numbers are
that tree's.

| Path | What it does |
|---|---|
| Flushing a block of dirty pages | writes the whole block to the DWB file (`double_write_buffer.cpp:2329`), fsyncs it (`:2341`), and only then writes each page to its home in the volume, one `fileio_write` per page, in VPID order (`:2086`) |
| The bytes written home | are the bytes the DWB got: a slot's page lies in its block's write buffer (`:1084`), and the home write passes that page |
| Restart | runs `dwb_load_and_recover_pages` before log recovery (`boot_sr.c:2408`); with no DWB file there is nothing to recover from (`double_write_buffer.cpp:3215`) |
| Which pages the DWB restores | only a page whose copy in the volume is corrupt and whose copy in the DWB is not (`double_write_buffer.cpp:3148-3176`) |
| What corrupt means | the LSA in the page's header differs from its copy in the page's last 8 bytes, the watermark (`file_io.c:11940-11947`, `file_io.h:231-236`). Nothing else is compared: a data page carries no checksum |
| Redo | skips a log record whose LSA is not above the page's header LSA (`log_recovery.c:532-538`) |

The header is in the first 4 KiB of the page and the watermark in the last, so
for a page torn at 4 KiB granularity the reading is:

| Tear | Header, watermark | DWB | Redo | Predicted |
|---|---|---|---|---|
| first quarter new | new, old: corrupt | restores the page | carries it on from the DWB's version | no loss |
| middle quarters new | old, old: sane | leaves it | replays every record after the old LSA, over the new middle | no loss, if the log since the old LSA is all there |
| first and last quarters new | new, new: sane | leaves it | skips every record up to the new LSA | the old middle stays, with nothing to say so |
| first quarter new, no DWB | new, old: corrupt | nothing to restore from | skips every record up to the new LSA | the page stays torn |

## Method

[`../../harness/powerloss.sh`](../../harness/powerloss.sh), on the pair and the
workload of `power-loss.md`: a fresh two-node pair for every run, default
settings, `/db` on LazyFS, one client committing one row per transaction on the
master for 12 s, and afterwards the acknowledged rows, the new master's rows and
the old master's rows after its own restart recovery, read standalone.

**LazyFS's `torn-op` could not aim at the page.** It tears a write chosen by
count: the k-th write to one file after the fault is registered
(`lazyfs.cpp:578-680`). A probe (`powerloss.sh probe`) showed what one checkpoint
writes to the data volume: 34 pages, in file order, from the volume header at
page 0 through catalog, index and file-table pages to the table's last heap page,
4678. Which write is the table's heap page changes with whatever else is dirty,
so a count chosen in advance tears some other page.

**So the tear is made by hand, at the one instant where that is faithful:**

1. Before the load, the catalog pages of `CREATE TABLE` are checkpointed and
   handed down to disk, so that the next checkpoint's block holds the load's
   pages.
2. During the load, LazyFS is told to crash just after the next fsync of
   `hadb_dwb` (`lazyfs::crash::timing=after::op=fsync`), and a checkpoint is
   forced (`;checkpoint`). The engine is SIGKILLed when LazyFS logs the trigger,
   as in the fsync arms of `power-loss.md`. At that instant the DWB on disk holds
   the new version of every page in the block, and no page of the block has been
   written home.
3. With LazyFS dead, [`../../harness/pageinfo.py`](../../harness/pageinfo.py)
   `tear` picks, on the backing directory, the newest heap page of the DWB that is
   newer than the volume's copy and differs from it in the middle two quarters,
   and copies the chosen quarters of the DWB's copy over the volume's. Because a
   home write writes the bytes the DWB got, that is the state a power loss in the
   middle of that page's home write leaves.

Five arms:

| Arm | Quarters of the new version on the volume | DWB file at restart |
|---|---|---|
| `dwb` | none: the crash alone | present |
| `torn-head` | 1 | present |
| `torn-middle` | 2 and 3 | present |
| `torn-ends` | 1 and 4 | present |
| `torn-head-nodwb` | 1 | removed, which is also what a server with `double_write_buffer_size=0` restarts with (`double_write_buffer.cpp:3377-3383`, `776-780`, `1178-1181`) |

The old master's restart runs with the hidden `double_write_buffer_logging`, so
its message log names each page the DWB restored
(`page = (v,p) is recovered with DWB.`, `double_write_buffer.cpp:3179`). After
the rows are read, `pageinfo.py cmp` compares the torn page, quarter by quarter,
with the two versions the tear was made from, and `cubrid checkdb` runs on the old
master.

## Results

Nineteen runs, raw in
[`../../harness/results/powerloss-torn.tsv`](../../harness/results/powerloss-torn.tsv),
[`powerloss-torn-console.txt`](../../harness/results/powerloss-torn-console.txt)
and [`powerloss-torn-nodwb-console.txt`](../../harness/results/powerloss-torn-nodwb-console.txt).
The torn page was the table's heap page 4678 in sixteen runs and 4677 in three. In
every run its old version on the volume was a page that had never been written:
type unknown, LSA `(-1,-1)` at both ends. The engine was SIGKILLed 2–4 ms after
LazyFS logged the trigger in seventeen runs, and 10 and 38 ms after it in two; its
server log holds nothing after the trigger in any run.

| Arm | Runs | Acked | New master | Old master, rows read back | DWB restored | Torn page after recovery | `checkdb` on the old master |
|---|---|---|---|---|---|---|---|
| `dwb` | 3 | 2238–2290 | = acked, 3 of 3 | = acked, 3 of 3 | nothing | sane | passes, 3 of 3 |
| `torn-head` | 3 | 2149–2276 | = acked, 3 of 3 | = acked, 3 of 3 | **the torn page**, 3 of 3 | sane | passes, 3 of 3 |
| `torn-middle` | 3 | 2189–2280 | = acked, 3 of 3 | = acked, 3 of 3 | nothing | sane | passes, 3 of 3 |
| `torn-ends` | 3 | 2234–2279 | = acked, 3 of 3 | **427, 465, 465 rows with a NULL key** | nothing | exactly as torn | **fails**, 3 of 3 |
| `torn-head-nodwb` | 7 | 947–2258 | = acked, 7 of 7 | **354–1390 rows missing** | nothing (no file) | still torn in 6, sane in 1 | **fails**, 7 of 7 |

"Sane" in the three arms that lost nothing is more than the header check: the page
ended the same way in all nine runs, matching neither version the tear was made
from in its first quarter, because redo carried it past both.

### A torn first quarter: the DWB restored the page

Three runs out of three. The restart's message log names page `(0,4678)` as
recovered with the DWB, once, and the old master then held every acknowledged
row. The `dwb` arm, the same crash with nothing torn, holds the reason the tear
matters: there the volume kept the old, sane page, the DWB left it alone, and
redo rebuilt it from the log.

### A torn middle: the DWB left the page and redo rebuilt it

Three runs out of three, as predicted. The page's header and watermark were both
the old version's, so the DWB took it as sane, and redo, starting from the old
LSA, replayed every change over the torn middle. This held because the old
version was a page that had never been written, so every change the page had
ever had was in the log after it. A torn page whose old version held rows from
before the last checkpoint was not tried.

### A torn page that keeps both ends: nothing noticed it

Three runs out of three. Both ends carried the new LSA, so the DWB took the page
as sane, and the page came out of recovery exactly as torn, which is what redo
skipping every record for it would leave (no redo trace was taken): the first and last quarters new, the two middle ones old. The
old master restarted with `Log recovery is finished` and no error in its message
log, and answered the reads without an error.

The answers were wrong. `count(*)` gave every acknowledged row, 2279, 2234 and
2244, and `SELECT i` listed that many rows too, but 427, 465 and 465 of them came
back with `i` NULL, in a column that is the table's primary key. The slot
directory, in the last quarter, was new and listed the records; the records that
lay in the two middle quarters were the old version's bytes there, all zero.

Only `checkdb` found it, in all three runs:

```
INDEX pk_t_i ON CLASS dba.t (CLASS_OID: 0|195|4). the number of OIDs in the unique
hierarchy: 2234 does not equal the number of OIDs: 2234 found in the unique B+tree
plus the number of NULLs: 465 found in the unique hierarchy for B+tree: 0|4608|4609.
```

### Without the DWB, a torn first quarter loses rows, and every page after it

Seven runs out of seven: nothing restored the page, redo by the code skipped it
because its header carried the new LSA, and a sequential read on the old master listed 354 to
1390 fewer rows than `count(*)` reported. The missing keys were not one range:
the load's rows were spread over the table's pages, and in every run the missing
ones lay between key 591 and a key within 140 of the last one acknowledged.
`checkdb` counted the index entries whose object does not exist, and in five runs
that count equals the rows missing, 714: the rows on the torn page 4678. In the
run that lost 354 it was 357.

The run that tore page 4677 lost 1390 rows, and `checkdb` counted only 676 index
entries without an object. The other 714 match what the other runs lost on page
4678, which was not torn here, and whose rows the index still reaches. A
sequential read never got to them: a heap scan finds the next page in the record
in slot 0, and when that slot cannot be read it ends the scan
(`heap_file.c:3595-3598`). The torn page's slot directory was the old version's,
empty.

This time the restart did complain, but only in its message log. The standalone
vacuum that runs at startup read the torn page's chain record and logged
`slot 0 on page 4678 of volume "/db/hadb" is not allocated` 45 times in five
runs, 365 times in the sixth, and 140 times for page 4677 in the run that tore it, with assertion failures from
`heap_page_get_vacuum_status` (`heap_file.c:24898`); then it ended, the server
came up, and the reads returned without an error. `checkdb` failed in all seven
runs, on index entries whose object does not exist and on the same unallocated
slot.

In one of the seven runs, the one whose load acknowledged only 947 rows, the torn
page was sane after recovery and matched neither version: something in recovery
or the vacuum after it changed the page again and wrote it back with a header and
a watermark that agree. From then on no check of the two LSAs, the DWB's
included, can tell that the page was ever torn.

### One restart did not end

In the first pass, the old master's standalone restart in the third
`torn-head-nodwb` run had not returned two and a half hours later. Nothing was
captured: the batch was taken for dead, and the rerun started in its place
removed its containers and run directory, which released the stuck step and left
a row read from an empty directory, deleted by hand. That run tore page 4676, the
only run to tear that page. Six later runs of the arm, the reruns 3 to 7 in the
table and one that tested the watchdog, all ended within seconds. Whether the engine or LazyFS was
stuck is not known. The harness now waits `SA_TIMEOUT` (300 s) for that step,
then writes every process's state and every thread's stack to the run's
`hang.txt` and records `old_recovered=hung`.

### The new master held every row

In all nineteen runs the promoted slave held exactly the acknowledged rows, and
nothing the client was not told about. The tear happened to the old master's
volume only; what the replica got was the log.

## What this means

**Not a verb.** The tear cannot be produced without editing a data volume by hand
with the page format in mind: LazyFS's `torn-op` chooses a write by count, and
one checkpoint writes 34 pages of the volume. And the outcome turns on which parts
of a 16 KiB write a device persists, which is the device's property, not
something the tool would choose. Whether a real device can persist both ends of a
page write and lose the middle was not measured. A device that persists the
units of a write in order leaves only prefixes, which `torn-head` covers and the
DWB handles.

**Two regression checks:**

- `powerloss.sh arm default torn-head` fails the day the DWB stops restoring a
  page whose header and watermark disagree;
- `powerloss.sh arm default torn-middle` fails the day redo stops rebuilding a
  page whose ends are old.

**One gap in the engine, recorded and not filed.** The DWB's test of a page is
that the LSA at its head equals the LSA at its tail, and nothing else
(`file_io.c:11940-11947`). A tear that keeps both ends passes it, recovery then
leaves the page as it is, and the database restarts and answers wrongly without
an error anywhere, until `checkdb`. A check over the whole page, such as a
checksum written with it, would catch that tear, and the one that redo later
writes back sane. Whether that is worth its cost depends on the hardware question
above.

**For the cluster,** the replica held every acknowledged row in every run; the
damage stayed in the old master's data. What that old master does when it
rejoins, and whether anything rebuilds its volume first, was not measured.

## Limits

One build, one host, three runs per arm and seven for the control. The tear is
made by hand at 4 KiB quarters, on one heap page per run, at the one instant
after the DWB's fsync and before any home write; tears at sector size, tears of
index or catalog pages, two torn pages at once, and a torn write of the DWB file
itself were not tried. In every run the torn page's old version was a page never
written before, because the table was created and checkpointed just before the
load; a page with older content was not tried, and that is the case on which
`torn-middle`'s repair depends. The old master was read once, standalone, and
never rejoined.

```bash
REPEATS=3 bash harness/powerloss.sh torn            # ~25 min, the five arms
for r in 3 4 5 6 7; do                              # the control's extra runs, ~8 min
  bash harness/powerloss.sh arm default torn-head-nodwb $r
done
bash harness/powerloss.sh probe                     # the pages one checkpoint writes
```
