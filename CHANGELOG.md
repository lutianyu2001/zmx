# Changelog

Use spec: https://common-changelog.org/

## Staged

- Keep soft-wrapped lines wrapped when replaying a session on attach, so they reflow when the client is resized instead of staying cut at the old width

### Changed

- **Breaking:** `zmx attach <other>` with `ZMX_SESSION` and `ZMX_CLIENT=<id>` fails, with exit status 2, when the session has no such client, instead of succeeding without having switched anyone; a `ZMX_CLIENT` that is not a client id is an error instead of switching the leader
- **Breaking:** The client id reported as `zmx_client` is random, written as seven hex digits such as `0a3f9c1`, instead of a decimal number counted from 1 in each session, so that sessions of the same name on two hosts do not share ids; `ZMX_CLIENT` still takes the decimal ids of sessions started by an older `zmx`

### Added

- `zmx create` starts a session without attaching
- `zmx run <name> --vt` preserves terminal escape sequences in the command output
- `zmx attach --min-window` sizes a session's PTY to the smallest cols and rows among attached clients
- Attaching now reports the session name and foreground process to the terminal as `zmx_session` and `zmx_foreground` user variables
- Release archives include zmx's `LICENSE` and, in `third-party/`, the licenses of the libraries compiled into the binary
- `zmx list` reports the process in the foreground of each session as `fg=<name>`
- Attached terminals are told again, through the `zmx_foreground` user variable, when the session's foreground process changes
- Attaching replays the program status reports (OSC 7501) that the session's programs sent while the terminal was not attached
- Attaching reports the terminal's own client id as the `zmx_client` user variable; `zmx attach <other>` inside a session with `ZMX_CLIENT=<id>` switches that client, leader or not, where without it the leader switches
- `zmx adopt <name> <pid>` moves a terminal that is already running, with its processes, into a new session (Linux; the `zmx-adopt` program, built on reptyr, which Linux release archives carry)
- `zmx create --pty-fd <N>` and `zmx attach --pty-fd <N>` serve a PTY whose master the calling program passes as file descriptor `N`, with the processes already on it
- A command zmx does not know runs `zmx-<command>` from `PATH`
- A client that leaves its session tells the terminal so: it sets the `zmx_session`, `zmx_foreground` and `zmx_client` user variables to an empty value as the last thing it writes
- `zmx detach` with `ZMX_SESSION` and `ZMX_CLIENT=<id>` detaches that client alone; its exit status is 2 when the session has no such client, and 3 when the session's daemon is older than this request
- `zmx version` lists, as `features`, what a program that drives zmx may need to know of the binary: `detach-client` and `report-leaving`; attaching reports what the session's daemon can be asked as the `zmx_features` user variable

### Fixed

- The `.sha256` file of each release archive names the archive itself, so `sha256sum -c` works on it
- `zmx kill` no longer waits forever on a daemon that stopped responding: it gives up after 5 seconds and exits non-zero, and `zmx kill --force` then sends the daemon SIGTERM, then SIGKILL, instead of only deleting its socket
- Commands no longer hang on a daemon whose connection queue is full, and on macOS no longer delete such a daemon's socket as if the daemon were gone
- Ending a session no longer kills the processes its shell started with `nohup` when they share the shell's process group, as they do in a non-interactive shell

## v1.0.2 - 2026-11-24

### Fixed

- Default an empty `TERM` to `xterm-256color` when starting a session
- Allow Ctrl C, SIGTERM, and SIGHUP to stop the client while `zmx attach` moves its terminal to another session
- Prevent daemon shutdown crashes caused by freeing the caller-owned socket path with a different allocator
- Stop applying a switching client's original `--labels` and command to the session it switches to ([#319](https://github.com/neurosnap/zmx/issues/319))
- Stop rewriting OSC `133;A` prompt marks, which left duplicate multi-line prompts after a resize ([#326](https://github.com/neurosnap/zmx/issues/326))
- `zmx write` race condition causing output to be written during canonical mode gets cut-off
- Subscribe clients to output before broadcasting

# v1.0.1 - 2026-11-06

### Fixed

- Release binaries translate `src/c.h` for their own target, not the build host's, so macOS binaries built on Linux resize sessions again

## v1.0.0 - 2026-11-06

This release sets a milestone for the maturity of this project. I have been daily driving zmx for almost a year at this point with very minor issues.

Because of the IPC changes made to this project I also want the ABI contract to be more reliably frozen and a v1 release reinforces that contract this project makes with users.

### Breaking

- Standardized IPC header and payloads to 8-byte aligned `extern struct` layouts. Daemons and clients must be on the same version
- Dropped legacy pre-0.7.0 resize framing

### Added

- zmx as a zig package
- Completions for [`yash`](https://magicant.github.io/yash/)
- History command now accepts --screen (print only active screen) and --scrollback (num of rows to print)
- Support for OpenBSD

### Changed

- Upgraded to zig 0.17
- IPC messages now carry an explicit `protocol_version` field
- The daemon now responds with `Tag.Unsupported` (255) when receiving unknown IPC tags

### Fixed

- Stop classifying complete kitty keyboard status replies (`CSI ? flags u`) as user input for leader selection
- Prevent infinite loop in `mkdirAll` when directory path contains a dangling symlink
- Prevent terminal and kitty keyboard queries from taking leadership control
- Fixed missing terminal snapshot when attaching to a session originally started detached or via `zmx run`
- Don't drop a client's unread input on hangup
- Restore the terminal when the client gets SIGHUP, SIGTERM, or SIGINT
- Ability to zmx write files larger than the PTY input buffer
- Replay cursor style on re-attach
- Reset colors before clearing the screen on attach

## v0.8.1 - 2026-09-05

### Fixed

- Make ghostty's max_scrollback_lines canonical source of scrollback buffer

## v0.8.0 - 2026-09-03

### Added

- We now track cwd changes via OSC7
- Replay window title on attach
- `ZMX_NO_DETACH_KEY` env var to disable `ctrl+\` keybinding
- Added `--labels` flag to attach command
  - e.g. `zmx attach --labels "project=pico env=prod" pico`
  - e.g. `zmx attach --labels "$(zmx get pico)" pico.sub`
- New command `zmx print-env` which prints the leader's tracked env vars

### Fixed

- Clear screen when switching sessions to prevent term state corruption
- Stray NUL byte in the OSC 7 sequence replayed on attach
- The OSC 7 cwd is now decoded before the chdir, so a new session can start in a directory whose name needed percent-encoding
- CLI commands now respond with correct error exist codes
- Various re-attach handling bugs

### Changed

- Upgraded to zig v0.16
- `zmx list` replaced `start_dir` with `cwd`
- Storing 2k lines of scrollback buffer (like tmux) for each session
- `ZMX_TASK_COMPLETED` task marker now includes a 4ch hex id to ensure no collisions from nested task runs
  - `ZMX_TASK_COMPLETED:{id}:0`

## v0.7.1 - 2026-08-27

### Fixed

- Prevent `v0.6.0` daemons from hanging when connecting from `v0.7.0` clients

## v0.7.0 - 2026-07-23

### Added

- Label system for sessions:
  - `zmx set <name> k=v ...` to attach key=value labels to live sessions
  - `zmx set <name> key=` to remove a specific label (empty value = delete)
  - `zmx get <name>` to read labels from a session
  - `zmx get <name> key` to print a single value
  - `zmx clear <name>` to remove all labels
  - `zmx list` now shows labels by default as tab-separated fields

### Fixed

- `zmx run` will now detect heredocs and add the completion marker to a newline
- Race between `zmx kill X; zmx run X`
- Improved claim leader detection
- `zmx send` no longer claims client leadership or triggers a resize probe
- Improved `ctrl+\` key detection
- Support for linux kernel < 4.11 by avoiding statx calls

### Changed

- *BREAKING* We now store logs inside of `XDG_STATE_DIR`
- *BREAKING* `zmx run` when creating session it runs `bash` instead of `$SHELL`
  - There are just too many edge cases with tracking exit status in other shells which makes `zmx run` much less useful for task management.
  - This means when using `zmx run` the target shell must have support for `$?` exit code tracking
- *BREAKING* `zmx tail` now strips ansi escape codes

## v0.6.0 - 2026-05-16

### Added

- `zmx send` send raw bytes to session without ZMX completion marker or auto-newline
- `zmx print` send raw bytes to client's stdout
- `zmx ls` is accepted as an alias for `zmx list`
- Added `--help` flag for all commands (it just returns the main help cmd for now)

### Fixed

- An idle daemon (no clients, no PTY traffic) used to ignore SIGTERM indefinitely.
- An idle attached client used to ignore SIGWINCH until the next keystroke or daemon output.
- Don't kill all sessions when `.Info` ipc event changed
- Reset terminal emulator to default state on detach

### Changed

- `zmx wait` output will tail the last 20 lines of every task that failed
- Detaching from a session will now do a full terminal reset

## v0.5.0 - 2026-04-16

### Added

- New client leader policy: last client to send user input bytes (non-ansi escape codes) becomes the leader
  - The client leader controls resizing and any other terminal state changes
  - Non-leader clients are read-only until they send user input bytes and takeover leadership
  - When a leader is promoted we immediately resize to their window size
- `zmx attach` now lets users switch to another session from within a session
- `zmx tail` will receive all outout from sessions in read-only mode
- `zmx write` will pipe data from stdin, convert to base64, chunk, and send data through pty to write to a file

### Changed

- *BREAKING* `zmx run` is now synchonous by default and tails the session
  - Use detached mode (`-d`) for previous behavior
- *BREAKING* `kill` and `wait` now require "\*" suffix for wildcard match sessions
  - e.g. `zmx kill "d.*"`, `zmx kill "*"`, `zmx wait "test*"`
- `zmx run` accepts `--fish` flag to indicate the session's shell is fish
- `zmx kill` now supports multiple args and it will kill sessions that match a prefix
  - e.g. `zmx kill "d.*"` will kill all sessions that match that prefix

### Fixed

- `zmx list` will send "no sessions found" to stderr instead of stdout
- `zmx wait` will send errors to stderr instead of stdout
- Rewrite OSC `133;A` with `redraw=0` to prevent prompt loss on resize

## v0.4.2 - 2026-03-18

### Changed

- `zmx list` renamed keys and made formatting more stable
- More accurate fish completions

### Fixed

- Validate session name length against Unix socket path limit
- Use platform-correct `O_NONBLOCK` for fcntl
- Daemon ignore `SIGPIPE`, handle `EINTR` in poll
- Daemon isolate forked child from parent code path and heap-alloc argv
- `zmx run` stdin regression with `ZMX_TASK_COMPLETED`
- `zmx run` when no client is attached, send DA response query from daemon
- `zmx run` re-quote when using shell meta chars
- `zmx wait` use-after-free
- `zmx wait` time out after 3 polls if no matching sessions are found
- `zmx list` clean up socket on `ConnectionRefused`, not `Timeout`

## v0.4.1 - 2026-02-23

### Fixed

- Update `libghostty` to fix `zig build test`

## v0.4.0 - 2026-02-20

### Added

- New environment variable `ZMX_SESSION_PREFIX` which will be inserted before every session name for every command
- New command `zmx wait` which will stall until all tasks (`zmx run`) are completed.

### Changed

- `zmx version` now returns the socket and log directory locations
- `zmx run` now inserts a `ZMX_TASK_COMPLETED` marker after every run command to indicate when the task is completed and then returns the aggregate exit status

### Fixed

- `libghostty` had a regression that caused `zmx` to crash

## v0.3.0 - 2026-02-01

### Added

- New flag `--vt` for `zmx [hi]story` which prints raw ansi escape codes for terminal session
- New flag `--html` for `zmx [hi]story` which prints html representation of terminal session
- New list flag `zmx [l]ist [--list]` that lists all session names with no extra information
- New command `zmx [c]ompletions <shell>` that outputs auto-completion scripts for a given shell
- List command `zmx list` now shows `started_at` showing working directory when creating session
- List command `zmx list` now shows `cmd` showing command provided when creating session
- List command `zmx list` now shows `→` arrow indicating the current session

### Fixed

- On restore, background colors for whitespace now properly filled
- Spawn login shell instead of normal shell
- Properly cleanup processes (parent and children) during `zmx kill` or SIGTERM

## v0.2.0 - 2025-12-29

### Added

- New command `zmx [hi]story <name>` which prints the session scrollback as plain text
- New command `zmx [r]un <name> <cmd>...` which sends a command without attaching, creating session if needed
- Use `XDG_RUNTIME_DIR` environment variable for socket directory (takes precedence over `TMPDIR` and `/tmp`)

### Changed

- Updated `ghostty-vt` to latest HEAD

### Fixed

- Restore mouse terminal modes on detach
- Restore correct cursor position on re-attach

## v0.1.1 - 2025-12-16

### Changed

- `zmx list`: sort by session name

### Fixed

- Send SIGWINCH to PTY on re-attach
- Use default terminal size if cols and rows are 0

## v0.1.0 - 2025-12-09

### Changed

- **Breaking:** unix socket and log files have been moved from `/tmp/zmx` to `/tmp/zmx-{uid}` with folder/file perms set to user

If you upgraded and need to kill your previous sessions, run `ZMX_DIR=/tmp/zmx zmx kill {sesion}` for each session.

### Added

- Use `TMPDIR` environment variable instead of `/tmp`
- Use `ZMX_DIR` environment variable instead of `/tmp/zmx-{uid}`
- `zmx version` prints the current version of `zmx` and `ghostty-vt`
