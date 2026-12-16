#!/usr/bin/env bats
# Taking over a PTY that already runs: `zmx create|attach --pty-fd` and
# `zmx adopt` (zmx-adopt, Linux only).

load test_helper

eval "helper_$(declare -f teardown)"
teardown() {
  local pid
  for pid in $(cat "$BATS_TEST_TMPDIR/pids" 2>/dev/null); do
    kill "$pid" 2>/dev/null || true
  done
  helper_teardown
}

# pty_create <session> [zmx create args...]: start bash on a new PTY and hand
# its master to `zmx create --pty-fd`. Prints bash's pid; exits with zmx's status.
pty_create() {
  python3 - "$ZMX" "$@" 3>&- <<'PY'
import os, pty, subprocess, sys
zmx, name, extra = sys.argv[1], sys.argv[2], sys.argv[3:]
pid, master = pty.fork()
if pid == 0:
    os.environ.pop("ZMX_SESSION", None)
    os.execvp("bash", ["bash", "--norc", "--noprofile", "-i"])
with open(os.path.join(os.environ["BATS_TEST_TMPDIR"], "pids"), "a") as f:
    f.write(f"{pid}\n")
os.set_inheritable(master, True)
r = subprocess.run([zmx, "create", "--pty-fd", str(master), *extra, name],
                   pass_fds=[master], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
print(pid)
sys.exit(r.returncode)
PY
}

# start_terminal: a stand-in for a terminal emulator, detached: it holds the
# master of a PTY running bash and copies what bash prints to term.log. Both
# let any process ptrace them, so that zmx-adopt needs no root. Sets EMU and
# SHELL_PID.
start_terminal() {
  local info="$BATS_TEST_TMPDIR/term.info"
  cat > "$BATS_TEST_TMPDIR/term.py" <<'PY'
import ctypes, os, pty, sys
libc = ctypes.CDLL(None, use_errno=True)
PR_SET_PTRACER, PR_SET_PTRACER_ANY = 0x59616D61, ctypes.c_ulong(-1)
libc.prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0)
info, log = sys.argv[1], sys.argv[2]
pid, master = pty.fork()
if pid == 0:
    libc.prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0)
    os.environ.pop("ZMX_SESSION", None)
    os.execvp("bash", ["bash", "--norc", "--noprofile", "-i"])
with open(info + ".tmp", "w") as f:
    f.write(f"{os.getpid()} {pid}\n")
os.rename(info + ".tmp", info)
with open(log, "wb", buffering=0) as out:
    while True:
        try:
            data = os.read(master, 4096)
        except OSError:
            break
        if not data:
            break
        out.write(data)
PY
  setsid -f python3 "$BATS_TEST_TMPDIR/term.py" "$info" "$BATS_TEST_TMPDIR/term.log" \
    > "$BATS_TEST_TMPDIR/term.out" 2>&1 < /dev/null 3>&-
  local i=0
  while [[ ! -f "$info" ]] && (( i++ < 50 )); do sleep 0.1; done
  read -r EMU SHELL_PID < "$info"
  echo "$EMU" >> "$BATS_TEST_TMPDIR/pids"
  echo "$SHELL_PID" >> "$BATS_TEST_TMPDIR/pids"
  # Let bash start before anything ptraces it.
  i=0
  while ! grep -q '\$' "$BATS_TEST_TMPDIR/term.log" 2>/dev/null && (( i++ < 50 )); do sleep 0.1; done
}

# zmx adopt finds zmx-adopt on PATH, as an installed zmx does.
zmx_adopt() {
  PATH="$(dirname "$ZMX"):$PATH" "$ZMX" adopt "$@"
}

skip_unless_adopt() {
  [[ "$(uname -s)" == Linux ]] || skip "zmx-adopt is Linux only"
  [[ -x "$(dirname "$ZMX")/zmx-adopt" ]] || skip "zmx-adopt is not built"
  local scope
  scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo 0)
  (( scope < 2 )) || skip "ptrace_scope $scope forbids ptrace without root"
}

wait_gone() {
  local pid="$1" i=0
  while kill -0 "$pid" 2>/dev/null && (( i++ < 50 )); do sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null
}

@test "pty-fd: create serves a PTY that already runs a shell" {
  local shell
  shell=$(pty_create test-pf-create)
  wait_for_session test-pf-create

  run "$ZMX" list
  [[ "$output" == *"name=test-pf-create"$'\t'"pid=$shell"$'\t'* ]]

  "$ZMX" send test-pf-create 'printf "PF_%s\n" OK' $'\r'
  wait_for_output test-pf-create PF_OK

  "$ZMX" kill test-pf-create
  wait_gone "$shell"
}

@test "pty-fd: rejects an fd that is not a PTY master" {
  run "$ZMX" create --pty-fd 0 test-pf-notpty < /dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"fd 0 is not the master of a PTY"* ]]
  ! "$ZMX" list --short | grep -qx test-pf-notpty
}

@test "pty-fd: rejects a command and a missing number" {
  run "$ZMX" create --pty-fd 0 test-pf-cmd true
  [ "$status" -eq 1 ]
  [[ "$output" == *"--pty-fd takes no command"* ]]

  run "$ZMX" attach --pty-fd test-pf-num
  [ "$status" -eq 1 ]
  [[ "$output" == *"--pty-fd requires a file descriptor number"* ]]
}

@test "pty-fd: an existing session is left as it is" {
  "$ZMX" create test-pf-dup sleep 30
  wait_for_session test-pf-dup
  local before
  before=$("$ZMX" list | grep -F "name=test-pf-dup")

  run pty_create test-pf-dup
  [ "$status" -eq 1 ]
  [[ "$output" == *'session "test-pf-dup" already exists'* ]]
  [ "$("$ZMX" list | grep -F "name=test-pf-dup")" = "$before" ]
}

@test "pty-fd: attach creates the session and attaches to it" {
  python3 - "$ZMX" test-pf-attach 3>&- <<'PY' &
import os, pty, select, subprocess, sys, time
zmx, name = sys.argv[1], sys.argv[2]
env = {k: v for k, v in os.environ.items() if k != "ZMX_SESSION"}
pid, master = pty.fork()
if pid == 0:
    os.execvpe("bash", ["bash", "--norc", "--noprofile", "-i"], env)
with open(os.path.join(os.environ["BATS_TEST_TMPDIR"], "pids"), "a") as f:
    f.write(f"{pid}\n")
client_master, client_slave = pty.openpty()
os.set_inheritable(master, True)
proc = subprocess.Popen([zmx, "attach", "--pty-fd", str(master), name], pass_fds=[master],
                        stdin=client_slave, stdout=client_slave, stderr=client_slave, env=env)
os.close(master)
deadline = time.monotonic() + 10
while time.monotonic() < deadline and proc.poll() is None:
    if select.select([client_master], [], [], 0.05)[0]:
        try:
            os.read(client_master, 65536)
        except OSError:
            break
if proc.poll() is None:
    proc.kill()
    proc.wait(timeout=5)
PY
  wait_for_session test-pf-attach
  wait_for_clients test-pf-attach 1
}

@test "unknown command: an error when no zmx-<command> is on PATH" {
  run "$ZMX" no-such-command
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown command "no-such-command"'* ]]
}

@test "adopt: moves a running terminal into a session" {
  skip_unless_adopt
  start_terminal

  run zmx_adopt -d test-ad-move "$SHELL_PID"
  [ "$status" -eq 0 ]
  wait_for_session test-ad-move

  run "$ZMX" list
  [[ "$output" == *"name=test-ad-move"$'\t'"pid=$SHELL_PID"$'\t'* ]]

  "$ZMX" send test-ad-move 'printf "AD_%s\n" OK' $'\r'
  wait_for_output test-ad-move AD_OK
  # The stand-in terminal lost its PTY, as a terminal window would.
  wait_gone "$EMU"
  ! grep -q AD_OK "$BATS_TEST_TMPDIR/term.log"

  "$ZMX" kill test-ad-move
  wait_gone "$SHELL_PID"
}

@test "adopt: an existing session name leaves the terminal where it is" {
  skip_unless_adopt
  "$ZMX" create test-ad-dup sleep 30
  wait_for_session test-ad-dup
  start_terminal

  run zmx_adopt -d test-ad-dup "$SHELL_PID"
  [ "$status" -eq 1 ]
  [[ "$output" == *'session "test-ad-dup" already exists'* ]]
  sleep 0.3
  kill -0 "$EMU"
}

@test "adopt: refuses a process that already runs in zmx" {
  skip_unless_adopt
  "$ZMX" create test-ad-in sleep 30
  wait_for_session test-ad-in
  local pid
  pid=$("$ZMX" list | grep -F "name=test-ad-in" | sed -E 's/.*pid=([0-9]+).*/\1/')

  run zmx_adopt -d test-ad-other "$pid"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already runs in zmx session test-ad-in"* ]]
}
