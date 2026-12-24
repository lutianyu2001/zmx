#!/usr/bin/env bats
# Switching an attached client to another session (`zmx attach <other>` with
# ZMX_SESSION set). `zmx attach` needs a tty, so the client runs in a pty.

load test_helper

# pty_attach <hold_seconds> <attach args...>: run `zmx attach <args...>` in a pty
# for hold_seconds, draining its output so the client never blocks on writes.
# With PTY_OUT set, the output is saved to that file; with PTY_TYPE set, those
# bytes are typed a second after attaching, which makes the client the leader.
pty_attach() {
  local hold="$1"
  shift
  python3 - "$ZMX" "$hold" "$@" 3>&- <<'PY'
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

zmx, hold, args = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
env = {k: v for k, v in os.environ.items() if k != "ZMX_SESSION"}
env.update(SHELL="/bin/sh", TERM="xterm-256color")
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = subprocess.Popen([zmx, "attach", *args], stdin=slave, stdout=slave, stderr=slave, env=env)
out = open(os.environ["PTY_OUT"], "wb", buffering=0) if os.environ.get("PTY_OUT") else None
typed = os.environ.get("PTY_TYPE", "").encode()
type_at = time.monotonic() + 1
deadline = time.monotonic() + hold
while time.monotonic() < deadline and proc.poll() is None:
    if typed and time.monotonic() >= type_at:
        os.write(master, typed)
        typed = b""
    if select.select([master], [], [], 0.05)[0]:
        try:
            data = os.read(master, 65536)
        except OSError:
            break
        if out:
            out.write(data)
if proc.poll() is None:
    proc.kill()
    proc.wait(timeout=5)
PY
}

# switch_client <from> <to>: move the client attached to <from> over to <to>,
# returning once it has left <from> and arrived at <to>.
switch_client() {
  ZMX_SESSION="$1" "$ZMX" attach "$2"
  wait_for_clients "$1" 0
  wait_for_clients "$2" 1
}

@test "switch: existing target keeps its own labels" {
  "$ZMX" run test-sw-keep -d sleep 30
  wait_for_session test-sw-keep

  pty_attach 10 --labels role=scratch test-sw-src sleep 30 3>&- &
  wait_for_clients test-sw-src 1

  switch_client test-sw-src test-sw-keep

  run "$ZMX" get test-sw-keep
  [ "$status" -eq 0 ]
  [[ "$output" != *"role=scratch"* ]]

  run "$ZMX" get test-sw-src
  [ "$status" -eq 0 ]
  [[ "$output" == *"role=scratch"* ]]

  kill %1 2>/dev/null || true
}

@test "switch: new target gets neither the client's labels nor its command" {
  pty_attach 10 --labels role=scratch test-sw-src2 sleep 30 3>&- &
  wait_for_clients test-sw-src2 1

  switch_client test-sw-src2 test-sw-new

  run "$ZMX" list
  [ "$status" -eq 0 ]
  local line
  line=$(grep -F "name=test-sw-new"$'\t' <<<"$output")
  [[ "$line" != *"role=scratch"* ]]
  [[ "$line" != *"cmd=sleep 30"* ]]

  kill %1 2>/dev/null || true
}

@test "switch: ZMX_CLIENT moves that terminal, not the leader" {
  local out="$BATS_TEST_TMPDIR/first.out"
  PTY_OUT="$out" pty_attach 10 test-sw-pick sleep 30 3>&- &
  wait_for_clients test-sw-pick 1
  # The first terminal of a session is client 1, reported in base64.
  local i
  for i in $(seq 1 50); do
    grep -q 'SetUserVar=zmx_client=MQ==' "$out" && break
    sleep 0.1
  done
  grep -q 'SetUserVar=zmx_client=MQ==' "$out"

  PTY_TYPE=$'\x05' pty_attach 10 test-sw-pick 3>&- &
  wait_for_clients test-sw-pick 2
  sleep 1.5

  ZMX_SESSION=test-sw-pick ZMX_CLIENT=1 run "$ZMX" attach test-sw-picked
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  wait_for_clients test-sw-pick 1
  wait_for_clients test-sw-picked 1

  kill %1 %2 2>/dev/null || true
}

@test "switch: ZMX_CLIENT naming no terminal moves nobody and says so" {
  pty_attach 10 test-sw-none sleep 30 3>&- &
  wait_for_clients test-sw-none 1

  ZMX_SESSION=test-sw-none ZMX_CLIENT=99 run "$ZMX" attach test-sw-nowhere
  [ "$status" -eq 2 ]
  [ "$output" = 'error: no client 99 in session "test-sw-none"' ]
  # Nor does the leader stand in for an id that is none.
  ZMX_SESSION=test-sw-none ZMX_CLIENT=abc run "$ZMX" attach test-sw-nowhere
  [ "$status" -eq 1 ]
  [[ "$output" == *"ZMX_CLIENT is not a client id"* ]]
  sleep 1

  run "$ZMX" list
  [[ "$output" != *"name=test-sw-nowhere"* ]]
  wait_for_clients test-sw-none 1

  kill %1 2>/dev/null || true
}

@test "switch: ZMX_CLIENT in a session that is gone says so" {
  ZMX_SESSION=test-sw-gone ZMX_CLIENT=1 run "$ZMX" attach test-sw-nowhere
  [ "$status" -eq 2 ]
  [ "$output" = 'error: no client 1 in session "test-sw-gone"' ]
}

@test "switch: a daemon that does not answer for ZMX_CLIENT is given up on" {
  pty_attach 15 test-sw-hung sleep 60 3>&- &
  wait_for_clients test-sw-hung 1
  local daemon child
  child=$("$ZMX" list | grep -F "name=test-sw-hung"$'\t' | grep -oE 'pid=[0-9]+' | cut -d= -f2)
  daemon=$(ps -o ppid= -p "$child" | tr -d ' ')
  kill -STOP "$daemon"

  ZMX_SESSION=test-sw-hung ZMX_CLIENT=1 run timeout 12 "$ZMX" attach test-sw-nowhere
  kill -CONT "$daemon"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not responding"* ]]

  kill %1 2>/dev/null || true
}

@test "switch: help lists ZMX_CLIENT, which callers look for" {
  run "$ZMX" help < /dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"ZMX_CLIENT"* ]]
}
