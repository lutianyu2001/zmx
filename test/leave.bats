#!/usr/bin/env bats
# What a client writes to its terminal when it leaves its session: the session
# info user variables with empty values, after the terminal reset. `zmx attach`
# needs a tty, so the client runs in a pty.

load test_helper

# The report of a client that is in no session any more.
LEFT=$'\e]1337;SetUserVar=zmx_session=\a\e]1337;SetUserVar=zmx_foreground=\a\e]1337;SetUserVar=zmx_client=\a\e]1337;SetUserVar=zmx_features=\a'
# What the client resets its terminal with when it ends.
RESET=$'\ec\e]110\e\\\e]111\e\\\e]112\e\\'

# pty_client <out> <attach args...>: run `zmx attach <args...>` in a pty until
# the client exits (at most 15 seconds), saving all it wrote to <out>. With
# PTY_TYPE set, those bytes are typed a second after attaching; with
# PTY_STDOUT set, the client's stdout is that file instead of the pty.
pty_client() {
  local out="$1"
  shift
  python3 - "$ZMX" "$out" "$@" 3>&- <<'PY'
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

zmx, out_path, args = sys.argv[1], sys.argv[2], sys.argv[3:]
env = {k: v for k, v in os.environ.items() if k != "ZMX_SESSION"}
env.update(SHELL="/bin/sh", TERM="xterm-256color")
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
stdout = open(os.environ["PTY_STDOUT"], "wb") if os.environ.get("PTY_STDOUT") else slave
proc = subprocess.Popen([zmx, "attach", *args], stdin=slave, stdout=stdout, stderr=slave, env=env)
os.close(slave)
out = open(out_path, "wb", buffering=0)
typed = os.environ.get("PTY_TYPE", "").encode()
type_at = time.monotonic() + 1
deadline = time.monotonic() + 15
exited_at = None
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
    elif exited_at is not None and time.monotonic() - exited_at > 0.3:
        break
    if exited_at is None and proc.poll() is not None:
        exited_at = time.monotonic()
if proc.poll() is None:
    proc.kill()
    proc.wait(timeout=5)
PY
}

# wait_for_exit <job>: wait until the background pty_client has ended.
wait_for_exit() {
  wait "$1" 2>/dev/null || true
}

# ends_with_left <file>: the client's last bytes are the terminal reset, then
# the report that it left.
ends_with_left() {
  local expected="$BATS_TEST_TMPDIR/expected"
  printf '%s%s' "$RESET" "$LEFT" > "$expected"
  cmp <(tail -c "$(wc -c < "$expected")" "$1") "$expected"
}

@test "leave: the detach key is followed by the report" {
  local out="$BATS_TEST_TMPDIR/out"
  PTY_TYPE=$'\x1c' pty_client "$out" test-lv-key sleep 30
  ends_with_left "$out"
}

@test "leave: a client detached from outside reports it" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_client "$out" test-lv-detach sleep 30 3>&- &
  wait_for_clients test-lv-detach 1
  ZMX_SESSION=test-lv-detach "$ZMX" detach
  wait_for_exit $!
  ends_with_left "$out"
}

@test "leave: the session ending is reported" {
  local out="$BATS_TEST_TMPDIR/out"
  pty_client "$out" test-lv-end sleep 30 3>&- &
  wait_for_clients test-lv-end 1
  "$ZMX" kill test-lv-end
  wait_for_exit $!
  ends_with_left "$out"
}

@test "leave: a switch reports only the new session, and leaving that one is reported" {
  "$ZMX" run test-lv-to -d sleep 30
  wait_for_session test-lv-to
  local out="$BATS_TEST_TMPDIR/out"
  pty_client "$out" test-lv-from sleep 30 3>&- &
  wait_for_clients test-lv-from 1

  ZMX_SESSION=test-lv-from "$ZMX" attach test-lv-to
  wait_for_clients test-lv-to 1
  # The new session's name has reached the terminal before the client leaves.
  local arrived=$'\e]1337;SetUserVar=zmx_session='"$(printf test-lv-to | base64)"$'\a'
  local i
  for i in $(seq 1 50); do
    grep -qF "$arrived" "$out" && break
    sleep 0.1
  done
  ZMX_SESSION=test-lv-to "$ZMX" detach
  wait_for_exit $!

  ends_with_left "$out"
  # Left once, at the end: not between the two sessions.
  [ "$(grep -aoF $'SetUserVar=zmx_session=\a' "$out" | wc -l)" -eq 1 ]
  grep -qF "$arrived" "$out"
}

@test "leave: nothing is reported when stdout is not a terminal" {
  local out="$BATS_TEST_TMPDIR/out" stdout="$BATS_TEST_TMPDIR/stdout"
  PTY_STDOUT="$stdout" PTY_TYPE=$'\x1c' pty_client "$out" test-lv-file sleep 30
  ! grep -aqF $'SetUserVar=zmx_session=\a' "$stdout"
  ! grep -aqF $'SetUserVar=zmx_session=\a' "$out"
}
