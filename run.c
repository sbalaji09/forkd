#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "run.h"

uint64_t hostMarks[T_STEPS];
int tracing;

static const char *hostMarkNames[T_STEPS] = { "main", "ready", "fd", "sent", "exit", "done" };
static uint64_t guestMarks[16];
static uint32_t guestMarkCount;
static char guestPayload[MAX_PAYLOAD];
static volatile sig_atomic_t windowChanged;
static struct termios originalTerminal;

uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

int usage(void) {
    fprintf(stderr,
            "usage:\n"
            "  forkd init <repo-dir> [--name <base>]\n"
            "  forkd create <base-or-dir> [--name <sandbox>] [--allow-host <host>]...\n"
            "  forkd checkpoint <sandbox> [--name <checkpoint>]\n"
            "  forkd fork <sandbox-or-checkpoint> [-n <count>]\n"
            "  forkd diff <sandbox>\n"
            "  forkd merge <sandbox> [--dry-run]\n"
            "  forkd rm [--force] <sandbox-or-checkpoint>...\n"
            "  forkd gc [--dry-run]\n"
            "  forkd list\n"
            "  forkd daemon [--pool <count>]\n"
            "  forkd mcp                         (MCP server on stdio, for Claude Code and other MCP clients)\n"
            "  forkd run <sandbox> [--allow-host <host>]... -- <command> [args...]\n"
            "  forkd shell <sandbox> [--allow-host <host>]... [-- <command> [args...]]\n"
            "\n"
            "  --allow-host lets the sandbox reach <host> over HTTPS (port 443); *.example.com matches subdomains.\n");
    return 2;
}

const char *forkdHomePath(void) {
    static char path[PATH_MAX];
    if (path[0]) return path;
    const char *env = getenv("FORKD_HOME");
    if (env) {
        snprintf(path, sizeof path, "%s", env);
    } else {
        struct passwd *pw = getpwuid(getuid());
        snprintf(path, sizeof path, "%s/.forkd", pw ? pw->pw_dir : "");
    }
    size_t n = strlen(path);
    while (n > 1 && path[n - 1] == '/') path[--n] = '\0';
    return path;
}

int validName(const char *s) {
    if (!isalnum((unsigned char)s[0])) return 0;
    for (; *s; s++) {
        if (!isalnum((unsigned char)*s) && *s != '-' && *s != '_' && *s != '.') return 0;
    }
    return 1;
}

int validHostPattern(const char *pattern) {
    if (!pattern) return 0;
    const char *host = strncmp(pattern, "*.", 2) == 0 ? pattern + 2 : pattern;
    size_t n = strlen(host);
    if (n == 0 || n > 253 || host[0] == '.' || host[n - 1] == '.' || strstr(host, "..")) return 0;
    for (; *host; host++) {
        if (!strchr("abcdefghijklmnopqrstuvwxyz0123456789.-", *host)) return 0;
    }
    return 1;
}

int isDirectory(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

int lockSandbox(const char *name, const char *command) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/sandboxes/%s/lock", forkdHomePath(), name);
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) {
        fprintf(stderr, "forkd: %s: %s\n", path, strerror(errno));
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        char holder[64] = "";
        ssize_t n = pread(fd, holder, sizeof holder - 1, 0);
        holder[n > 0 ? n : 0] = '\0';
        fprintf(stderr, "forkd: sandbox '%s' is busy (%s)\n", name, holder[0] ? holder : "another forkd command");
        close(fd);
        return -1;
    }
    char holder[64];
    int len = snprintf(holder, sizeof holder, "forkd %s, pid %d", command, getpid());
    ftruncate(fd, 0);
    pwrite(fd, holder, len, 0);
    return fd;
}

int daemonAddress(struct sockaddr_un *addr) {
    memset(addr, 0, sizeof *addr);
    addr->sun_family = AF_UNIX;
    int n = snprintf(addr->sun_path, sizeof addr->sun_path, "%s/daemon.sock", forkdHomePath());
    return n < 0 || (size_t)n >= sizeof addr->sun_path ? -1 : 0;
}

static void appendAllow(struct runRequest *r, char *host) {
    r->allow = realloc(r->allow, (r->allowCount + 1) * sizeof *r->allow);
    if (!r->allow) abort();
    r->allow[r->allowCount++] = host;
}

static int addAllowHost(struct runRequest *r, const char *host) {
    char *pattern = strdup(host);
    if (!pattern) abort();
    for (char *p = pattern; *p; p++) *p = (char)tolower((unsigned char)*p);
    if (!validHostPattern(pattern)) {
        fprintf(stderr, "forkd: invalid --allow-host '%s'\n", host);
        free(pattern);
        return -1;
    }
    for (int i = 0; i < r->allowCount; i++) {
        if (strcmp(r->allow[i], pattern) == 0) {
            free(pattern);
            return 0;
        }
    }
    appendAllow(r, pattern);
    return 0;
}

static void addAllowFromMeta(struct runRequest *r, const char *dir) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/meta", dir);
    FILE *f = fopen(path, "r");
    if (!f) return;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    while ((n = getline(&line, &cap, f)) > 0) {
        if (line[n - 1] == '\n') line[--n] = '\0';
        if (strncmp(line, "allow=", 6) != 0) continue;
        char *rest = line + 6, *host;
        while ((host = strsep(&rest, ",")) != NULL) {
            if (host[0] && validHostPattern(host)) appendAllow(r, strdup(host));
        }
        break;
    }
    free(line);
    fclose(f);
}

static off_t fileSize(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 ? st.st_size : 0;
}

int prepareRun(int argc, char *argv[], int shell, struct runRequest *r) {
    if (argc < 2 || !validName(argv[1])) return usage();
    char dir[PATH_MAX];
    snprintf(dir, sizeof dir, "%s/sandboxes/%s", forkdHomePath(), argv[1]);
    addAllowFromMeta(r, dir);
    int i = 2;
    while (i + 1 < argc && strcmp(argv[i], "--allow-host") == 0) {
        if (addAllowHost(r, argv[i + 1]) != 0) return 2;
        i += 2;
    }
    if (i < argc && strcmp(argv[i], "--") == 0) i++;
    if (i >= argc && !shell) return usage();
    r->shell = shell;
    r->length = 0;
    if (i >= argc) {
        memcpy(r->payload, "sh", 3);
        r->length = 3;
    }
    for (; i < argc; i++) {
        size_t n = strlen(argv[i]) + 1;
        if (r->length + n > MAX_PAYLOAD) {
            fprintf(stderr, "forkd: command is too long\n");
            return 2;
        }
        memcpy(r->payload + r->length, argv[i], n);
        r->length += (uint32_t)n;
    }

    snprintf(r->workspace, sizeof r->workspace, "%s/workspace", dir);
    if (!isDirectory(r->workspace)) {
        fprintf(stderr, "forkd: no sandbox named '%s' (create it with: forkd create <base> --name %s)\n", argv[1], argv[1]);
        return 2;
    }
    r->lockFd = lockSandbox(argv[1], shell ? "shell" : "run");
    if (r->lockFd < 0) return 1;
    snprintf(r->consoleLog, sizeof r->consoleLog, "%s/console.log", dir);
    snprintf(r->networkLog, sizeof r->networkLog, "%s/network.log", dir);
    r->networkLogStart = fileSize(r->networkLog);
    signal(SIGPIPE, SIG_IGN);
    return 0;
}

int daemonConnect(void) {
    hostMarks[T_READY] = now();
    struct sockaddr_un addr;
    if (daemonAddress(&addr) != 0) return -1;
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) return -1;
    if (connect(sock, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(sock);
        return -1;
    }
    return sock;
}

static ssize_t receiveWithFd(int sock, char *text, size_t cap, int *fd) {
    struct iovec iov = { .iov_base = text, .iov_len = cap - 1 };
    char control[CMSG_SPACE(sizeof(int))];
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control };
    *fd = -1;
    ssize_t n = recvmsg(sock, &msg, 0);
    text[n > 0 ? n : 0] = '\0';
    struct cmsghdr *cmsg = n > 0 ? CMSG_FIRSTHDR(&msg) : NULL;
    if (cmsg && cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) memcpy(fd, CMSG_DATA(cmsg), sizeof *fd);
    return n;
}

static void printTrace(const char *daemonMarks) {
    fprintf(stderr, "forkd trace: spawn=%s", getenv("FORKD_TRACE"));
    for (int i = 0; i < T_STEPS; i++) fprintf(stderr, " %s=%llu", hostMarkNames[i], hostMarks[i]);
    fprintf(stderr, " %s guest=", daemonMarks);
    for (uint32_t i = 0; i < guestMarkCount; i++) fprintf(stderr, "%s%llu", i ? "," : "", guestMarks[i]);
    fprintf(stderr, "\n");
}

int runOnDaemon(int sock, struct runRequest *r) {
    size_t allowLength = 0;
    for (int i = 0; i < r->allowCount; i++) allowLength += strlen(r->allow[i]) + 1;
    size_t cap = strlen(r->workspace) + allowLength + 32;
    char *request = malloc(cap);
    if (!request) abort();
    size_t len = (size_t)snprintf(request, cap, "run %s\t", r->workspace);
    for (int i = 0; i < r->allowCount; i++) len += (size_t)snprintf(request + len, cap - len, "%s%s", i ? "," : "", r->allow[i]);
    len += (size_t)snprintf(request + len, cap - len, "%s\n", tracing ? "\ttrace" : "");

    char reply[512] = "";
    int fd = -1;
    if (write_all(sock, request, len) != 0 || receiveWithFd(sock, reply, sizeof reply, &fd) <= 0 || fd < 0) {
        fprintf(stderr, "forkd: daemon refused: %s\n", reply[0] ? reply : "no reply");
        free(request);
        close(sock);
        return 255;
    }
    free(request);
    hostMarks[T_FD] = now();
    int32_t exitCode = r->shell ? streamShell(fd, r) : streamCommand(fd, r);
    if (r->shell) restoreTerminal();
    if (exitCode < 0) {
        fprintf(stderr, "forkd: lost connection to guest before the command finished\n");
        exitCode = 255;
    }
    reportBlocked(r);
    hostMarks[T_DONE] = now();
    if (tracing) printTrace(reply + 2);
    return exitCode;
}

void restoreTerminal(void) {
    tcsetattr(STDIN_FILENO, TCSANOW, &originalTerminal);
}

static void enterRawMode(void) {
    if (!isatty(STDIN_FILENO)) return;
    tcgetattr(STDIN_FILENO, &originalTerminal);
    atexit(restoreTerminal);
    struct termios raw = originalTerminal;
    cfmakeraw(&raw);
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
}

static void onWindowChange(int sig) {
    (void)sig;
    windowChanged = 1;
}

static void sendWindowSize(int fd) {
    struct winsize ws;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) != 0) return;
    uint16_t size[2] = { ws.ws_row, ws.ws_col };
    send_frame(fd, MSG_RESIZE, size, sizeof size);
}

int32_t streamCommand(int fd, const struct runRequest *r) {
    if (tracing) send_frame(fd, MSG_TRACE, "", 0);
    send_frame(fd, MSG_EXEC, r->payload, r->length);
    hostMarks[T_SENT] = now();

    uint32_t type, length;
    while (recv_frame(fd, &type, guestPayload, &length) == 0) {
        if (type == MSG_STDOUT) {
            fwrite(guestPayload, 1, length, stdout);
            fflush(stdout);
        } else if (type == MSG_STDERR) {
            fwrite(guestPayload, 1, length, stderr);
        } else if (type == MSG_EXIT && length == sizeof(int32_t)) {
            hostMarks[T_EXIT] = now();
            int32_t exitCode;
            memcpy(&exitCode, guestPayload, sizeof exitCode);
            if (tracing && recv_frame(fd, &type, guestPayload, &length) == 0 && type == MSG_TRACE) {
                guestMarkCount = (length < sizeof guestMarks ? length : sizeof guestMarks) / sizeof guestMarks[0];
                memcpy(guestMarks, guestPayload, guestMarkCount * sizeof guestMarks[0]);
            }
            return exitCode;
        }
    }
    return -1;
}

int32_t streamShell(int fd, const struct runRequest *r) {
    send_frame(fd, MSG_EXEC_PTY, r->payload, r->length);
    sendWindowSize(fd);
    struct sigaction sa = { .sa_handler = onWindowChange };
    sigaction(SIGWINCH, &sa, NULL);
    enterRawMode();

    struct pollfd fds[2] = {
        { .fd = STDIN_FILENO, .events = POLLIN },
        { .fd = fd, .events = POLLIN },
    };
    char chunk[4096];
    uint32_t type, length;
    for (;;) {
        if (windowChanged) {
            windowChanged = 0;
            sendWindowSize(fd);
        }
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (fds[0].revents) {
            ssize_t n = read(STDIN_FILENO, chunk, sizeof chunk);
            if (n > 0) {
                send_frame(fd, MSG_STDIN, chunk, (uint32_t)n);
            } else {
                fds[0].fd = -1;
            }
        }
        if (fds[1].revents) {
            if (recv_frame(fd, &type, guestPayload, &length) != 0) return -1;
            if (type == MSG_STDOUT) {
                write_all(STDOUT_FILENO, guestPayload, length);
            } else if (type == MSG_EXIT && length == sizeof(int32_t)) {
                int32_t exitCode;
                memcpy(&exitCode, guestPayload, sizeof exitCode);
                return exitCode;
            }
        }
    }
}

void reportBlocked(const struct runRequest *r) {
    FILE *f = fopen(r->networkLog, "r");
    if (!f) return;
    unsigned long blocked = 0;
    if (fseeko(f, r->networkLogStart, SEEK_SET) == 0) {
        char *line = NULL;
        size_t cap = 0;
        while (getline(&line, &cap, f) > 0) {
            if (strstr(line, " blocked ")) blocked++;
        }
        free(line);
    }
    fclose(f);
    if (blocked > 0) {
        fprintf(stderr, "forkd: blocked %lu network connection%s (see %s)\n", blocked, blocked == 1 ? "" : "s", r->networkLog);
    }
}
