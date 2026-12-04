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
#   but the sender does not wait for the flush: it sends up to eof_lsa, pages
#     at or past nxio_lsa included (log_writer.c:2361, 2442-2444)
# so an acknowledged commit should survive on both nodes, and a slave can be a
# few in-flight pages ahead of its master's disk.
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
#   bash harness/powerloss.sh all              # preflight, then the four arms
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

# pl_crash_at_fsync <node> <workdir> before|after -- a power loss at one chosen
# instant: the master's next fsync of its active log.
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
  local c=$1 work=$2 timing=$3 n fired=0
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
  if ! lz "$c" send "crash::timing=$timing::op=fsync::from_rgx=db-root/hadb_lgat\$" \
       'crash: from regex path' >/dev/null; then
    docker exec -u 0 "$c" pkill -f '[T]riggered fault condition'; return 1
  fi
  for _ in $(seq 150); do docker exec "$c" test -e /lazyfs/watch.done && { fired=1; break; }; sleep 0.1; done
  docker exec "$c" sh -c "tail -n +$((n + 1)) /lazyfs/lazyfs.log" > "$work/crash-unsynced.log"
  docker exec "$c" cat /lazyfs/watch.killed > "$work/engine-killed-at.txt" 2>/dev/null
  if [ "$fired" = 0 ] || ! grep -q "Triggered fault condition (op=fsync,timing=$timing)" "$work/crash-unsynced.log"; then
    echo "!! the crash fault did not fire within 15 s"
    docker exec -u 0 "$c" pkill -f '[T]riggered fault condition'; pl_kill_engine "$c"; return 1
  fi
  for _ in $(seq 50); do docker exec "$c" pgrep -x lazyfs >/dev/null || break; sleep 0.1; done
  pl_kill_engine "$c" || return 1
  # LazyFS is gone and its mount is dead: detach it, then mount afresh over
  # whatever reached the backing directory.
  docker exec "$c" fusermount3 -uz /db || { echo "!! the dead LazyFS mount would not detach"; return 1; }
  lz "$c" mount
}

# run_arm <default|suppress> <kill|power|fsync|fsync-after> [run]
run_arm () {
  local suppress=$1 shape=$2 run=${3:-1}
  local arm="$suppress-$shape" work="$OUT/$suppress-$shape-$run" i
  case "$suppress-$shape" in
    suppress-fsync*)
      echo "!! $arm: with suppress_fsync the flush does not fsync, so there is no instant to crash at"
      return 2 ;;
  esac
  echo "== $arm run $run"
  pl_down "$work" 2>/dev/null
  rm -rf "$work"; mkdir -p "$work"
  if ! pl_up "$work" "$suppress"; then
    echo "!! the pair did not form; see $work"; pl_down "$work"; return 1
  fi
  # paramdump does not print hidden parameters, so it cannot show suppress_fsync
  # in force. The crash report can: hadb_lgat carries unsynced bytes in the
  # suppress arms and in no other.

  cs_ex "$N1" "csql -u dba -t -N -c 'CREATE TABLE t (i INT PRIMARY KEY)' $DB" >/dev/null 2>&1
  for i in $(seq 1 30); do
    cs_ex "$N2" "csql -u dba -t -N -c 'SELECT count(*) FROM t' $DB" 2>/dev/null | ids | grep -qx 0 && break
    sleep 1
  done
  lz "$N1" send cache-checkpoint 'checkpoint is done' >/dev/null
  lz "$N2" send cache-checkpoint 'checkpoint is done' >/dev/null

  # One row per transaction. A row is acked when csql returned 0 and printed no
  # ERROR; it is written to /work, which is not under LazyFS.
  cat > "$work/load.sh" <<'LOAD'
#!/bin/bash
i=0
while :; do
  i=$((i + 1))
  out=$(csql -u dba -t -N -c "INSERT INTO t VALUES ($i)" "$1" 2>&1) || break
  case "$out" in *ERROR*) break ;; esac
  echo "$i" >> /work/acked
done
LOAD
  : > "$work/acked"
  ( cs_ex "$N1" "bash /work/load.sh $DB" >/dev/null 2>&1 ) &
  local loadpid=$!
  sleep "$LOAD_S"
  echo "   $(wc -l < "$work/acked") rows acked; crashing $N1 ($shape)"
  local t0; t0=$(date +%s)
  local crashed=0
  case $shape in
    fsync)       pl_crash_at_fsync "$N1" "$work" before && crashed=1 ;;
    fsync-after) pl_crash_at_fsync "$N1" "$work" after && crashed=1 ;;
    *)           pl_crash "$N1" "$shape" "$work" && crashed=1 ;;
  esac
  if [ "$crashed" = 0 ]; then
    echo "!! the crash step failed, so this run is void and is not recorded"
    pl_down "$work"; return 1
  fi
  wait "$loadpid" 2>/dev/null
  case $shape in fsync*)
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
  cs_ex "$N1" "mkdir -p /work/sa && cd /work/sa && CUBRID_CONF_FILE=/work/$N1/cubrid/conf/base.conf \
    csql -S -u dba -t -N -c 'SELECT count(*) FROM t; SELECT i FROM t' $DB 2>&1" \
    > "$work/n1-standalone.out"
  local n1_ok=no n1_count
  n1_count=$(grep -m1 -E '^[[:space:]]*[0-9]+[[:space:]]*$' "$work/n1-standalone.out" | tr -d ' \t\r')
  [ -n "$n1_count" ] && ! grep -q ERROR "$work/n1-standalone.out" && n1_ok=yes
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

  [ -s "$RES" ] || printf 'arm\trun\tacked\tfailover_s\tnew_master\told_master\told_recovered\told_ckpt_page\tacked_missing_new\tacked_missing_old\tnew_not_old\told_not_new\tunsynced_bytes\tunsynced_files\tcache_pct\n' > "$RES"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$arm" "$run" "$acked" "$failover_s" \
    "$n2" "$n1" "$n1_ok" "${n1_ckpt:--}" "$miss2" "$miss1" "$n2_not_n1" "$n1_not_n2" "$unsynced" "${files:--}" \
    "${cache_pct:--}" >> "$RES"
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
  arm)       pl_build && run_arm "${2:?default|suppress}" "${3:?kill|power|fsync|fsync-after}" "${4:-1}" ;;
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
  *) echo "usage: $0 preflight | arm default|suppress kill|power|fsync|fsync-after [run] | all" >&2; exit 2 ;;
esac
