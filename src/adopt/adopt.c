// zmx-adopt: move a terminal that is already running into a zmx session.
//
// It takes the PTY master away from the program that holds it (an sshd, a
// terminal emulator) with reptyr's steal_pty(), and hands it to
// `zmx create --pty-fd`, so that the processes on the PTY carry on inside a
// session with nothing left between them and zmx. `zmx adopt` runs it.
//
// Stealing needs ptrace on the terminal's program and on the session leader.
// When the kernel refuses (Yama's ptrace_scope, an sshd that is not dumpable),
// it runs itself again through sudo in a mode that only steals the PTY and
// sends it back over a Unix socket, so that the session is still the user's.

#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "reptyr.h"

#define SEND_PTY_FLAG "--send-pty"

static const char usage[] =
    "usage: zmx adopt [-d] <name> <pid>\n"
    "\n"
    "Moves the terminal that <pid> runs in into a new session <name>, with\n"
    "every process on it, and attaches to the session (-d: only creates it).\n"
    "Asks sudo when the kernel does not let it take the terminal over.\n";

// reptyr's code reports through these three.

static void vreport(const char *msg, va_list ap) {
    size_t len = strlen(msg);
    fputs("zmx adopt: ", stderr);
    vfprintf(stderr, msg, ap);
    if (len == 0 || msg[len - 1] != '\n') fputc('\n', stderr);
}

void die(const char *msg, ...) {
    va_list ap;
    va_start(ap, msg);
    vreport(msg, ap);
    va_end(ap);
    exit(1);
}

void error(const char *msg, ...) {
    va_list ap;
    va_start(ap, msg);
    vreport(msg, ap);
    va_end(ap);
}

void debug(const char *msg, ...) {
    (void)msg;
}

static void fail(const char *msg, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void fail(const char *msg, ...) {
    va_list ap;
    va_start(ap, msg);
    vreport(msg, ap);
    va_end(ap);
    exit(1);
}

static pid_t parse_pid(const char *s) {
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno || !*s || *end || v < 1 || v > INT_MAX) return -1;
    return (pid_t)v;
}

// The tty_nr field of /proc/<pid>/stat: the process's controlling terminal,
// 0 when it has none, -1 when the process cannot be read.
static long proc_tty(const char *pid) {
    char path[64], buf[1024];
    snprintf(path, sizeof path, "/proc/%s/stat", pid);
    FILE *f = fopen(path, "re");
    if (!f) return -1;
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = 0;
    // The command name may hold spaces and parentheses: fields start after
    // the last ')'. Then: state ppid pgrp session tty_nr.
    char *p = strrchr(buf, ')');
    char state;
    long ppid, pgrp, session, tty;
    if (!p || sscanf(p + 1, " %c %ld %ld %ld %ld", &state, &ppid, &pgrp, &session, &tty) != 5) return -1;
    return tty;
}

// The value of `name` in the environment <pid> started with, or NULL.
static char *proc_env(pid_t pid, const char *name, char *buf, size_t size) {
    char path[64];
    snprintf(path, sizeof path, "/proc/%d/environ", (int)pid);
    FILE *f = fopen(path, "re");
    if (!f) return NULL;
    size_t n = fread(buf, 1, size - 1, f);
    fclose(f);
    buf[n] = 0;
    size_t name_len = strlen(name);
    for (char *p = buf; p < buf + n; p += strlen(p) + 1) {
        if (strncmp(p, name, name_len) == 0 && p[name_len] == '=') return p + name_len + 1;
    }
    return NULL;
}

static int self_exe(char *out, size_t size) {
    ssize_t len = readlink("/proc/self/exe", out, size - 1);
    if (len <= 0) return -1;
    out[len] = 0;
    return 0;
}

// zmx itself: the one installed beside this program, else the first on PATH.
static int find_zmx(char *out, size_t size) {
    char self[PATH_MAX];
    if (self_exe(self, sizeof self) == 0) {
        char *slash = strrchr(self, '/');
        if (slash) {
            *slash = 0;
            snprintf(out, size, "%s/zmx", self);
            if (access(out, X_OK) == 0) return 0;
        }
    }
    const char *path = getenv("PATH");
    if (!path) return -1;
    while (*path) {
        const char *colon = strchr(path, ':');
        size_t len = colon ? (size_t)(colon - path) : strlen(path);
        if (len > 0) {
            snprintf(out, size, "%.*s/zmx", (int)len, path);
            if (access(out, X_OK) == 0) return 0;
        }
        path += len;
        if (*path == ':') path++;
    }
    return -1;
}

// Runs argv and waits for it; returns its exit status, or -1.
static int run(char *const argv[]) {
    pid_t child = fork();
    if (child < 0) return -1;
    if (child == 0) {
        execv(argv[0], argv);
        _exit(127);
    }
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// Whether `zmx list --short` names the session already.
static int session_exists(const char *zmx, const char *name) {
    const char *prefix = getenv("ZMX_SESSION_PREFIX");
    char full[512];
    snprintf(full, sizeof full, "%s%s", prefix ? prefix : "", name);

    int pipefd[2];
    if (pipe(pipefd) < 0) return 0;
    pid_t child = fork();
    if (child < 0) return 0;
    if (child == 0) {
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[0]);
        close(pipefd[1]);
        execl(zmx, "zmx", "list", "--short", (char *)NULL);
        _exit(127);
    }
    close(pipefd[1]);
    FILE *f = fdopen(pipefd[0], "r");
    int found = 0;
    char line[512];
    while (f && fgets(line, sizeof line, f)) {
        line[strcspn(line, "\n")] = 0;
        if (strcmp(line, full) == 0) found = 1;
    }
    if (f) fclose(f);
    waitpid(child, NULL, 0);
    return found;
}

// --send-pty <socket> <pid>, run as root through sudo: steal the PTY and send
// its master to the socket of the zmx-adopt that ran sudo.
static int send_pty_main(const char *sock_path, const char *pid_arg) {
    pid_t pid = parse_pid(pid_arg);
    if (pid < 0) fail("invalid pid: %s", pid_arg);

    // Only the invoking user's own terminals: their session will serve it.
    const char *sudo_uid = getenv("SUDO_UID");
    struct stat st;
    char proc[64];
    snprintf(proc, sizeof proc, "/proc/%d", (int)pid);
    if (!sudo_uid || stat(proc, &st) < 0 || (long)st.st_uid != atol(sudo_uid))
        fail("process %d is not yours", (int)pid);

    int fd = -1;
    int err = steal_pty(pid, &fd);
    if (err) fail("cannot take over the terminal of %d: %s", (int)pid, strerror(err));

    int sock = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (sock < 0) fail("socket: %s", strerror(errno));
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", sock_path);

    char byte = 0;
    struct iovec iov = {.iov_base = &byte, .iov_len = 1};
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(int))];
    } control;
    memset(&control, 0, sizeof control);
    struct msghdr msg = {
        .msg_name = &addr,
        .msg_namelen = sizeof addr,
        .msg_iov = &iov,
        .msg_iovlen = 1,
        .msg_control = control.buf,
        .msg_controllen = sizeof control.buf,
    };
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &fd, sizeof(int));
    if (sendmsg(sock, &msg, 0) < 0) fail("cannot hand the terminal back: %s", strerror(errno));
    return 0;
}

// Steal through `sudo zmx-adopt --send-pty`; returns the master fd, or -1
// after saying why.
static int steal_with_sudo(pid_t pid) {
    char self[PATH_MAX];
    if (self_exe(self, sizeof self) < 0) {
        error("cannot find this program's own path");
        return -1;
    }

    char dir[] = "/tmp/zmx-adopt.XXXXXX";
    if (!mkdtemp(dir)) {
        error("mkdtemp: %s", strerror(errno));
        return -1;
    }
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s/sock", dir);

    int fd = -1;
    int sock = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (sock < 0 || bind(sock, (struct sockaddr *)&addr, sizeof addr) < 0) {
        error("socket: %s", strerror(errno));
        goto out;
    }

    error("taking over that terminal needs root: asking sudo");

    // As system() does: Ctrl+C at sudo's prompt ends sudo, and this process
    // lives on to clean up.
    struct sigaction ignore = {.sa_handler = SIG_IGN}, old_int, old_quit;
    sigaction(SIGINT, &ignore, &old_int);
    sigaction(SIGQUIT, &ignore, &old_quit);

    char pid_arg[16];
    snprintf(pid_arg, sizeof pid_arg, "%d", (int)pid);
    pid_t child = fork();
    if (child == 0) {
        sigaction(SIGINT, &old_int, NULL);
        sigaction(SIGQUIT, &old_quit, NULL);
        execlp("sudo", "sudo", "--", self, SEND_PTY_FLAG, addr.sun_path, pid_arg, (char *)NULL);
        _exit(127);
    }
    int status = -1;
    if (child > 0) {
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    }
    sigaction(SIGINT, &old_int, NULL);
    sigaction(SIGQUIT, &old_quit, NULL);

    if (child < 0 || !WIFEXITED(status)) {
        error("sudo did not finish");
        goto out;
    }
    if (WEXITSTATUS(status) == 127) {
        error("cannot run sudo: run zmx adopt as root, or allow ptrace (sysctl kernel.yama.ptrace_scope=0)");
        goto out;
    }
    if (WEXITSTATUS(status) != 0) goto out; // it said why

    char byte;
    struct iovec iov = {.iov_base = &byte, .iov_len = 1};
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr msg = {
        .msg_iov = &iov,
        .msg_iovlen = 1,
        .msg_control = control.buf,
        .msg_controllen = sizeof control.buf,
    };
    if (recvmsg(sock, &msg, MSG_DONTWAIT) < 0) {
        error("no terminal came back from sudo: %s", strerror(errno));
        goto out;
    }
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    if (!cm || cm->cmsg_type != SCM_RIGHTS || cm->cmsg_len < CMSG_LEN(sizeof(int))) {
        error("no terminal came back from sudo");
        goto out;
    }
    memcpy(&fd, CMSG_DATA(cm), sizeof(int));

out:
    if (sock >= 0) close(sock);
    unlink(addr.sun_path);
    rmdir(dir);
    return fd;
}

int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], SEND_PTY_FLAG) == 0) return send_pty_main(argv[2], argv[3]);

    int detached = 0;
    const char *name = NULL, *pid_arg = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            fputs(usage, stdout);
            return 0;
        } else if (strcmp(argv[i], "-d") == 0) {
            detached = 1;
        } else if (!name) {
            name = argv[i];
        } else if (!pid_arg) {
            pid_arg = argv[i];
        } else {
            fputs(usage, stderr);
            return 2;
        }
    }
    if (!name || !pid_arg) {
        fputs(usage, stderr);
        return 2;
    }

    pid_t pid = parse_pid(pid_arg);
    if (pid < 0) fail("invalid pid: %s", pid_arg);

    // Everything that could still go wrong is checked before the terminal is
    // taken: once it is, its old window is gone, and a session that cannot be
    // made would leave the processes on it without a terminal.
    char proc[64];
    struct stat st;
    snprintf(proc, sizeof proc, "/proc/%d", (int)pid);
    if (stat(proc, &st) < 0) fail("no process %d", (int)pid);
    if (st.st_uid != getuid()) fail("process %d is not yours", (int)pid);

    long tty = proc_tty(pid_arg);
    if (tty <= 0) fail("process %d runs in no terminal", (int)pid);
    if (tty == proc_tty("self")) fail("process %d runs in this terminal: run zmx adopt from another one", (int)pid);

    char env_buf[65536];
    const char *in_session = proc_env(pid, "ZMX_SESSION", env_buf, sizeof env_buf);
    if (in_session && *in_session) fail("process %d already runs in zmx session %s", (int)pid, in_session);

    if (strchr(name, '/') || strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
        fail("invalid session name: %s", name);

    char zmx[PATH_MAX];
    if (find_zmx(zmx, sizeof zmx) < 0) fail("cannot find zmx on PATH");
    if (session_exists(zmx, name)) fail("session \"%s\" already exists", name);

    int fd = -1;
    int err = steal_pty(pid, &fd);
    if (err == EPERM && geteuid() != 0) {
        fd = steal_with_sudo(pid);
        if (fd < 0) return 1;
    } else if (err) {
        fail("cannot take over the terminal of %d: %s", (int)pid, strerror(err));
    }

    // The session starts where the process is, as `zmx attach` would.
    snprintf(proc, sizeof proc, "/proc/%d/cwd", (int)pid);
    if (chdir(proc) < 0) {}

    char fd_arg[16];
    snprintf(fd_arg, sizeof fd_arg, "%d", fd);
    char *create[] = {zmx, "create", "--pty-fd", fd_arg, (char *)name, NULL};
    if (run(create) != 0) {
        // Rare after the checks above, but the terminal must not be lost.
        static char fallback[512];
        snprintf(fallback, sizeof fallback, "%s-%d", name, (int)pid);
        create[4] = fallback;
        if (run(create) != 0) fail("cannot create a session for the terminal of %d", (int)pid);
        error("made session \"%s\" instead", fallback);
        name = fallback;
    }
    close(fd);

    if (detached) return 0;
    execl(zmx, "zmx", "attach", name, (char *)NULL);
    fail("cannot run %s: %s", zmx, strerror(errno));
}
