#!/bin/bash
# lazyfs-ctl — LazyFS over /db, inside one node container.
#
#   lazyfs-ctl config            write /lazyfs/config.toml
#   lazyfs-ctl mount             mount /db over /db-root and wait for it
#   lazyfs-ctl umount            unmount /db and wait for the daemon to exit
#   lazyfs-ctl send <cmd> <re>   write lazyfs::<cmd> to the fifo, wait until the
#                                log shows <re>, and print the lines it added
#
# An unmount DROPS the cache: lfs_destroy writes nothing back. Anything that is
# meant to survive a remount has to go through `send cache-checkpoint` first.
set -euo pipefail
CONF=/lazyfs/config.toml
FIFO=/lazyfs/faults.fifo
LOG=/lazyfs/lazyfs.log

case "${1:-}" in
  config)
    cat > "$CONF" <<CONF
[faults]
fifo_path="$FIFO"
[cache]
apply_eviction=false
[cache.simple]
custom_size="${LAZYFS_CACHE:-1gb}"
blocks_per_page=1
[filesystem]
log_all_operations=false
logfile="$LOG"
CONF
    ;;
  mount)
    lazyfs /db --config-path "$CONF" -o allow_other -o modules=subdir -o subdir=/db-root \
      >> /lazyfs/mount.out 2>&1
    for _ in $(seq 100); do mountpoint -q /db && exit 0; sleep 0.1; done
    echo "!! /db is not mounted" >&2; tail -5 /lazyfs/mount.out >&2; exit 1
    ;;
  umount)
    fusermount3 -u /db
    for _ in $(seq 100); do pgrep -x lazyfs >/dev/null || exit 0; sleep 0.1; done
    echo "!! lazyfs did not exit after the unmount" >&2; exit 1
    ;;
  send)
    cmd=$2 done_re=$3
    n=$(wc -l < "$LOG")
    echo "lazyfs::$cmd" > "$FIFO"
    for _ in $(seq 600); do
      if tail -n +"$((n + 1))" "$LOG" | grep -qE "$done_re"; then
        tail -n +"$((n + 1))" "$LOG"; exit 0
      fi
      sleep 0.1
    done
    echo "!! lazyfs::$cmd did not report /$done_re/ within 60 s" >&2; exit 1
    ;;
  *)
    echo "usage: lazyfs-ctl config|mount|umount|send <cmd> <done-regex>" >&2; exit 2
    ;;
esac
