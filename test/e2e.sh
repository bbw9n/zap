#!/bin/sh
# Runs the real programs: a server, a cache, checkouts and a mount.
# Usage: test/e2e.sh <path to zap>
# The mount part is skipped where mounting isn't allowed (Linux without root).
set -eu
zap=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
export ZAP_AUTHOR=e2e
top=$(mktemp -d "${TMPDIR:-/tmp}/zap.XXXXXX")
top=$(cd "$top" && pwd -P)
cd "$top"
pids=

fail() { echo "FAIL: $*" >&2; exit 1; }
is() { [ "$1" = "$2" ] || fail "expected '$2', got '$1'"; }
# start <name> <line it prints when ready> <command..>
start() {
  name=$1 ready=$2; shift 2
  "$@" >"$name.log" 2>&1 &
  last=$!
  pids="$last $pids"
  for _ in $(seq 100); do
    grep -q "^$ready" "$name.log" && return
    kill -0 "$last" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}
finish() {
  status=$?
  cd /
  for p in $pids; do kill "$p" 2>/dev/null && wait "$p" 2>/dev/null || :; done
  if [ $status -ne 0 ]; then tail -n 20 "$top"/*.log >&2; fi
  if mount | grep -q "$top/work"; then echo "still mounted: $top/work" >&2; else rm -rf "$top"; fi
  exit $status
}
trap finish EXIT

start server serving "$zap" serve data || fail "server"
server=$last
start daemon caching "$zap" daemon data cache || fail "daemon"

echo "checkout, commit, land"
mkdir a && cd a
mkdir -p src docs secret
i=0; while [ $i -lt 40 ]; do i=$((i + 1)); echo "file $i" >"src/f$i"; done
echo hello >README; echo d >docs/d; echo key >secret/.env; echo .env >.zapignore
"$zap" checkout ../data >/dev/null
"$zap" commit seed >/dev/null; "$zap" land >/dev/null
is "$("$zap" status)" ""
cd src; echo more >>f1; is "$("$zap" status)" "M src/f1"
is "$("$zap" status --json)" '[{"path":"src/f1","state":"modified","conflict":false}]'
"$zap" commit more >/dev/null; "$zap" land >/dev/null; cd ../..

echo "command line"
set +e
"$zap" stauts 2>err; is "$?" 2; grep -q "did you mean status?" err || fail "no suggestion"
"$zap" status --jsno 2>err; is "$?" 2
(mkdir empty; cd empty; "$zap" status 2>/dev/null); is "$?" 1
"$zap" serve data 2>err; is "$?" 1; grep -q "already in use" err || fail "two servers on one directory"
set -e

if ! start mount mounted "$zap" mount cache work; then
  [ "$(uname)" = Linux ] && [ "$(id -u)" != 0 ] || { cat mount.log; fail "mount"; }
  echo "mount: skipped, needs root"
  exit 0
fi
mounted=$last

echo "mount: reading"
cd work
is "$(ls src | wc -l | tr -d ' ')" 40
is "$(ls -l README | awk '{print $5}')" 6
[ ! -e ../work.zap/README ] || fail "listing fetched a file"
is "$(cat README)" hello
diff -r -x .zap -x secret . ../a || fail "contents differ"
is "$("$zap" status)" ""

echo "mount: writing"
cp ../server.log big; i=0
while [ $i -lt 12 ]; do i=$((i + 1)); cat big big >big2; mv big2 big; done
cp big copy; cmp big copy; mv copy moved; cmp big moved; rm big moved
(umask 077; echo x >ro; chmod 400 ro; [ "$(cat ro)" = x ]); rm -f ro
ln -s README link; is "$(cat link)" hello; rm link
echo mine >README; rm -r docs; mv src/f2 src/g2; mkdir -p new/deep; echo n >new/deep/n
mv src moved_src; is "$(ls moved_src | wc -l | tr -d ' ')" 40; mv moved_src src
cd new/deep; "$zap" status >../../../st; cd ../..
is "$(tr '\n' ' ' <../st)" "M README D docs/d A new/deep/n D src/f2 A src/g2 "

echo "mount: landing on top of someone else's change"
(cd ../a; echo theirs >README; echo t >src/f3; "$zap" commit theirs >/dev/null; "$zap" land >/dev/null)
"$zap" commit mine >/dev/null
if "$zap" land >/dev/null; then fail "conflict missed"; fi
if "$zap" sync >../st; then fail "conflict missed"; fi
grep -q "^C README" ../st || fail "no conflict listed"
grep -q "^=======" README || fail "no markers"
is "$(cat src/f3)" t
printf 'both\n' >README; "$zap" resolve README; "$zap" commit merged >/dev/null; "$zap" land >/dev/null
is "$("$zap" status)" ""
(cd ../a; "$zap" sync >/dev/null; is "$(cat README)" both; [ ! -e docs ] || fail "delete didn't land")
echo again >late

echo "mount: server restart, then remount"
kill -9 "$server"; wait "$server" 2>/dev/null || :
cd ..; start server2 serving "$zap" serve data || fail "restart"
is "$(cat work/src/f9)" "file 9"
is "$(cat work/late)" again
kill "$mounted"; wait "$mounted" 2>/dev/null || fail "unmount"
[ -z "$(ls -A work)" ] || fail "still mounted"
start mount2 mounted "$zap" mount cache work || fail "remount"
is "$(cd work && "$zap" status)" "A late"
echo ok
