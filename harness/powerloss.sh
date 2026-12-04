#!/bin/bash
# Does a power loss leave a different cluster from a process kill?
#
# docs/design/04-faults.md §2 splits a graceful stop from a crash because CUBRID
# flushes on one and not the other. A crash here has always meant SIGKILL, and
# SIGKILL leaves the kernel's page cache standing: whatever the engine wrote and
# never fsynced is still there when the node comes back. A power loss takes that
# too. Nothing in a container can produce the difference except a filesystem
# that holds the unsynced data itself, which is what LazyFS is: /db is a FUSE
# mount whose cache is the only copy of anything not yet fsynced.
#
# Reading the engine (develop 5f3a30d09, the default ENGINE), with default
# settings:
#   the master's log flush fsyncs the active log (log_page_buffer.c:3715) and
#     only then advances nxio_lsa (3804)
#   copylogdb fsyncs what it wrote before it asks for more (log_writer.c:1111)
#   the sender packs up to eof_lsa, pages at or past nxio_lsa included
#     (log_writer.c:2361, 2442-2444), but in its usual FETCH state it sends
#     them only once the flush has completed (2731-2738)
# so an acknowledged commit should survive on both nodes, and the slave should
# never hold log its master's disk lacks.
#
# One hidden parameter takes the fsync away. suppress_fsync=N puts two gates in
# front of the active log's fsync. The flush path asks only when its own counter
# is a multiple of N, and that counter advances only when it asks
# (log_page_buffer.c:3711-3720), so it asks once and never again -- except a
# flush that completes a record split across pages, which asks with no counter
# of its own (3778). And every
# fsync the server asks for, on any volume, passes fileio_synchronize's
# process-wide gate one time in N (file_io.c:4426-4450, 4474). That is the arm
# a power loss should separate from a kill. docs/findings/power-loss.md has what
# it showed.
#
# Four arms, a fresh pair each: {default, suppress} x {kill, power}. A client
# commits one row per transaction on the master and the master is crashed
# mid-stream. Then three sets of rows are compared:
#   acked       rows whose commit returned to the client
#   new master  what the promoted slave holds
#   old master  what the crashed node holds after its own restart recovery, read
#               standalone so that it neither rejoins nor gets rebuilt first
#
# The two crash shapes differ in one step and nothing else:
#   kill   SIGKILL every engine process, then lazyfs::cache-checkpoint -- the
#          page cache survives a process crash, and the kernel writes it back
#   power  SIGKILL every engine process, then lazyfs::clear-cache
# Both then unmount and remount LazyFS. An unmount drops the cache (lfs_destroy
# writes nothing back), which is why `kill` has to checkpoint first, and a
# remount is the one way to be sure the kernel's FUSE page cache is not still
# serving pages LazyFS dropped.
#
# Two more shapes aim the power loss at one instant instead of a random one, the
# master's next fsync of its active log (pl_crash_at_fsync):
#   fsync        before it: the pages are written and not yet durable
#   fsync-after  after LazyFS synced them, before the engine heard: the control
# Default settings only: with suppress_fsync that fsync does not come.
# `fsync` asks whether the slave can hold log its master lost. The sender packs
# pages during the flush, but in its usual state it waits for the flush to
# complete before it sends them (log_writer.c:2731-2738), so the reading is no.
# `fsync-after` should leave the in-flight commit on the old master alone.
#
# Five more aim at the double write buffer with a data page torn by hand
# (pl_tear; pageinfo.py says why the tear is faithful). The crash comes just
# after the DWB is fsynced at a forced checkpoint, before any page is written
# home, and then one heap page gets some 4 KiB quarters of its new version:
#   dwb               no tear: the crash alone
#   torn-head         quarter 1: header new, watermark old, so the DWB restores it
#   torn-middle       quarters 2,3: both ends old, so the DWB leaves it to redo
#   torn-ends         quarters 1,4: both ends new, so the DWB's one check passes
#   torn-head-nodwb   torn-head with the DWB file removed: the control
# `probe` shows which pages a checkpoint writes, which is why LazyFS's own
# torn-op, which picks a write by count, could not be aimed at one page.
# docs/findings/torn-page.md has what they showed.
#
# Two more ask the fsync arms' question with eight clients committing at once
# ($CLIENTS), so that the flush the crash interrupts carries several commits. On
# its own a commit wakes the log flush thread at once (log_page_buffer.c:
# 4024-4028), and with one csql process per row the commits rarely meet; with
# group_commit_interval_in_msecs ($GROUP_MS, 20) they wait for the thread's next
# round instead, and one flush takes all that came in it:
#   group        before the master's log fsync
#   group-after  after it: the control, whose old master should be ahead by the
#                commits that flush made durable
#
# And one asks it with the slave behind, which puts the sender in its DELAY
# state: it packs under the log critical section instead of waiting for the
# flush (log_writer.c:2705-2711), and the flush holds that section through its
# fsync (log_page_buffer.c:3267), so the reading is still no. pl_lag says how the
# slave is put behind.
#   lag          before the master's log fsync, with the sender seen in DELAY
#
# `createdb` is the last: one node, a power loss (or a kill, its control) right
# after createdb returns, which leaves hadb_vinf and hadb_lginf unsynced; then a
# standalone restart that changes and reads the database, and checkdb.
#
# Everything before the client starts is checkpointed on both nodes, so the
# unsynced window is the workload's and nothing else's. What createdb left
# unsynced is reported before that checkpoint, because it is a finding of its own.
#
# The instrument is checked before it is trusted. `preflight` shows that a plain
# write is lost; that an fsync, an fdatasync, an O_SYNC and an O_DSYNC write are
# not; and that a synced page rewritten without a sync comes back as the synced
# version, which is how the log is written. A fault filesystem that dropped any
# of the durable kinds would report losses the engine had a right not to suffer.
#
#   bash harness/powerloss.sh preflight
#   bash harness/powerloss.sh arm default|suppress kill|power [run]
#   bash harness/powerloss.sh arm default fsync|fsync-after [run]   # one instant
#   bash harness/powerloss.sh arm default dwb|torn-head|torn-middle|torn-ends|torn-head-nodwb [run]
#   bash harness/powerloss.sh probe            # the pages one checkpoint writes
#   bash harness/powerloss.sh all              # preflight, then the four arms
#   bash harness/powerloss.sh torn             # the five DWB arms, REPEATS times
#   bash harness/powerloss.sh group            # group and group-after, REPEATS times
#   bash harness/powerloss.sh lag              # lag, REPEATS times
#   bash harness/powerloss.sh createdb [kill|power [run]]   # REPEATS x both by default
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ENGINE=${ENGINE:-/data/cub_sys/cubrid-develop/install.out}
N1=${N1:-pl-n1}
N2=${N2:-pl-n2}
# shellcheck source=lib.sh
source "$HERE/lib.sh"
LZIMAGE=${LZIMAGE:-cubrid-n65-lazyfs:local}
NET=${NET:-pl-net}
OUT=${OUT:-$HERE/out/powerloss}
RES=${RES:-$HERE/results/powerloss.tsv}
LOAD_S=${LOAD_S:-12}
SUPPRESS=${SUPPRESS:-100}
MEM=${MEM:-3g}
REPEATS=${REPEATS:-1}
KEEP=${KEEP:-0}
SA_TIMEOUT=${SA_TIMEOUT:-300}
LAG_ROWS=${LAG_ROWS:-60000}
LAG_PACKS=${LAG_PACKS:-3}
LAG_STOP_S=${LAG_STOP_S:-8}
LAG_NET=${LAG_NET:-delay 50ms rate 20mbit}

pl_build () {
  cs_build || return
  docker build -q -t "$LZIMAGE" -f "$HERE/Dockerfile.lazyfs" --build-arg BASE="$IMAGE" \
    --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" "$HERE" >/dev/null
}

# What FUSE needs in a container, over cs_launch: the device, CAP_SYS_ADMIN for
# mount(2), and no AppArmor profile, because docker's default one denies mount.
pl_launch () {
  local c=$1 role=$2 work=$3
  mkdir -p "$work/$c/db"
  docker run -d --name "$c" --hostname "$c" --network "$NET" \
    --init --cap-add=NET_ADMIN \
    --cap-add=SYS_ADMIN --device /dev/fuse --security-opt apparmor=unconfined \
    --memory "$MEM" \
    -v "$ENGINE":/opt/cubrid-ro:ro -v "$work":/work -v "$work/$c/db":/db-root \
    -e HA_NODES="$N1:$N2" -e HA_DBS="$DB" -e ROLE="$role" \
    -e CUBRID_DATABASES=/db -e DBVOL=128M -e LOGVOL=64M --shm-size=1g \
    "$LZIMAGE" node >/dev/null
}

lz () { local c=$1; shift; docker exec "$c" lazyfs-ctl "$@"; }
REPORT_DONE='total number of bytes un-fsynced|all data blocks are synced'

# hb_state <node> -- registered_and_active / registered_and_standby / empty
hb_state () {
  cs_ex "$1" "cubrid heartbeat status 2>/dev/null | grep -o 'registered_and_[a-z_]*' | head -1" 2>/dev/null | tr -d '\r\n '
}

# ids reads csql -t -N output and keeps the lines that are one integer.
ids () { grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' | tr -d ' \t\r' | sort; }

pl_up () {
  local work=$1 suppress=$2 i
  docker network create "$NET" >/dev/null 2>&1
  pl_launch "$N1" master "$work"
  pl_launch "$N2" slave "$work"
  # Both entrypoints must have written their configuration before anything runs
  # against it. Twice in twelve runs, both when the master's createdb finished in
  # two seconds, the slave's heartbeat start answered "The server was not
  # configured for HA." -- most likely because its ha.conf was not written yet.
  for c in "$N1" "$N2"; do
    for i in $(seq 1 60); do docker logs "$c" 2>&1 | grep -q "^== $c: " && break; sleep 1; done
    if ! docker logs "$c" 2>&1 | grep -q "^== $c: "; then
      echo "!! $c never configured itself; its container says:"
      docker ps -a --filter "name=^$c\$" --format '   | state: {{.Status}}'
      docker logs "$c" 2>&1 | tail -8 | sed 's/^/   | /'
      docker exec "$c" tail -5 /lazyfs/mount.out 2>/dev/null | sed 's/^/   | mount.out: /'
      return 1
    fi
  done
  for i in $(seq 1 120); do [ -e "$work/$N1/db/.createdb-done" ] && break; sleep 2; done
  if [ ! -e "$work/$N1/db/.createdb-done" ]; then
    echo "!! createdb did not finish on $N1"; docker logs "$N1" 2>&1 | tail -15 | sed 's/^/   /'
    return 1
  fi
  echo "   createdb done after $((i * 2))s"

  # The slave is seeded from the master's backing directory, which holds only
  # what LazyFS has passed down. Report first, then checkpoint, then copy.
  lz "$N1" send unsynced-data-report "$REPORT_DONE" > "$work/createdb-unsynced.log"
  grep -oE "total number of bytes un-fsynced: [0-9]+|all data blocks are synced" \
    "$work/createdb-unsynced.log" | sed 's/^/   createdb left: /'
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null || return 1
  cs_ex "$N2" "cp -a /work/$N1/db/${DB}* /work/$N2/db/ && rm -f /work/$N2/db/${DB}_lgat__lock && \
    cp /work/$N1/db/databases.txt /work/$N2/db/databases.txt" || return 1

  if [ "$suppress" = suppress ]; then
    for c in "$N1" "$N2"; do
      cs_ex "$c" "echo suppress_fsync=$SUPPRESS >> /work/$c/cubrid/conf/ha.conf"
    done
  fi
  # An arm that needs more settings puts them in PL_CONF, space-separated, and
  # they go on both nodes; PL_CONF_EXTRA adds to it from the environment, and
  # PL_CONF_N1 and PL_CONF_N2 put settings on the master or the slave only.
  if [ -n "${PL_CONF:-}" ]; then
    for c in "$N1" "$N2"; do
      cs_ex "$c" "printf '%s\\n' $PL_CONF >> /work/$c/cubrid/conf/ha.conf"
    done
  fi
  [ -z "${PL_CONF_N1:-}" ] || cs_ex "$N1" "printf '%s\\n' $PL_CONF_N1 >> /work/$N1/cubrid/conf/ha.conf"
  [ -z "${PL_CONF_N2:-}" ] || cs_ex "$N2" "printf '%s\\n' $PL_CONF_N2 >> /work/$N2/cubrid/conf/ha.conf"

  ( cs_ex "$N1" "cubrid heartbeat start" > "$work/hb-$N1.log" 2>&1 ) &
  ( cs_ex "$N2" "cubrid heartbeat start" > "$work/hb-$N2.log" 2>&1 ) &
  wait
  local st="" st2=""
  for i in $(seq 1 60); do
    st=$(hb_state "$N1"); st2=$(hb_state "$N2")
    [ "$st" = registered_and_active ] && [ "$st2" = registered_and_standby ] && break
    sleep 2
  done
  echo "   $N1 ${st:-<none>}   $N2 ${st2:-<none>}   after $((i * 2))s"
  [ "$st" = registered_and_active ] && [ "$st2" = registered_and_standby ]
}

pl_down () {
  local work=$1
  docker rm -f "$N1" "$N2" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  [ "$KEEP" = 1 ] || rm -rf "$work/$N1/db" "$work/$N2/db"
}

# The load and every engine process, in one shell. '[/]work' and not '/work':
# pkill -f matches command lines, and the sh -c running it has the pattern in
# its own. The first draft killed that shell before the second pkill ran, so the
# engine lived on while its cache was cleared under it, and the run reported a
# recovery failure it had caused.
KILL_ENGINE="pkill -KILL -f '[/]work/load.sh'; pkill -KILL -x 'cub_.*|csql'"

# pl_kill_engine <node> -- SIGKILL, then wait until nothing of the engine is left
pl_kill_engine () {
  local c=$1 alive=1
  docker exec -u 0 "$c" sh -c "$KILL_ENGINE"
  for _ in $(seq 100); do
    docker exec "$c" pgrep -x 'cub_.*|csql' >/dev/null || { alive=0; break; }
    sleep 0.1
  done
  if [ "$alive" = 1 ]; then
    echo "!! engine processes outlived SIGKILL on $c:"
    docker exec "$c" ps -eo pid,stat,comm | sed 's/^/   | /'
    return 1
  fi
}

# pl_crash <node> kill|power <workdir>
pl_crash () {
  local c=$1 shape=$2 work=$3
  pl_kill_engine "$c" || return 1
  # With every writer dead, this is exactly what a power loss would take --
  # provided the cache never filled. A full cache passes writes straight down to
  # the backing file (lazyfs.cpp:1172-1180), and those survive a clear-cache
  # unsynced, so a run with a full cache under-reports and has to say so.
  lz "$c" send display-cache-usage 'cache usage' | grep -oE 'is [0-9.]+%' | grep -oE '[0-9.]+' \
    > "$work/cache-usage.txt"
  lz "$c" send unsynced-data-report "$REPORT_DONE" > "$work/crash-unsynced.log"
  case $shape in
    kill)  lz "$c" send cache-checkpoint 'checkpoint is done' >/dev/null ;;
    power) lz "$c" send clear-cache 'cache is cleared' >/dev/null ;;
  esac || return 1
  if ! lz "$c" umount; then
    echo "!! /db is still in use on $c:"
    docker exec -u 0 "$c" sh -c 'ls -l /proc/[0-9]*/cwd /proc/[0-9]*/fd/* 2>/dev/null | grep -- "-> /db"' | sed 's/^/   | /'
    return 1
  fi
  lz "$c" mount
}

# pl_crash_at_fsync <node> <workdir> before|after [file-regex [action]] -- a
# power loss at one chosen instant: the node's next fsync of a file, by default
# its active log. The action, if given, runs in the background once the fault is
# armed, for a file nothing would fsync otherwise. LazyFS is left dead and
# detached; the caller mounts it again.
#
#   before  the pages are written and not yet durable: the instant at which a
#           slave could hold log its master's disk lacks
#   after   LazyFS has synced them and the engine has not been told: the
#           in-flight commit is durable on the master and was never sent. This
#           is the control -- it shows there is a commit in flight at that fsync,
#           and that the harness sees a difference between the nodes when there
#           is one.
#
# LazyFS does it: a crash fault reports what is unsynced and SIGKILLs LazyFS
# (lazyfs.cpp:97-165), and the engine's fsync is left with nobody to answer it.
# A real power loss stops both at once, so a watcher inside the node
# SIGKILLs the engine when LazyFS logs the trigger -- about a millisecond before
# LazyFS kills itself -- rather than after it is gone. The first version waited
# for LazyFS to disappear, was itself started by a docker exec that could lose the
# race to the crash, and left the engine running for 50-700 ms on its error path.
pl_crash_at_fsync () {
  local c=$1 work=$2 timing=$3 rgx=${4:-db-root/${DB}_lgat\$} action=${5:-} n fired=0
  lz "$c" send display-cache-usage 'cache usage' | grep -oE 'is [0-9.]+%' | grep -oE '[0-9.]+' \
    > "$work/cache-usage.txt"
  n=$(docker exec "$c" sh -c 'wc -l < /lazyfs/lazyfs.log')
  docker exec "$c" rm -f /lazyfs/watch.ready /lazyfs/watch.done /lazyfs/watch.killed
  # The engine's pids are taken before the crash and killed by number. pkill -f
  # reads every process's cmdline, which can wait on a process stuck in a FUSE
  # request; the second version did that, and the engine reached its error path
  # 40-50 ms after the trigger. The time of the kill is kept, to be compared with
  # LazyFS's own time for the trigger.
  docker exec -d -u 0 "$c" sh -c "pids=\$(pgrep -d ' ' -x 'cub_.*|csql'); touch /lazyfs/watch.ready
    until tail -n +$((n + 1)) /lazyfs/lazyfs.log | grep -q 'Triggered fault condition'; do sleep 0.002; done
    kill -9 \$pids; date '+%H:%M:%S.%3N' > /lazyfs/watch.killed; $KILL_ENGINE; touch /lazyfs/watch.done"
  for _ in $(seq 100); do docker exec "$c" test -e /lazyfs/watch.ready && break; sleep 0.1; done
  docker exec "$c" test -e /lazyfs/watch.ready || { echo "!! the watcher never started"; return 1; }
  # from_rgx is matched as .*<rgx>.*, so the anchor is what keeps out the copy
  # the master's own copylogdb keeps of its peer's log, hadb_<peer>/hadb_lgat.
  if ! lz "$c" send "crash::timing=$timing::op=fsync::from_rgx=$rgx" \
       'crash: from regex path' >/dev/null; then
    docker exec -u 0 "$c" pkill -f '[T]riggered fault condition'; return 1
  fi
  [ -n "$action" ] && { ( "$action" "$c" > "$work/action.out" 2>&1 ) & }
  for _ in $(seq 150); do docker exec "$c" test -e /lazyfs/watch.done && { fired=1; break; }; sleep 0.1; done
  docker exec "$c" sh -c "tail -n +$((n + 1)) /lazyfs/lazyfs.log" > "$work/crash-unsynced.log"
  docker exec "$c" cat /lazyfs/watch.killed > "$work/engine-killed-at.txt" 2>/dev/null
  if [ "$fired" = 0 ] || ! grep -q "Triggered fault condition (op=fsync,timing=$timing)" "$work/crash-unsynced.log"; then
    echo "!! the crash fault did not fire within 15 s"
    docker exec -u 0 "$c" pkill -f '[T]riggered fault condition'; pl_kill_engine "$c"; return 1
  fi
  for _ in $(seq 50); do docker exec "$c" pgrep -x lazyfs >/dev/null || break; sleep 0.1; done
  pl_kill_engine "$c" || return 1
  # LazyFS is gone and its mount is dead: detach it. The caller mounts afresh over
  # whatever reached the backing directory.
  docker exec "$c" fusermount3 -uz /db || { echo "!! the dead LazyFS mount would not detach"; return 1; }
}

# pl_start_load <workdir> [clients] -- one row per transaction on the master,
# from each of [clients] (1) clients at once, in the background; the pid is left
# in LOADPID. Client c inserts c*10000000+1, +2, ... A row is acked when csql
# returned 0 and printed no ERROR; it is written to /work, which is not under
# LazyFS, one line per row, so concurrent clients append whole lines, and again
# with the time it was acked to acked.t. LOAD_SLEEP, if set, is a pause in
# seconds after each row.
pl_start_load () {
  local work=$1 clients=${2:-1}
  cat > "$work/load.sh" <<'LOAD'
#!/bin/bash
base=$(( ${2:-0} * 10000000 )) i=0
while :; do
  i=$((i + 1))
  out=$(csql -u dba -t -N -c "INSERT INTO t VALUES ($((base + i)))" "$1" 2>&1) || break
  case "$out" in *ERROR*) break ;; esac
  echo "$((base + i))" >> /work/acked
  echo "$((base + i)) $EPOCHREALTIME" >> /work/acked.t
  [ -n "${3:-}" ] && sleep "$3"
done
LOAD
  : > "$work/acked"
  ( cs_ex "$N1" "for c in \$(seq 0 $((clients - 1))); do bash /work/load.sh $DB \$c ${LOAD_SLEEP:-} & done; wait" \
      >/dev/null 2>&1 ) &
  LOADPID=$!
}

# pl_checkpoint <node> -- a checkpoint now, which flushes every dirty data page.
# Left to itself the server checkpoints every six minutes (checkpoint_interval,
# system_parameter.c), so a twelve-second load writes no data page at all.
pl_checkpoint () {
  cs_ex "$1" "echo ';checkpoint' | csql --sysadm -u dba $DB" 2>&1
}

# pl_hang_report <node> <workdir> -- what the node's processes are doing, for a
# step that did not end, into <workdir>/hang.txt: state, kernel wait channel and
# CPU time twice, 5 s apart, which tells a loop from a wait; then every thread's
# stack of csql, cub_server and lazyfs. gdb runs on the host, which works because
# the node's processes run as uid 1000, as this shell does, and ptrace_scope is 0.
# It reads the node's files through /proc/<pid>/root; the engine's libraries are
# symlinks to /opt/cubrid-ro, which the host resolves against its own root, so
# they are looked up again by name in $ENGINE.
pl_hang_report () {
  local c=$1 out=$2/hang.txt pid
  { date -u +%T.%N
    docker top "$c" -eo pid,stat,wchan:32,time,etime,args
    sleep 5
    date -u +%T.%N
    docker top "$c" -eo pid,stat,wchan:32,time,etime,args
  } > "$out" 2>&1
  for pid in $(docker top "$c" -eo pid,comm | awk '$2 == "csql" || $2 == "cub_server" || $2 == "lazyfs" {print $1}'); do
    echo "== gdb -p $pid" >> "$out"
    timeout 120 gdb -batch -nx -ex 'set debuginfod enabled off' -ex "set sysroot /proc/$pid/root" \
      -ex "set solib-search-path $ENGINE/lib:$ENGINE/cci/lib" -ex "file /proc/$pid/exe" -ex "attach $pid" \
      -ex 'info threads' -ex 'thread apply all bt' >> "$out" 2>&1
  done
}

# probe -- which pages of the data volume a checkpoint writes, in file order. The
# torn arms tear the first write to the volume after they arm the fault, and this
# is what that write can be.
pl_probe () {
  local work="$OUT/probe"
  pl_down "$work" 2>/dev/null
  rm -rf "$work"; mkdir -p "$work"
  pl_up "$work" default || { pl_down "$work"; return 1; }
  cs_ex "$N1" "csql -u dba -t -N -c 'CREATE TABLE t (i INT PRIMARY KEY)' $DB" >/dev/null 2>&1
  pl_start_load "$work"
  sleep "$LOAD_S"
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
  cp "$work/$N1/db/$DB" "$work/before"
  echo "   checkpoint: $(pl_checkpoint "$N1" | tr '\n' ' ')"
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
  cp "$work/$N1/db/$DB" "$work/after"
  echo "   $(wc -l < "$work/acked") rows acked; pages the checkpoint wrote:"
  python3 -I "$HERE/pageinfo.py" diff "$work/before" "$work/after" | sed 's/^/   /'
  pl_kill_engine "$N1"
  pl_down "$work"
}

# pl_tear <workdir> <quarters|none> <nodwb 0|1> -- with LazyFS dead, on the
# master's backing directory: tear one heap page from the DWB's own copy of it
# (pageinfo.py says why that copy is what the home write would have written).
# nodwb then takes the DWB file away, and restart recovers nothing from a DWB
# that does not exist (double_write_buffer.cpp:3215). A server running without a
# DWB has no file to recover from either: its first boot recovers from the one
# createdb made and destroys it, and a DWB of size 0 makes no new one
# (double_write_buffer.cpp:3377-3383, 776-780, 1178-1181). The torn volume is then the state a power loss
# leaves in such a server too, because a home write is a home write with or
# without a DWB before it.
pl_tear () {
  local work=$1 quarters=$2 nodwb=$3 db="$work/$N1/db"
  cp "$db/${DB}_dwb" "$work/dwb.copy" || return 1
  python3 -I "$HERE/pageinfo.py" tear "$db/$DB" "$db/${DB}_dwb" "$quarters" "$work" > "$work/tear.txt"
  local rc=$?
  sed 's/^/   /' "$work/tear.txt"
  [ "$rc" = 0 ] || return 1
  if [ "$nodwb" = 1 ]; then rm -f "$db/${DB}_dwb" && echo "   ${DB}_dwb removed"; fi
  return 0
}

# pl_packs -- the sender's packs in a server log on stdin, one "HH:MM:SS.mmm
# status" line each. debug_log_writer prints the writer entry's status at every
# pack (log_writer.c:2472-2473): 1 FETCH, 3 DELAY (log_writer.h:131-138).
pl_packs () {
  awk '/^Time: /{t=$3} /logwr_pack_log_pages,/{p=1} p && /status\(/{
    match($0, /status\([0-9]+\)/); print t, substr($0, RSTART + 7, RLENGTH - 8); p=0}'
}

# pl_lag <workdir> -- put the slave behind, then let it catch up. Its copylogdb
# is stopped for $LAG_STOP_S s, longer than ha_copy_log_timeout (5 s): the
# sender then gives up waiting for its reply (log_writer.c:2775-2786) and the
# master goes on without it, here with $LAG_ROWS rows of 250 bytes on top of the
# load: under 255 bytes, which the engine would compress and which then hardly
# grow the log (object_representation.h:1395). The master's outgoing link is
# slowed ($LAG_NET), so that catching up takes seconds, and the copylogdb is let
# go. It comes back as a new writer entry, which starts in DELAY
# (log_writer.c:2161), and is sent at most 128 pages a pack
# (LOGWR_COPY_LOG_BUFFER_NPAGES). Returns once the master's server log shows
# $LAG_PACKS DELAY packs after the resume, so that the crash comes with the slave
# part of the way through, and leaves the time of the resume in
# lag-resumed-at.txt.
pl_lag () {
  local work=$1 log t0 mark i
  log=$(ls -t "$work/$N1"/cubrid/log/server/"${DB}"_*.err 2>/dev/null | head -1)
  [ -n "$log" ] || { echo "!! no server log on $N1"; return 1; }
  t0=$(date +%s)
  cs_ex "$N2" "pkill -STOP -f '[c]ub_admin copylogdb'" || { echo "!! no copylogdb to stop on $N2"; return 1; }
  cs_ex "$N1" "csql -u dba -c \"INSERT INTO f SELECT REPEAT('x', 250) FROM db_class a, db_class b, db_class c LIMIT $LAG_ROWS\" $DB" \
    > "$work/filler.out" 2>&1
  echo "   $N2's copylogdb stopped; $(grep -oE '[0-9]+ rows? affected' "$work/filler.out" || echo 'no filler rows')" \
    "after $(( $(date +%s) - t0 ))s"
  while [ $(( $(date +%s) - t0 )) -lt "$LAG_STOP_S" ]; do sleep 0.2; done
  # shellcheck disable=SC2086
  docker exec -u 0 "$N1" tc qdisc add dev eth0 root netem $LAG_NET || return 1
  mark=$(wc -l < "$log")
  docker exec "$N1" date -u '+%H:%M:%S.%3N' > "$work/lag-resumed-at.txt"
  cs_ex "$N2" "pkill -CONT -f '[c]ub_admin copylogdb'"
  for i in $(seq 1 100); do
    [ "$(tail -n +"$((mark + 1))" "$log" | pl_packs | grep -c ' 3$')" -ge "$LAG_PACKS" ] && {
      echo "   resumed after $(( $(date +%s) - t0 ))s; $LAG_PACKS DELAY packs $((i / 10)).$((i % 10))s later"
      return 0; }
    sleep 0.1
  done
  echo "!! fewer than $LAG_PACKS DELAY packs within 10 s of the resume"; return 1
}

# run_arm <default|suppress> <shape> [run]
#   kill | power | fsync | fsync-after   above
#   dwb               power loss just after the DWB is fsynced at a checkpoint,
#                     before any home write: the procedure the torn arms share,
#                     with nothing torn
#   torn-head         that, and one heap page torn with only its first quarter
#                     new: header LSA new, watermark old, so the DWB should see
#                     it and restore it
#   torn-ends         first and last quarters new: both LSAs new, so the page
#                     passes as sane and the DWB leaves it, and redo then skips
#                     it, because its LSA says it already holds every change
#   torn-middle       the two middle quarters new: both LSAs old, so the DWB
#                     leaves this one too, but redo starts from the old LSA and
#                     should rebuild the page over it
#   torn-head-nodwb   torn-head with no DWB to recover from: the control, which
#                     shows what the tear does when nothing repairs it
#   group             fsync with $CLIENTS (8) clients committing at once and
#                     group_commit_interval_in_msecs=$GROUP_MS (20), so that the
#                     flush the crash interrupts carries several commits
#   group-after       its control: the old master should be ahead by the commits
#                     that flush made durable, which says how many it carried
#   lag               fsync with the slave catching up, its sender in DELAY
run_arm () {
  local suppress=$1 shape=$2 run=${3:-1}
  local arm="$suppress-$shape" work="$OUT/$suppress-$shape-$run" i
  local tear=none nodwb=0 res=$RES clients=1 PL_CONF="${PL_CONF_EXTRA:-}"
  case "$suppress-$shape" in
    suppress-fsync*|suppress-group*|suppress-lag|suppress-dwb|suppress-torn-*)
      echo "!! $arm: the instant this arm crashes at is an fsync, and suppress_fsync takes it away"
      return 2 ;;
  esac
  case $shape in
    torn-head)       tear=1 ;;
    torn-ends)       tear=1,4 ;;
    torn-middle)     tear=2,3 ;;
    torn-head-nodwb) tear=1 nodwb=1 ;;
  esac
  case $shape in dwb|torn-*) res=${RES_TORN:-$HERE/results/powerloss-torn.tsv} ;; esac
  case $shape in group*)
    res=${RES_GROUP:-$HERE/results/powerloss-group.tsv} clients=${CLIENTS:-8}
    PL_CONF="group_commit_interval_in_msecs=${GROUP_MS:-20}${PL_CONF_EXTRA:+ $PL_CONF_EXTRA}" ;;
  esac
  case $shape in lag) res=${RES_LAG:-$HERE/results/powerloss-lag.tsv} PL_CONF="debug_log_writer=yes" ;; esac
  echo "== $arm run $run"
  pl_down "$work" 2>/dev/null
  rm -rf "$work"; mkdir -p "$work"
  if ! pl_up "$work" "$suppress"; then
    echo "!! the pair did not form; see $work"; pl_down "$work"; return 1
  fi
  # paramdump does not print hidden parameters, so it cannot show suppress_fsync
  # in force. The crash report can: hadb_lgat carries unsynced bytes in the
  # suppress arms and in no other.

  local last=t
  cs_ex "$N1" "csql -u dba -t -N -c 'CREATE TABLE t (i INT PRIMARY KEY)' $DB" >/dev/null 2>&1
  case $shape in lag)
    cs_ex "$N1" "csql -u dba -t -N -c 'CREATE TABLE f (s VARCHAR(4000))' $DB" >/dev/null 2>&1; last=f ;;
  esac
  local applied=0
  for i in $(seq 1 30); do
    cs_ex "$N2" "csql -u dba -t -N -c 'SELECT count(*) FROM $last' $DB" 2>/dev/null | ids | grep -qx 0 &&
      { applied=1; break; }
    sleep 1
  done
  # Once in thirty-odd runs the slave's applylogdb, which always fails its first
  # mount of the copied log, never started after it; the slave then cannot leave
  # to-be-active at failover, and the run used to be voided only there.
  if [ "$applied" = 0 ]; then
    echo "!! $N2 never applied the CREATE TABLE; this run is void"
    tail -3 "$work/$N2/cubrid/log/${DB}@localhost_applylogdb_${DB}_$N1.err" 2>/dev/null | sed 's/^/   | /'
    pl_down "$work"; return 1
  fi
  # The torn arms want the block that the crash checkpoint writes to hold the
  # load's pages and not CREATE TABLE's catalog pages, so those go to disk first.
  case $shape in dwb|torn-*) pl_checkpoint "$N1" >/dev/null ;; esac
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
  lz "$N2" send cache-checkpoint 'checkpoint is done' >/dev/null

  pl_start_load "$work" "$clients"
  local loadpid=$LOADPID
  # SAMPLE_N2=1: what the slave has applied, every 0.2 s, until the node goes.
  [ "${SAMPLE_N2:-0}" = 1 ] && ( cs_ex "$N2" "while :; do echo \$EPOCHREALTIME \$(csql -u dba -t -N \
      -c 'SELECT max(i) FROM t' $DB 2>/dev/null | tr -d ' '); sleep 0.2; done" > "$work/n2-samples.txt" 2>&1 & )
  [ "${GDB_APPLIER:-0}" = 1 ] && pl_gdb_applier "$work"
  sleep "$LOAD_S"
  echo "   $(wc -l < "$work/acked") rows acked; crashing $N1 ($shape)"
  local t0; t0=$(date +%s)
  local crashed=0
  case $shape in
    fsync)       pl_crash_at_fsync "$N1" "$work" before && lz "$N1" mount && crashed=1 ;;
    fsync-after) pl_crash_at_fsync "$N1" "$work" after && lz "$N1" mount && crashed=1 ;;
    group)       pl_crash_at_fsync "$N1" "$work" before && lz "$N1" mount && crashed=1 ;;
    group-after) pl_crash_at_fsync "$N1" "$work" after && lz "$N1" mount && crashed=1 ;;
    lag)         pl_lag "$work" && pl_crash_at_fsync "$N1" "$work" before && lz "$N1" mount && crashed=1 ;;
    dwb|torn-*)  pl_crash_at_fsync "$N1" "$work" after "db-root/${DB}_dwb\$" pl_checkpoint &&
                   pl_tear "$work" "$tear" "$nodwb" && lz "$N1" mount && crashed=1 ;;
    *)           pl_crash "$N1" "$shape" "$work" && crashed=1 ;;
  esac
  if [ "$crashed" = 0 ]; then
    echo "!! the crash step failed, so this run is void and is not recorded"
    pl_down "$work"; return 1
  fi
  wait "$loadpid" 2>/dev/null
  case $shape in fsync*|group*|lag|dwb|torn-*)
    # Whether the engine got as far as its error path before the watcher killed
    # it. If it died with its filesystem it never saw the fsync fail, and its log
    # has neither the failed fsync (file_io.c:4499) nor the LOG FATAL ERROR.
    grep -hE 'file_io.c, line 4499|LOG FATAL ERROR' "$work/$N1"/cubrid/log/server/*.err 2>/dev/null \
      > "$work/server-fatal.txt"
    echo "   LazyFS triggered at $(grep -m1 'Triggered fault condition' "$work/crash-unsynced.log" | grep -oE '[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+')," \
      "the engine was killed at $(cat "$work/engine-killed-at.txt" 2>/dev/null)"
    echo "   $N1's server logged after the crash: $(awk 'END{print NR}' "$work/server-fatal.txt") line(s)" \
      "$(grep -o 'LOG FATAL ERROR.*' "$work/server-fatal.txt" | tail -1)"
  esac

  local failover_s="-"
  for i in $(seq 1 120); do
    [ "$(cs_short_mode "$N2")" = active ] && { failover_s=$(( $(date +%s) - t0 )); break; }
    sleep 1
  done
  echo "   $N2 active after ${failover_s}s (from the start of the crash step)"
  if [ "$failover_s" = "-" ]; then
    echo "!! $N2 never became active, so there is no new master to read; this run is void"
    pl_down "$work"; return 1
  fi

  # The applier may still be draining what it copied: read until two valid reads
  # agree. count(*) comes first for the reason given for the old master below --
  # an empty read and a failed one look alike -- and an empty n2.ids would record
  # every acked row as missing on the new master.
  local prev="" cur="" n2_ok=no n2_count
  for i in $(seq 1 20); do
    cs_ex "$N2" "csql -u dba -t -N -c 'SELECT count(*) FROM t; SELECT i FROM t' $DB 2>&1" > "$work/n2.out"
    n2_count=$(grep -m1 -E '^[[:space:]]*[0-9]+[[:space:]]*$' "$work/n2.out" | tr -d ' \t\r')
    grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' "$work/n2.out" | tail -n +2 | tr -d ' \t\r' | sort > "$work/n2.ids"
    cur=$(wc -l < "$work/n2.ids")
    if [ -n "$n2_count" ] && [ "$n2_count" = "$cur" ] && ! grep -q ERROR "$work/n2.out"; then
      [ "$cur" = "$prev" ] && { n2_ok=yes; break; }
      prev=$cur
    fi
    sleep 3
  done
  if [ "$n2_ok" != yes ]; then
    echo "!! the new master gave no two valid reads that agree; this run is void"
    sed 's/^/   | /' "$work/n2.out" | head -5
    pl_down "$work"; return 1
  fi

  # The old master, standalone and without ha_mode: restart recovery runs in
  # this process and nothing replicates into it first. count(*) comes first
  # because csql -t -N prints nothing for an empty result, and nothing is also
  # what a failure that wrote only to csql.err looks like. It runs in its own
  # directory so that csql.err holds this recovery and not the load's.
  # /work is this run's directory, so /work/sa is $work/sa.
  # In the torn arms the DWB says which pages it restores: the hidden
  # double_write_buffer_logging prints "page = (v,p) is recovered with DWB."
  # (double_write_buffer.cpp:3179) to the message log, here sa/csql.err.
  case $shape in dwb|torn-*)
    cs_ex "$N1" "echo double_write_buffer_logging=yes >> /work/$N1/cubrid/conf/base.conf" ;;
  esac
  # One of these once ran for two and a half hours, in torn-head-nodwb, and left
  # nothing to say why: it is waited for $SA_TIMEOUT s, and then looked at before
  # it is killed, and the run is recorded with old_recovered=hung.
  cs_ex "$N1" "mkdir -p /work/sa && cd /work/sa && CUBRID_CONF_FILE=/work/$N1/cubrid/conf/base.conf \
    csql -S -u dba -t -N -c 'SELECT count(*) FROM t; SELECT i FROM t' $DB 2>&1" \
    > "$work/n1-standalone.out" &
  local sapid=$! waited=0 hung=0
  while kill -0 "$sapid" 2>/dev/null; do
    [ "$waited" -ge "$SA_TIMEOUT" ] && { hung=1; break; }
    sleep 1; waited=$((waited + 1))
  done
  if [ "$hung" = 1 ]; then
    echo "!! the old master's standalone csql had not ended after ${SA_TIMEOUT}s; see $work/hang.txt"
    pl_hang_report "$N1" "$work"
    cs_ex "$N1" "pkill -9 -x csql" >/dev/null 2>&1
  fi
  wait "$sapid" 2>/dev/null
  local n1_ok=no n1_count
  n1_count=$(grep -m1 -E '^[[:space:]]*[0-9]+[[:space:]]*$' "$work/n1-standalone.out" | tr -d ' \t\r')
  [ -n "$n1_count" ] && ! grep -q ERROR "$work/n1-standalone.out" && n1_ok=yes
  [ "$hung" = 1 ] && n1_ok=hung
  # every integer line after the first is a row; the first is the count
  grep -E '^[[:space:]]*[0-9]+[[:space:]]*$' "$work/n1-standalone.out" | tail -n +2 | tr -d ' \t\r' | sort > "$work/n1.ids"
  # Where the old master's recovery says its log ended: the checkpoint it writes
  # at the end of recovery lands on the first page after it.
  local n1_ckpt
  n1_ckpt=$(grep -oE 'checkpoint page id: [0-9]+' "$work/sa/csql.err" 2>/dev/null | tail -1 | grep -oE '[0-9]+')
  sort "$work/acked" > "$work/acked.ids"

  local acked n2 n1 miss2 miss1 n2_not_n1 n1_not_n2 unsynced files
  acked=$(wc -l < "$work/acked.ids")
  n2=$(wc -l < "$work/n2.ids")
  n1=$(wc -l < "$work/n1.ids")
  miss2=$(comm -23 "$work/acked.ids" "$work/n2.ids" | wc -l)
  miss1=$(comm -23 "$work/acked.ids" "$work/n1.ids" | wc -l)
  n2_not_n1=$(comm -23 "$work/n2.ids" "$work/n1.ids" | wc -l)
  n1_not_n2=$(comm -13 "$work/n2.ids" "$work/n1.ids" | wc -l)
  unsynced=$(grep -oE 'un-fsynced: [0-9]+' "$work/crash-unsynced.log" | grep -oE '[0-9]+' || echo 0)
  # Relative to the database directory, not basenames: the master's copylogdb
  # keeps its own hadb_lgar_t under hadb_<peer>/, and a basename hides that.
  files=$(grep -oE "file: '[^']*'" "$work/crash-unsynced.log" | sed "s/file: '//; s/'$//; s#^/db-root/##" | sort -u | paste -sd, -)

  # The count and the listed rows are two reads of one table; if they disagree,
  # the parsing is wrong and nothing below can be trusted.
  [ "$n1_ok" = yes ] && [ "$n1_count" != "$n1" ] && { echo "!! old master: count $n1_count but $n1 rows listed"; n1_ok=no; }
  echo "   acked=$acked  new-master=$n2  old-master=$n1 (recovered=$n1_ok, log ended before page ${n1_ckpt:-?})"
  echo "   acked missing: on new master $miss2, on old master $miss1"
  echo "   new master not old $n2_not_n1, old master not new $n1_not_n2"
  local cache_pct; cache_pct=$(head -1 "$work/cache-usage.txt" 2>/dev/null)
  echo "   unsynced at the crash: ${unsynced} bytes in ${files:-nothing}; cache ${cache_pct:-?}% used"
  [ "$n1_ok" = yes ] || sed 's/^/   | /' "$work/n1-standalone.out" | head -8

  # The torn arms: the torn page as the old master's recovery left it, quarter
  # by quarter against the two versions the tear was made from, and then checkdb,
  # because rows read back through the index can look right over a heap that is
  # not.
  local torn_page="-" page_after="-" checkdb="-" restored="-" rc
  case $shape in dwb|torn-*)
    torn_page=$(cat "$work/torn-page" 2>/dev/null)
    restored=$(grep -oE 'page = \([0-9]+,[0-9]+\) is recovered with DWB' "$work/sa/csql.err" 2>/dev/null |
      grep -oE '\([0-9]+,[0-9]+\)' | paste -sd' ' -)
    echo "   the DWB restored: ${restored:-nothing}"
    lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
    page_after=$(python3 -I "$HERE/pageinfo.py" cmp "$work/$N1/db/$DB" "$torn_page" "$work")
    echo "   page $torn_page after the old master's recovery: $page_after"
    # checkdb restarts the database too; after a hung recovery it is not run.
    if [ "$hung" = 1 ]; then
      checkdb=not-run
    else
      cs_ex "$N1" "cd /work/sa && CUBRID_CONF_FILE=/work/$N1/cubrid/conf/base.conf \
        timeout -k 10 $SA_TIMEOUT cubrid checkdb -S $DB" > "$work/checkdb.out" 2>&1
      rc=$?
      checkdb="exit $rc"
    fi
    echo "   checkdb on the old master: $checkdb"
    case $checkdb in exit\ 0|not-run) ;; *) sed 's/^/   | /' "$work/checkdb.out" | head -8 ;; esac
  esac

  local head row
  head='arm\trun\tacked\tfailover_s\tnew_master\told_master\told_recovered\told_ckpt_page\tacked_missing_new\tacked_missing_old\tnew_not_old\told_not_new\tunsynced_bytes\tunsynced_files\tcache_pct'
  row=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$arm" "$run" "$acked" "$failover_s" \
    "$n2" "$n1" "$n1_ok" "${n1_ckpt:--}" "$miss2" "$miss1" "$n2_not_n1" "$n1_not_n2" "$unsynced" "${files:--}" \
    "${cache_pct:--}")
  case $shape in lag)
    # Every pack from the resume to the trigger, by the server log's clock and
    # LazyFS's, both the container's: the last one says the sender's state when
    # the crash came. A run whose last pack was not DELAY is still recorded.
    local resumed trig packs delay_packs last_pack
    resumed=$(cat "$work/lag-resumed-at.txt" 2>/dev/null)
    trig=$(grep -m1 'Triggered fault condition' "$work/crash-unsynced.log" | grep -oE '[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}')
    pl_packs < "$(ls -t "$work/$N1"/cubrid/log/server/"${DB}"_*.err | head -1)" |
      awk -v a="$resumed" -v b="$trig" '$1 >= a && $1 <= b' > "$work/packs.txt"
    packs=$(wc -l < "$work/packs.txt")
    delay_packs=$(awk '$2 == 3' "$work/packs.txt" | wc -l)
    last_pack=$(tail -1 "$work/packs.txt" | awk '{print $1 "=" ($2 == 3 ? "DELAY" : $2 == 1 ? "FETCH" : $2)}')
    echo "   sender packs from the resume ($resumed) to the trigger ($trig): $packs, $delay_packs in DELAY;" \
      "the last at ${last_pack:-none}"
    head="$head"'\tfiller_rows\tpacks\tdelay_packs\tlast_pack'
    row="$row"$'\t'"$LAG_ROWS"$'\t'"$packs"$'\t'"$delay_packs"$'\t'"${last_pack:--}" ;;
  esac
  case $shape in group*)
    head="$head"'\tclients\tconf'
    row="$row"$'\t'"$clients"$'\t'"$PL_CONF" ;;
  esac
  case $shape in dwb|torn-*)
    head="$head"'\ttorn_page\ttear\tdwb_restored\tpage_after\tcheckdb'
    row="$row"$'\t'"$torn_page"$'\t'"$tear"$'\t'"${restored:-none}"$'\t'"$page_after"$'\t'"$checkdb" ;;
  esac
  [ -s "$res" ] || printf "$head\n" > "$res"
  printf '%s\n' "$row" >> "$res"
  pl_down "$work"
}

# pl_gdb_applier <workdir> -- the slave's applylogdb under gdb from the host
# (see pl_hang_report for why that works): once the copied header says the
# master is dead (HA_SERVER_STATE_DEAD, boot.h:151), every la_change_state, which
# decides when the applier is done (log_applier.c:6402-6451), prints what the
# applier has reached, the header it just read and the copy of it the main loop
# works to (final_log_hdr, log_applier.c:8303), into applier-gdb.txt.
pl_gdb_applier () {
  local work=$1 pid
  pid=$(docker top "$N2" -eo pid,args | awk '/[a]pplylogdb/ {print $1; exit}')
  [ -n "$pid" ] || { echo "!! no applylogdb on $N2"; return 1; }
  cat > "$work/applier.gdb" <<GDB
set pagination off
set confirm off
set debuginfod enabled off
set sysroot /proc/$pid/root
set solib-search-path $ENGINE/lib:$ENGINE/cci/lib
file /proc/$pid/exe
attach $pid
break la_change_state if la_Info.act_log.log_hdr->ha_server_state == 6
commands
silent
shell date -u +%T.%3N
printf "  applier final=%lld|%d committed=%lld|%d end_of_record=%d apply_state=%d\n", la_Info.final_lsa.pageid, la_Info.final_lsa.offset, la_Info.committed_lsa.pageid, la_Info.committed_lsa.offset, la_Info.is_end_of_record, la_Info.apply_state
printf "  header   eof=%lld|%d append=%lld|%d\n", la_Info.act_log.log_hdr->eof_lsa.pageid, la_Info.act_log.log_hdr->eof_lsa.offset, la_Info.act_log.log_hdr->append_lsa.pageid, la_Info.act_log.log_hdr->append_lsa.offset
frame 1
printf "  loop's   eof=%lld|%d append=%lld|%d state=%d\n", final_log_hdr.eof_lsa.pageid, final_log_hdr.eof_lsa.offset, final_log_hdr.append_lsa.pageid, final_log_hdr.append_lsa.offset, final_log_hdr.ha_server_state
continue
end
continue
GDB
  ( timeout 600 gdb -batch -nx -x "$work/applier.gdb" > "$work/applier-gdb.txt" 2>&1 & )
  echo "   gdb on $N2's applylogdb, pid $pid"
}

# pl_createdb_arm <kill|power> [run] -- a crash right after createdb returns, on
# one node. createdb writes the volume information file and the log information
# file through stdio and never fsyncs them (log_page_buffer.c:4524, 4700-4714),
# and it leaves nothing else unsynced. A missing volume information file is
# rebuilt from the volume chain at restart; an empty one reads as no volumes, and
# with a single volume that count is still right, so nothing rebuilds it
# (log_page_buffer.c:4875-4888, 4930; boot_sr.c:1072-1130). The reading is a restart
# that works and a volume information file left empty.
pl_createdb_arm () {
  local shape=$1 run=${2:-1} work="$OUT/createdb-$1-${2:-1}"
  local res=${RES_CREATEDB:-$HERE/results/powerloss-createdb.tsv}
  local db vinf0 lginf0 vinf1 lginf1 sa_ok=no errs rc unsynced files
  echo "== createdb-$shape run $run"
  pl_down "$work" 2>/dev/null
  rm -rf "$work"; mkdir -p "$work"
  docker network create "$NET" >/dev/null 2>&1
  pl_launch "$N1" master "$work"
  db="$work/$N1/db"
  for _ in $(seq 1 60); do docker logs "$N1" 2>&1 | grep -q "^== $N1: " && break; sleep 1; done
  for _ in $(seq 1 120); do [ -e "$db/.createdb-done" ] && break; sleep 1; done
  if [ ! -e "$db/.createdb-done" ]; then
    echo "!! createdb did not finish on $N1; this run is void"; pl_down "$work"; return 1
  fi
  if ! pl_crash "$N1" "$shape" "$work"; then
    echo "!! the crash step failed; this run is void"; pl_down "$work"; return 1
  fi
  unsynced=$(grep -oE 'un-fsynced: [0-9]+' "$work/crash-unsynced.log" | grep -oE '[0-9]+' || echo 0)
  files=$(grep -oE "file: '[^']*'" "$work/crash-unsynced.log" | sed "s/file: '//; s/'$//; s#^/db-root/##" | sort -u | paste -sd, -)
  # What reached the disk, before anything else touches it.
  vinf0=$(stat -c %s "$db/${DB}_vinf" 2>/dev/null || echo missing)
  lginf0=$(stat -c %s "$db/${DB}_lginf" 2>/dev/null || echo missing)
  mkdir -p "$work/after-crash"; cp -a "$db/${DB}_vinf" "$db/${DB}_lginf" "$work/after-crash/" 2>/dev/null
  echo "   unsynced at the crash: ${unsynced} bytes in ${files:-nothing}; on disk after it:" \
    "${DB}_vinf $vinf0 B, ${DB}_lginf $lginf0 B"
  cs_ex "$N1" "mkdir -p /work/sa && cd /work/sa && CUBRID_CONF_FILE=/work/$N1/cubrid/conf/base.conf \
    timeout -k 10 $SA_TIMEOUT csql -S -u dba -t -N -c \
    'CREATE TABLE c (i INT PRIMARY KEY); INSERT INTO c VALUES (1); INSERT INTO c VALUES (2); SELECT count(*) FROM c' \
    $DB 2>&1" > "$work/sa.out"
  [ "$(ids < "$work/sa.out" | tail -1)" = 2 ] && ! grep -q ERROR "$work/sa.out" && sa_ok=yes
  errs=$(grep -c ' - ERROR ' "$work/sa/csql.err" 2>/dev/null)
  grep -A1 ' - ERROR \| - WARNING ' "$work/sa/csql.err" 2>/dev/null | grep -v ' - ERROR \| - WARNING \|^--' |
    sort | uniq -c > "$work/sa-errors.txt"
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
  vinf1=$(stat -c %s "$db/${DB}_vinf" 2>/dev/null || echo missing)
  lginf1=$(stat -c %s "$db/${DB}_lginf" 2>/dev/null || echo missing)
  cs_ex "$N1" "cd /work/sa && CUBRID_CONF_FILE=/work/$N1/cubrid/conf/base.conf \
    timeout -k 10 $SA_TIMEOUT cubrid checkdb -S $DB" > "$work/checkdb.out" 2>&1
  rc=$?
  echo "   standalone restart, DDL, DML and read: $sa_ok, ${errs:-0} error(s) in its log;" \
    "then ${DB}_vinf $vinf1 B, ${DB}_lginf $lginf1 B; checkdb exit $rc"
  [ "$sa_ok" = yes ] || sed 's/^/   | /' "$work/sa.out" | head -8
  sed 's/^/   | log: /' "$work/sa-errors.txt" | head -5
  [ -s "$res" ] || printf 'arm\trun\tunsynced_bytes\tunsynced_files\tvinf_after_crash\tlginf_after_crash\trestart_ok\trestart_errors\tvinf_after_restart\tlginf_after_restart\tcheckdb\n' > "$res"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "createdb-$shape" "$run" "$unsynced" "${files:--}" \
    "$vinf0" "$lginf0" "$sa_ok" "${errs:-0}" "$vinf1" "$lginf1" "exit $rc" >> "$res"
  pl_down "$work"
}

pl_preflight () {
  local c=pl-pre work="$OUT/preflight" f
  docker rm -f "$c" >/dev/null 2>&1
  rm -rf "$work"; mkdir -p "$work/db"
  docker run -d --name "$c" --init \
    --cap-add=SYS_ADMIN --device /dev/fuse --security-opt apparmor=unconfined \
    -v "$work/db":/db-root "$LZIMAGE" bare >/dev/null
  for _ in $(seq 50); do docker exec "$c" mountpoint -q /db 2>/dev/null && break; sleep 0.2; done
  docker exec "$c" mountpoint -q /db || { echo "!! LazyFS did not mount"; docker logs "$c" 2>&1 | tail; return 1; }

  # put <file> <extra open flags> <sync call>: 4096 bytes, then close
  put () {
    docker exec "$c" python3 -c "import os
fd = os.open('/db/$1', os.O_WRONLY | os.O_CREAT$2, 0o644)
os.write(fd, b'x' * 4096)
$3
os.close(fd)"
  }
  put plain     ""             ""
  put fsync     ""             "os.fsync(fd)"
  put fdatasync ""             "os.fdatasync(fd)"
  put osync     " | os.O_SYNC"  ""
  put odsync    " | os.O_DSYNC" ""
  # The log is written in place: a page already made durable is rewritten and
  # not yet synced. A power loss must give back the durable version, not a hole.
  put overwrite ""             "os.fsync(fd); os.pwrite(fd, b'y' * 4096, 0)"
  lz "$c" send clear-cache 'cache is cleared' >/dev/null
  lz "$c" umount && lz "$c" mount
  put checkpointed "" ""
  lz "$c" send cache-checkpoint 'checkpoint is done' >/dev/null
  lz "$c" umount && lz "$c" mount
  put umount-only "" ""
  lz "$c" umount && lz "$c" mount

  local bad=0 want got
  printf '   %-13s %-6s %s\n' file want got
  for f in plain:0 fsync:4096 fdatasync:4096 osync:4096 odsync:4096 checkpointed:4096 umount-only:0; do
    want=${f#*:}; f=${f%%:*}
    got=$(docker exec "$c" stat -c %s "/db/$f" 2>/dev/null || echo missing)
    printf '   %-13s %-6s %s\n' "$f" "$want" "$got"
    [ "$got" = "$want" ] || bad=1
  done
  # The overwrite is judged on content: 4096 bytes either way, 'x' if the synced
  # version came back.
  got=$(docker exec "$c" python3 -c "import sys; d = open('/db/overwrite', 'rb').read(); sys.stdout.write(str(len(d)) + chr(d[0]) if d else '0')" 2>/dev/null || echo missing)
  printf '   %-13s %-6s %s\n' overwrite 4096x "$got"
  [ "$got" = 4096x ] || bad=1
  docker rm -f "$c" >/dev/null 2>&1
  [ "$bad" = 0 ] || { echo "!! the instrument does not behave as the arms assume"; return 1; }
  echo "   the instrument holds: unsynced writes are lost, synced ones are not"
}

case "${1:-all}" in
  preflight) pl_build && pl_preflight ;;
  probe)     pl_build && pl_probe ;;
  arm)       pl_build && run_arm "${2:?default|suppress}" "${3:?kill|power|fsync|fsync-after|group|group-after|lag|dwb|torn-*}" "${4:-1}" ;;
  group)
    # several commits in the flush the crash interrupts, and the control
    pl_build || exit 1
    void=0
    for r in $(seq 1 "$REPEATS"); do
      for k in group group-after; do run_arm default "$k" "$r" || void=$((void + 1)); done
    done
    echo "== $((REPEATS * 2 - void)) run(s) recorded in ${RES_GROUP:-$HERE/results/powerloss-group.tsv}, $void void"
    [ "$void" = 0 ]
    ;;
  createdb)
    # a crash right after createdb, as a power loss and as a kill
    pl_build || exit 1
    if [ -n "${2:-}" ]; then pl_createdb_arm "$2" "${3:-1}"; exit; fi
    void=0
    for r in $(seq 1 "$REPEATS"); do
      for k in kill power; do pl_createdb_arm "$k" "$r" || void=$((void + 1)); done
    done
    echo "== $((REPEATS * 2 - void)) run(s) recorded in ${RES_CREATEDB:-$HERE/results/powerloss-createdb.tsv}, $void void"
    [ "$void" = 0 ]
    ;;
  lag)
    # the sender in DELAY when the crash comes
    pl_build || exit 1
    void=0
    for r in $(seq 1 "$REPEATS"); do run_arm default lag "$r" || void=$((void + 1)); done
    echo "== $((REPEATS - void)) run(s) recorded in ${RES_LAG:-$HERE/results/powerloss-lag.tsv}, $void void"
    [ "$void" = 0 ]
    ;;
  torn)
    # the DWB arms, interleaved so that a drift over time shows in every arm
    pl_build || exit 1
    void=0
    for r in $(seq 1 "$REPEATS"); do
      for k in dwb torn-head torn-ends torn-middle torn-head-nodwb; do
        run_arm default "$k" "$r" || void=$((void + 1))
      done
    done
    echo "== $((REPEATS * 5 - void)) run(s) recorded in ${RES_TORN:-$HERE/results/powerloss-torn.tsv}, $void void"
    [ "$void" = 0 ]
    ;;
  all)
    pl_build && pl_preflight || exit 1
    void=0
    for r in $(seq 1 "$REPEATS"); do
      for s in default suppress; do
        for k in kill power; do run_arm "$s" "$k" "$r" || void=$((void + 1)); done
      done
    done
    echo "== $((REPEATS * 4 - void)) run(s) recorded in $RES, $void void"
    [ "$void" = 0 ]
    ;;
  *) echo "usage: $0 preflight | probe | arm default|suppress <shape> [run] | all | torn | group | lag | createdb" >&2; exit 2 ;;
esac
