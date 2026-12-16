---
title: Adopt a running terminal
description: Move a terminal that is already running into a zmx session
keywords: [zmx, adopt, reptyr, pty, pty-fd]
toc: 3
---

## move a terminal into a session

From another terminal, on Linux:

```bash
zmx adopt <name> <pid>
```

`<pid>` is any process in the terminal to move (`ps -t pts/<N>` lists them). All its processes move into the new
session `<name>` and `zmx adopt` attaches to it; `-d` only creates it. The old window loses its terminal.

The screen starts empty until the program redraws: full-screen programs do at once, a shell at its next prompt.

## permissions

zmx adopt uses ptrace, as [reptyr](https://github.com/nelhage/reptyr) does. Where the kernel refuses it (with
`kernel.yama.ptrace_scope=1`, Ubuntu's default, and for the terminal of an SSH login) it runs that step through
`sudo`. Outside SSH logins, this makes sudo unnecessary:

```bash
sudo sysctl kernel.yama.ptrace_scope=0
```

## limits

- Linux only, and not for a process that already runs in zmx.
- The adopted processes lack `ZMX_SESSION`, so `zmx attach <other>` run among them nests instead of switching.

## for programs: --pty-fd

A program that holds a PTY's master, such as a terminal emulator, hands the PTY to zmx with:

```bash
zmx attach --pty-fd <N> <name>    # or zmx create --pty-fd <N> <name>
```

`<N>` is the master's file descriptor, inherited by zmx; `<name>` must be new, with no command after it. Close your
own copy of the master once zmx has started, or it takes output away from the session.
