#!/usr/bin/env bats
# Detaching one terminal of a session (`zmx detach` with ZMX_SESSION and
# ZMX_CLIENT set). `zmx attach` needs a tty, so the clients run in ptys.

load test_helper

# pty_attach <out> <attach args...>: run `zmx attach <args...>` in a pty until
# the client exits (at most 20 seconds), saving all it wrote to <out>. With
# PTY_TYPE set, those bytes are typed a second after attaching, which makes the
# client the leader.
pty_attach() {
  local out="$1"
  shift
  python3 - "$ZMX" "$out" "$@" 3>&- <<'PY'
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

zmx, out_path, args = sys.argv[1], sys.argv[2], sys.argv[3:]
env = {k: v for k, v in os.environ.items() if k not in ("ZMX_SESSION", "ZMX_CLIENT")}
env.update(SHELL="/bin/sh", TERM="xterm-256color")
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = subprocess.Popen([zmx, "attach", *args], stdin=slave, stdout=slave, stderr=slave, env=env)
os.close(slave)
out = open(out_path, "wb", buffering=0)
typed = os.environ.get("PTY_TYPE", "").encode()
type_at = time.monotonic() + 1
deadline = time.monotonic() + 20
while time.monotonic() < deadline:
    if typed and time.monotonic() >= type_at:
        os.write(master, typed)
        typed = b""
    if select.select([master], [], [], 0.05)[0]:
        try:
            data = os.read(master, 65536)
        except OSError:
            break
        out.write(data)
if proc.poll() is None:
    proc.kill()
proc.wait(timeout=5)
PY
}

# wait_for_bytes <file> <text>: wait until a terminal was sent <text>.
wait_for_bytes() {
  local i
  for i in $(seq 1 50); do
    grep -aqF "$2" "$1" 2>/dev/null && return 0
    sleep 0.1
  done
  echo "Timed out waiting for '$2'" >&2
  return 1
}

@test "detach: ZMX_CLIENT detaches that terminal alone, leader or not" {
  local first="$BATS_TEST_TMPDIR/first" second="$BATS_TEST_TMPDIR/second"
  pty_attach "$first" test-dt sleep 60 3>&- &
  local first_job=$! first_id second_id
  first_id=$(reported_client_id "$first")
  [[ "$first_id" =~ ^[0-9a-f]{7}$ ]]
  PTY_TYPE=$'\x05' pty_attach "$second" test-dt 3>&- &
  local second_job=$!
  second_id=$(reported_client_id "$second")
  [[ "$second_id" =~ ^[0-9a-f]{7}$ ]]
  [ "$first_id" != "$second_id" ]
  sleep 1.5

  # The first is not the leader any more.
  ZMX_SESSION=test-dt ZMX_CLIENT="$first_id" run "$ZMX" detach
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  wait_for_clients test-dt 1
  wait "$first_job"
  # It left as at the detach key, telling its terminal; the other did not.
  grep -aqF $'SetUserVar=zmx_session=\a' "$first"
  [ "$(grep -acF $'SetUserVar=zmx_session=\a' "$second")" -eq 0 ]

  # The second is the leader.
  ZMX_SESSION=test-dt ZMX_CLIENT="$second_id" run "$ZMX" detach
  [ "$status" -eq 0 ]
  wait_for_clients test-dt 0
  wait "$second_job"
  grep -aqF $'SetUserVar=zmx_session=\a' "$second"
}

@test "detach: ZMX_CLIENT naming no terminal detaches nobody and says so" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_attach "$out" test-dt-none sleep 60 3>&- &
  wait_for_clients test-dt-none 1

  ZMX_SESSION=test-dt-none ZMX_CLIENT=99 run "$ZMX" detach
  [ "$status" -eq 2 ]
  [ "$output" = 'error: no client 99 in session "test-dt-none"' ]
  # The commands that ask have no terminal and the id 0.
  ZMX_SESSION=test-dt-none ZMX_CLIENT=0 run "$ZMX" detach
  [ "$status" -eq 2 ]
  wait_for_clients test-dt-none 1

  # Without it, everyone is detached.
  ZMX_SESSION=test-dt-none run "$ZMX" detach
  [ "$status" -eq 0 ]
  wait_for_clients test-dt-none 0
}

@test "detach: a session that is gone has no client" {
  ZMX_SESSION=test-dt-gone ZMX_CLIENT=1 run "$ZMX" detach
  [ "$status" -eq 2 ]
  [ "$output" = 'error: no client 1 in session "test-dt-gone"' ]
}

@test "detach: ZMX_SESSION is the full name, whatever prefix the caller has" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_attach "$out" test-dt-full sleep 60 3>&- &
  wait_for_clients test-dt-full 1
  local id
  id=$(reported_client_id "$out")

  ZMX_SESSION_PREFIX=d. ZMX_SESSION=test-dt-full ZMX_CLIENT="$id" run "$ZMX" detach
  [ "$status" -eq 0 ]
  wait_for_clients test-dt-full 0
}

@test "detach: a daemon that does not answer is given up on" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_attach "$out" test-dt-hung sleep 60 3>&- &
  wait_for_clients test-dt-hung 1
  local daemon child
  child=$("$ZMX" list | grep -F "name=test-dt-hung"$'\t' | grep -oE 'pid=[0-9]+' | cut -d= -f2)
  daemon=$(ps -o ppid= -p "$child" | tr -d ' ')
  kill -STOP "$daemon"

  ZMX_SESSION=test-dt-hung ZMX_CLIENT=1 run timeout 15 "$ZMX" detach
  kill -CONT "$daemon"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not responding"* ]]
}

@test "detach: a terminal is told that its session can be asked this" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_attach "$out" test-dt-feat sleep 60 3>&- &
  # "detach-client" in base64.
  wait_for_bytes "$out" 'SetUserVar=zmx_features=ZGV0YWNoLWNsaWVudA=='
}
