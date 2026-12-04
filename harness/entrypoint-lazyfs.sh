#!/bin/bash
# N65 cluster-sandbox — mount LazyFS over /db, then become an ordinary node.
#
# The host's database directory is bind-mounted at /db-root, and /db, the path
# the engine uses, is LazyFS over it. Everything else is entrypoint.sh's.
#
#   bare   mount and wait, with no engine: what `powerloss.sh preflight` uses
#          to check the instrument before trusting it
set -euo pipefail
lazyfs-ctl config
lazyfs-ctl mount
case "${1:-node}" in
  bare) exec sleep infinity ;;
  *)    exec /usr/local/bin/entrypoint.sh "$@" ;;
esac
