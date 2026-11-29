#!/usr/bin/env bash
#
# End-to-end check of the remote layer: two daemons, two "servers", one CLI.
#
#   scripts/test-remote.sh [path-to-serbox]
#
# The daemons listen on loopback, so no ssh or network is needed. The ssh path
# (host add without --address, tunnels, scp for push/pull) needs a reachable
# sshd and is covered by hand and by CI on a machine that has one.

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bin="${1:-$root/_build/native/release/build/cmd/serbox/serbox.exe}"
[ -x "$bin" ] || {
  printf 'error: %s is not executable; build it first\n' "$bin" >&2
  exit 1
}

home_a="$(mktemp -d)"
home_b="$(mktemp -d)"
share_home="$(mktemp -d)"
share_dir="$(mktemp -d)"
client="$(mktemp -d)"
port_a=7481
port_b=7482
port_c=7483
pass=0
pids=()

say() { printf '\n== %s\n' "$*"; }
ok() {
  pass=$((pass + 1))
  printf 'ok   %s\n' "$*"
}
fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}
cleanup() {
  for pid in "${pids[@]:-}"; do
    if [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for home in "$home_a" "$home_b"; do
    SERBOX_HOME="$home" "$bin" ls --json 2>/dev/null |
      sed -n 's/.*"name":"\([^"]*\)".*/\1/p' |
      while read -r name; do
        SERBOX_HOME="$home" "$bin" rm "$name" --yes >/dev/null 2>&1 || true
      done
  done
  rm -rf "$home_a" "$home_b" "$share_home" "$share_dir" "$client"
}
trap cleanup EXIT

start_daemon() {
  local home="$1" port="$2"
  shift 2
  (SERBOX_HOME="$home" "$bin" serve --restart --port "$port" "$@" >/dev/null)
  for _ in $(seq 1 30); do
    [ -s "$home/serve-$port.pid" ] && break
    sleep 0.1
  done
  pids+=("$(cat "$home/serve-$port.pid" 2>/dev/null || echo 0)")
  for _ in $(seq 1 50); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      exec 3>&- 3<&-
      return 0
    fi
    sleep 0.1
  done
  fail "daemon on $port did not start"
}

say "two servers"
start_daemon "$home_a" "$port_a"
start_daemon "$home_b" "$port_b"
ok "daemons on $port_a and $port_b"

export SERBOX_HOME="$client"
"$bin" host add alpha --address "127.0.0.1:$port_a" --token "$(cat "$home_a/serve-token")" >/dev/null
"$bin" host add beta --address "127.0.0.1:$port_b" --token "$(cat "$home_b/serve-token")" >/dev/null
"$bin" host ls | grep -q alpha || fail "host ls"
ok "two hosts added with separate tokens"

say "switch between servers"
"$bin" host use alpha >/dev/null
[ "$("$bin" host current)" = "alpha" ] || fail "host current"
"$bin" create --name on-a --template alpine >/dev/null || fail "create on alpha"
[ "$("$bin" ls | grep -c on-a)" = 1 ] || fail "alpha lists its box"
"$bin" exec on-a -- 'echo alpha' | grep -q alpha || fail "exec on alpha"

"$bin" host use beta >/dev/null
"$bin" create --name on-b --template alpine >/dev/null || fail "create on beta"
"$bin" exec on-b -- 'echo beta' | grep -q beta || fail "exec on beta"
[ "$("$bin" ls | grep -c on-a)" = 0 ] || fail "beta must not see alpha's boxes"
ok "host use switches without -H"

"$bin" -H alpha exec on-a -- 'echo pinned' | grep -q pinned || fail "-H override"
ok "-H overrides the current host"

say "exit codes and json"
set +e
"$bin" -H alpha exec on-a -- 'exit 7'
code=$?
set -e
[ "$code" = 7 ] || fail "exit code was $code"
"$bin" -H alpha exec on-a --json -- 'echo out' | grep -q '"stdout":"out' || fail "--json"
ok "exit code and --json survive the tunnel"

say "token rotation"
new_token="$(SERBOX_HOME="$home_a" "$bin" serve --rotate-token --port "$port_a" | tail -1)"
[ -n "$new_token" ] || fail "rotate-token printed nothing"
set +e
"$bin" -H alpha ls >/dev/null 2>&1
stale=$?
set -e
[ "$stale" != 0 ] || fail "old token still works after rotation"
"$bin" host add alpha --address "127.0.0.1:$port_a" --token "$new_token" --force >/dev/null ||
  fail "re-auth with the new token"
"$bin" -H alpha ls >/dev/null || fail "new token rejected"
ok "rotating a token invalidates the old one; --force re-authorizes"

say "shared directory"
start_daemon "$share_home" "$port_c" --share "$share_dir"
"$bin" host add files --address "127.0.0.1:$port_c" --token "$(cat "$share_home/serve-token")" >/dev/null ||
  fail "host add for the share daemon"
"$bin" -H files share info | grep -q "$share_dir" || fail "share info"

printf 'shared file\n' > "$client/a.txt"
"$bin" -H files share put "$client/a.txt" /a.txt >/dev/null || fail "share put"
[ "$(cat "$share_dir/a.txt")" = "shared file" ] || fail "share put wrote the file"
[ "$("$bin" -H files share cat /a.txt)" = "shared file" ] || fail "share cat"
"$bin" -H files share ls / | grep -q a.txt || fail "share ls"
"$bin" -H files --json share ls / | grep -q '"kind":"file"' || fail "share ls --json"

"$bin" -H files share get /a.txt "$client/b.txt" >/dev/null || fail "share get"
cmp -s "$client/a.txt" "$client/b.txt" || fail "share get changed the bytes"

mkdir -p "$share_dir/sub/dir"
printf 'nested\n' > "$share_dir/sub/dir/n.txt"
"$bin" -H files share put "$client/a.txt" /sub/dir/a.txt >/dev/null || fail "share put into a subdirectory"
[ -f "$share_dir/sub/dir/a.txt" ] || fail "share put ignored the subdirectory"
# A directory that already exists is somewhere to put the file, not a file to
# replace: `get` has always read its target that way.
"$bin" -H files share put "$client/a.txt" /sub >/dev/null ||
  fail "share put into an existing directory"
[ -f "$share_dir/sub/a.txt" ] || fail "share put did not use the existing directory"

if "$bin" -H files share cat ../etc/passwd >/dev/null 2>&1; then
  fail "share cat accepted a path outside the share"
fi
ln -s /etc "$share_dir/escape"
if "$bin" -H files share cat escape/hostname >/dev/null 2>&1; then
  fail "share cat followed a symlink out of the share"
fi
if "$bin" -H files ls >/dev/null 2>&1; then
  fail "a share daemon answered a box command"
fi
ok "share ls/cat/get/put stay inside the shared directory"

say "bash and tree transfers"
[ "$("$bin" -H files bash -- 'cat a.txt')" = "shared file" ] ||
  fail "bash did not start in the shared directory"
[ "$("$bin" -H files bash --cwd sub -- pwd)" = "$(cd "$share_dir/sub" && pwd -P)" ] ||
  fail "bash --cwd"
set +e
"$bin" -H files bash -- 'exit 3' >/dev/null 2>&1
bash_code=$?
set -e
[ "$bash_code" = 3 ] || fail "bash lost the exit code (got $bash_code)"
set +e
"$bin" -H files bash -- 'kill -9 $$' >/dev/null 2>&1
bash_signal=$?
set -e
[ "$bash_signal" = 137 ] || fail "bash reported $bash_signal for SIGKILL, not 137"
# Stdin that never closes must not outlive the command.
if ! timeout 5 "$bin" -H files bash --stdin -- 'exit 0' < <(sleep 10) >/dev/null 2>&1; then
  fail "bash --stdin waited for a stdin the command no longer reads"
fi
[ "$(printf 'piped\n' | "$bin" -H files bash --stdin -- 'cat')" = "piped" ] ||
  fail "bash --stdin"
# A reader that hangs up (`| head`) ends the command instead of leaving the
# client to drain an endless stream; the status is what a shell reports for
# SIGPIPE.
set +o pipefail
set +o errexit
timeout 10 "$bin" -H files bash -- 'yes' | head -1 >/dev/null
sigpipe_status=${PIPESTATUS[0]}
set -o pipefail
set -o errexit
[ "$sigpipe_status" = 141 ] ||
  fail "bash kept running after its reader hung up (exit $sigpipe_status)"
"$bin" -H files --json bash -- 'echo json-ok' |
  grep -q '"stdout":"json-ok' || fail "bash --json"

mkdir -p "$client/tree/empty"
printf 'leaf\n' > "$client/tree/leaf.txt"
ln -s /etc "$client/tree/escape"
if "$bin" -H files share push "$client/tree" /up >/dev/null 2>&1; then :; else
  fail "share push"
fi
[ -f "$share_dir/up/leaf.txt" ] || fail "share push missed a file"
[ -d "$share_dir/up/empty" ] || fail "share push dropped an empty directory"
if [ -e "$share_dir/up/escape" ]; then
  fail "share push copied a symlink"
fi
"$bin" -H files share pull /up "$client/back" >/dev/null || fail "share pull"
cmp -s "$client/tree/leaf.txt" "$client/back/leaf.txt" ||
  fail "share pull changed the bytes"
[ -d "$client/back/empty" ] || fail "share pull lost an empty directory"
"$bin" -H files share pull /a.txt "$client/c.txt" >/dev/null ||
  fail "share pull of one file"
cmp -s "$client/a.txt" "$client/c.txt" || fail "share pull changed the bytes"
"$bin" -H files share push "$client/tree/leaf.txt" /up >/dev/null ||
  fail "share push into an existing directory"
[ -f "$share_dir/up/leaf.txt" ] || fail "share push ignored the directory"
if "$bin" -H files share cat /up >/dev/null 2>&1; then
  fail "share cat read a directory"
fi
if "$bin" -H files share get /up "$client/dir-get" >/dev/null 2>&1; then
  fail "share get wrote a directory"
fi
if [ -e "$client/dir-get" ]; then
  fail "share get left a file where a directory was requested"
fi
if "$bin" -H files share put "$client/tree" /dir-put >/dev/null 2>&1; then
  fail "share put accepted a directory as a source"
fi
if [ -e "$share_dir/dir-put" ]; then
  fail "share put created a file for a directory source"
fi
"$bin" -H files share put -- "$client/tree/leaf.txt" /dash-put >/dev/null ||
  fail "share put after --"
[ "$("$bin" -H files share cat /dash-put)" = "leaf" ] ||
  fail "share put after -- wrote the wrong bytes"

mkdir -p "$client/many"
for i in $(seq 1 20); do printf 'f%s\n' "$i" > "$client/many/f$i"; done
"$bin" -H files share push "$client/many" /many >/dev/null ||
  fail "share push of many files"
[ "$(ls "$share_dir/many" | wc -l)" = 20 ] || fail "share push missed files"
"$bin" -H files share pull /many "$client/many-back" >/dev/null ||
  fail "share pull of many files"
diff -r "$client/many" "$client/many-back" >/dev/null ||
  fail "share pull changed a tree"
"$bin" -H files --json share push "$client/tree/leaf.txt" /up/leaf.txt |
  grep -q '"action":"push"' || fail "share push --json"
ok "bash runs on the host, push/pull walk a tree"

"$bin" host rm files >/dev/null

say "cleanup"
"$bin" -H alpha rm on-a --yes >/dev/null || fail "rm alpha box"
"$bin" -H beta rm on-b --yes >/dev/null || fail "rm beta box"
"$bin" host use local >/dev/null
[ "$("$bin" host current)" = "local" ] || fail "host use local"
"$bin" host rm alpha >/dev/null
"$bin" host rm beta >/dev/null
"$bin" hosts | grep -q "no remote hosts" || fail "hosts after rm"
ok "hosts removed"

printf '\n%d checks passed\n' "$pass"
