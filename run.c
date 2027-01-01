#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "run.h"

uint64_t hostMarks[T_STEPS];
int tracing;
FILE *runErrors;

static const char *hostMarkNames[T_STEPS] = { "main", "ready", "fd", "sent", "exit", "done" };
static uint64_t guestMarks[16];
static uint32_t guestMarkCount;
static char guestPayload[MAX_PAYLOAD];
static volatile sig_atomic_t windowChanged;
static struct termios originalTerminal;

static FILE *errors(void) {
    return runErrors ? runErrors : stderr;
}

uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

int usage(void) {
    fprintf(errors(),
            "usage:\n"
            "  forkd init <repo-dir> [--name <base>]\n"
            "  forkd create <base-or-dir> [--name <sandbox>] [--image <root.img>] [--allow-host <host>]... [--secret NAME[=host]]... [--cpus <n>] [--memory <MB>] [--disk <GB>] [--keep-vm]\n"
            "  forkd checkpoint <sandbox> [--name <checkpoint>]\n"
            "  forkd fork <sandbox-or-checkpoint> [-n <count>] [--secret NAME[=host]] [--same-start]\n"
            "  forkd disk <sandbox> <GB>          (changes how much the sandbox may hold on the Mac's disk; create's default is 10)\n"
            "  forkd diff <sandbox>\n"
            "  forkd merge <sandbox> [--dry-run] [--markers]\n"
            "  forkd rm [--force] <sandbox-or-checkpoint>...\n"
            "  forkd gc [--dry-run]\n"
            "  forkd race <base-or-dir> -n <count> --agent <command> --test <command> [--setup <command>] [--protect <path>]...\n"
            "             [--allow-host <host>]... [--setup-allow-host <host>]... [--secret NAME[=host]]... [--name <prefix>]\n"
            "             [--jobs <n>] [--test-jobs <n>] [--agent-timeout <s>] [--test-timeout <s>] [--expect-passes <n>]\n"
            "  forkd tree <base-or-dir> --tasks <file|-> --agent <command> --test <command> [--resolve <command>]\n"
            "             [--setup <command>] [--protect <path>]... [--allow-host <host>]... [--secret NAME[=host]]...\n"
            "             [--name <prefix>] [--jobs <n>] [--test-jobs <n>] [--agent-timeout <s>] [--test-timeout <s>]\n"
            "             [--expect-passes <n>]   (for --test; a task's own test is judged by its exit status)\n"
            "  forkd grade <sandbox> --test <command> [--protect <path>]... [--expect-passes <n>]\n"
            "  forkd check <base-or-dir> --test <command> --fix <patch> [--protect <path>]... [--runs <n>]\n"
            "              [--setup <command> [--allow-host <host>]... [--setup-allow-host <host>]...]\n"
            "  forkd list\n"
            "  forkd daemon [--pool <count>]\n"
            "  forkd mcp                         (MCP server on stdio, for Claude Code and other MCP clients)\n"
            "  forkd run <sandbox> [--allow-host <host>]... [--cwd <dir>] [--env KEY=VALUE]... -- <command> [args...]\n"
            "  forkd shell <sandbox> [--allow-host <host>]... [--cwd <dir>] [--env KEY=VALUE]... [-- <command> [args...]]\n"
            "\n"
            "  fork --same-start: the children's diffs start where the sandbox's own does, not at its state now.\n"
            "  --allow-host lets the sandbox reach <host> over HTTPS (port 443) and HTTP (port 80); *.example.com matches\n"
            "  subdomains, '*' matches any public host. --setup-allow-host does so only while the --setup command runs.\n"
            "  --cwd and --env apply to that command only.\n"
            "  --secret reads NAME from your environment and gives the sandbox a placeholder instead; the daemon swaps the real\n"
            "  value into the x-api-key and authorization headers of requests to the secret's host (default host for\n"
            "  ANTHROPIC_API_KEY: api.anthropic.com, OPENAI_API_KEY: api.openai.com). Needs the daemon. The scrub of values\n"
            "  echoed back in responses is a best-effort backstop (it misses base64 and the like): name only hosts that don't\n"
            "  reflect credentials.\n");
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
    if (strcmp(pattern, "*") == 0) return 1;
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

// The bytes on disk that dir's files share with no clone, which is what the sandbox in it takes up beyond its snapshot. A
// file with several links counts once. Folders are opened by inode number (/.vol/<device>/<inode>), so neither a path
// too long to open nor a link hides one, and a folder without read permission gets it while it is listed.
long long heldBytes(const char *dir) {
    struct stat st;
    if (stat(dir, &st) != 0) return 0;
    struct attrlist want = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID,
        .fileattr = ATTR_FILE_LINKCOUNT,
        .forkattr = ATTR_CMNEXT_PRIVATESIZE,
    };
    size_t cap = 256, count = 1, bufSize = 256 * 1024;
    uint64_t *folders = malloc(cap * sizeof *folders);
    char *buf = malloc(bufSize);
    if (!folders || !buf) abort();
    folders[0] = st.st_ino;
    long long total = 0;
    while (count > 0) {
        char path[64];
        snprintf(path, sizeof path, "/.vol/%d/%llu", st.st_dev, folders[--count]);
        int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        int entries = fd < 0 ? -1 : getattrlistbulk(fd, &want, buf, bufSize, FSOPT_ATTR_CMN_EXTENDED);
        struct stat folder;
        int widened = entries < 0 && errno == EACCES && stat(path, &folder) == 0 && chmod(path, (folder.st_mode & 07777) | S_IRUSR | S_IXUSR) == 0;
        if (widened) {
            if (fd < 0) fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            entries = fd < 0 ? -1 : getattrlistbulk(fd, &want, buf, bufSize, FSOPT_ATTR_CMN_EXTENDED);
        }
        for (; entries > 0; entries = getattrlistbulk(fd, &want, buf, bufSize, FSOPT_ATTR_CMN_EXTENDED)) {
            char *entry = buf;
            for (int i = 0; i < entries; i++) {
                // each entry: its length, which attributes follow, then those, in the order of the bits
                uint32_t length, type = 0, links = 1;
                uint64_t inode = 0;
                off_t alone = 0;
                attribute_set_t has;
                memcpy(&length, entry, sizeof length);
                memcpy(&has, entry + sizeof length, sizeof has);
                char *p = entry + sizeof length + sizeof has;
                if (has.commonattr & ATTR_CMN_NAME) p += sizeof(attrreference_t);
                if (has.commonattr & ATTR_CMN_OBJTYPE) memcpy(&type, p, sizeof type), p += sizeof type;
                if (has.commonattr & ATTR_CMN_FILEID) memcpy(&inode, p, sizeof inode), p += sizeof inode;
                if (has.fileattr & ATTR_FILE_LINKCOUNT) memcpy(&links, p, sizeof links), p += sizeof links;
                if (has.forkattr & ATTR_CMNEXT_PRIVATESIZE) memcpy(&alone, p, sizeof alone);
                if (type == VDIR) {
                    if (count == cap && !(folders = realloc(folders, (cap *= 2) * sizeof *folders))) abort();
                    folders[count++] = inode;
                } else {
                    total += alone / (links ? links : 1);
                }
                entry += length;
            }
        }
        if (widened) chmod(path, folder.st_mode & 07777);
        if (fd >= 0) close(fd);
    }
    free(buf);
    free(folders);
    return total;
}

#define DEFAULT_DISK_GB 10

// what the sandbox in dir may hold, in bytes: disk= in its meta, in GB
long long diskLimit(const char *dir) {
    char path[PATH_MAX], line[8192];
    snprintf(path, sizeof path, "%s/meta", dir);
    long gb = DEFAULT_DISK_GB;
    FILE *f = fopen(path, "r");
    if (!f) return (long long)gb << 30;
    while (fgets(line, sizeof line, f)) sscanf(line, "disk=%ld", &gb);
    fclose(f);
    return (long long)gb << 30;
}

static int pausesSandbox(const char *command) {
    return strcmp(command, "checkpoint") == 0 || strcmp(command, "fork") == 0 || strcmp(command, "merge") == 0 ||
           strcmp(command, "grade") == 0;
}

int lockSandbox(const char *name, const char *command) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/sandboxes/%s/lock", forkdHomePath(), name);
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) {
        fprintf(errors(), "forkd: %s: %s\n", path, strerror(errno));
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        char holder[64] = "";
        ssize_t n = pread(fd, holder, sizeof holder - 1, 0);
        holder[n > 0 ? n : 0] = '\0';
        char holderCommand[16] = "";
        sscanf(holder, "forkd %15[a-z]", holderCommand);
        if (!pausesSandbox(command) && !pausesSandbox(holderCommand)) {
            fprintf(errors(), "forkd: sandbox '%s' is busy (%s)\n", name, holder[0] ? holder : "another forkd command");
            close(fd);
            return -1;
        }
        fprintf(errors(), "forkd: waiting for %s to finish...\n", holder[0] ? holder : "another forkd command");
        while (flock(fd, LOCK_EX) != 0 && errno == EINTR) {}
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
        fprintf(errors(), "forkd: invalid --allow-host '%s'\n", host);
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

char *hexEncode(const void *data, size_t length) {
    static const char digits[] = "0123456789abcdef";
    char *out = malloc(length * 2 + 1);
    if (!out) abort();
    for (size_t i = 0; i < length; i++) {
        out[2 * i] = digits[((const unsigned char *)data)[i] >> 4];
        out[2 * i + 1] = digits[((const unsigned char *)data)[i] & 15];
    }
    out[length * 2] = '\0';
    return out;
}

static int hexDigit(int c) {
    return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

// Decodes exactly `hexLength` hex characters; returns a NUL-terminated buffer (the NUL is not counted in *length).
unsigned char *hexDecode(const char *hex, size_t hexLength, size_t *length) {
    if (hexLength % 2) return NULL;
    unsigned char *out = malloc(hexLength / 2 + 1);
    if (!out) abort();
    for (size_t i = 0; i < hexLength / 2; i++) {
        int hi = hexDigit(hex[2 * i]), lo = hexDigit(hex[2 * i + 1]);
        if (hi < 0 || lo < 0) {
            free(out);
            return NULL;
        }
        out[i] = (unsigned char)(hi << 4 | lo);
    }
    out[hexLength / 2] = '\0';
    *length = hexLength / 2;
    return out;
}

static int sandboxHasSecrets(const char *dir) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/meta", dir);
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[8192];
    int found = 0;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, "secrets=", 8) == 0 && line[8] != '\n') found = 1;
    }
    fclose(f);
    return found;
}

// Asks the daemon to replace registered secret values in `items` with their placeholders, and to say which
// NAME=placeholder pairs the sandbox's environment gets. The real values only ever travel host-side, over the
// daemon's 0600 socket. On success *swapped holds `count` malloc'd strings and *defaults the NAME=placeholder list.
static int swapSecrets(const char *sandbox, const char **items, int count, char ***swapped, char **defaults) {
    int sock = daemonConnect();
    if (sock < 0) {
        fprintf(errors(), "forkd: sandbox '%s' has secrets, which need the daemon: start it with `forkd daemon`\n", sandbox);
        return -1;
    }
    size_t cap = 64;
    for (int i = 0; i < count; i++) cap += strlen(items[i]) * 2 + 1;
    cap += strlen(sandbox) + 16;
    char *request = malloc(cap);
    if (!request) abort();
    size_t len = (size_t)snprintf(request, cap, "swap %s\t", sandbox);
    for (int i = 0; i < count; i++) {
        char *hex = hexEncode(items[i], strlen(items[i]));
        len += (size_t)snprintf(request + len, cap - len, "%s%s", i ? "," : "", hex);
        free(hex);
    }
    request[len++] = '\n';
    int rc = write_all(sock, request, len);
    free(request);
    size_t replyCap = cap + 4096 + (size_t)count * 2, replyLen = 0;
    char *reply = malloc(replyCap);
    if (!reply) abort();
    while (rc == 0 && replyLen < replyCap - 1) {
        ssize_t n = read(sock, reply + replyLen, replyCap - 1 - replyLen);
        if (n <= 0) break;
        replyLen += (size_t)n;
        if (reply[replyLen - 1] == '\n') break;
    }
    reply[replyLen] = '\0';
    close(sock);
    char *newline = strchr(reply, '\n');
    if (newline) *newline = '\0';
    char *tab1 = strchr(reply, '\t');
    char *tab2 = tab1 ? strchr(tab1 + 1, '\t') : NULL;
    if (rc != 0 || !newline || strncmp(reply, "ok\t", 3) != 0 || !tab2) {
        fprintf(errors(), "forkd: %s\n", tab1 && strncmp(reply, "error", 5) == 0 ? tab1 + 1 : "the daemon didn't answer the secret swap");
        free(reply);
        return -1;
    }
    *tab2 = '\0';
    *defaults = strdup(tab2 + 1);
    *swapped = calloc((size_t)count, sizeof **swapped);
    if (!*defaults || !*swapped) abort();
    char *cursor = tab1 + 1;
    int ok = 1;
    for (int i = 0; i < count && ok; i++) {
        char *comma = strchr(cursor, ',');
        size_t hexLength = comma ? (size_t)(comma - cursor) : strlen(cursor);
        size_t length;
        (*swapped)[i] = (char *)hexDecode(cursor, hexLength, &length);
        ok = (*swapped)[i] != NULL && (i + 1 == count) == (comma == NULL);
        cursor += hexLength + 1;
    }
    free(reply);
    if (!ok) {
        fprintf(errors(), "forkd: the daemon's secret swap reply was malformed\n");
        for (int i = 0; i < count; i++) free((*swapped)[i]);
        free(*swapped);
        free(*defaults);
        return -1;
    }
    return 0;
}

static int packString(struct runRequest *r, const char *s) {
    size_t n = strlen(s) + 1;
    if (r->length + n > MAX_PAYLOAD) {
        fprintf(errors(), "forkd: command is too long\n");
        return 0;
    }
    memcpy(r->payload + r->length, s, n);
    r->length += (uint32_t)n;
    return 1;
}

int prepareRun(int argc, char *argv[], int shell, struct runRequest *r) {
    if (argc < 2 || !validName(argv[1])) return usage();
    char dir[PATH_MAX];
    snprintf(dir, sizeof dir, "%s/sandboxes/%s", forkdHomePath(), argv[1]);
    addAllowFromMeta(r, dir);
    const char *cwd = "";
    char *env[argc];
    int envCount = 0;
    int i = 2;
    while (i + 1 < argc && argv[i][0] == '-' && argv[i][1] == '-' && argv[i][2]) {
        if (strcmp(argv[i], "--allow-host") == 0) {
            if (addAllowHost(r, argv[i + 1]) != 0) return 2;
        } else if (strcmp(argv[i], "--cwd") == 0) {
            cwd = argv[i + 1];
        } else if (strcmp(argv[i], "--env") == 0) {
            const char *eq = strchr(argv[i + 1], '=');
            if (!eq || eq == argv[i + 1]) {
                fprintf(errors(), "forkd: invalid --env '%s' (want KEY=VALUE)\n", argv[i + 1]);
                return 2;
            }
            env[envCount++] = argv[i + 1];
        } else {
            break;
        }
        i += 2;
    }
    if (i < argc && strcmp(argv[i], "--") == 0) i++;
    if (i >= argc && !shell) return usage();
    r->shell = shell;
    r->length = 0;
    // payload: cwd, KEY=VALUE..., an empty string, then argv; all NUL-terminated
    int commandCount = i < argc ? argc - i : 1;
    int itemCount = 1 + envCount + 1 + commandCount;
    const char *items[itemCount];
    int n = 0;
    items[n++] = cwd;
    for (int k = 0; k < envCount; k++) items[n++] = env[k];
    items[n++] = "";
    if (i >= argc) items[n++] = "sh";
    for (; i < argc; i++) items[n++] = argv[i];

    // A sandbox with secrets never gets the real value: whatever the caller put in cwd, --env or argv is swapped for
    // the placeholder before it leaves this process, and the sandbox's environment gets NAME=<placeholder>.
    char **swapped = NULL, *defaults = NULL;
    if (sandboxHasSecrets(dir)) {
        if (swapSecrets(argv[1], items, itemCount, &swapped, &defaults) != 0) return 1;
        for (int k = 0; k < itemCount; k++) items[k] = swapped[k];
    }
    int packed = packString(r, items[0]);
    char *pair;
    char *rest = defaults;
    while (packed && defaults && (pair = strsep(&rest, ",")) != NULL) {
        if (pair[0]) packed = packString(r, pair);
    }
    // The guest has to trust forkd's CA for the proxy's certificates, but a warm VM is booted before any sandbox is
    // assigned to it, so the certificate (public part only) rides along with each command and init installs it.
    if (packed && defaults) {
        char path[PATH_MAX], pem[8192];
        snprintf(path, sizeof path, "%s/ca/ca.pem", forkdHomePath());
        FILE *f = fopen(path, "r");
        size_t got = f ? fread(pem, 1, sizeof pem - 1, f) : 0;
        if (f) fclose(f);
        pem[got] = '\0';
        if (got == 0 || !strstr(pem, "BEGIN CERTIFICATE")) {
            fprintf(errors(), "forkd: can't read the CA certificate %s\n", path);
            packed = 0;
        } else {
            char entry[sizeof pem + 16];
            snprintf(entry, sizeof entry, "FORKD_CA_PEM=%s", pem);
            packed = packString(r, entry);
        }
    }
    for (int k = 1; packed && k < itemCount; k++) packed = packString(r, items[k]);
    if (swapped) {
        for (int k = 0; k < itemCount; k++) free(swapped[k]);
        free(swapped);
        free(defaults);
    }
    if (!packed) return 2;

    snprintf(r->workspace, sizeof r->workspace, "%s/workspace", dir);
    if (!isDirectory(r->workspace)) {
        fprintf(errors(), "forkd: no sandbox named '%s' (create it with: forkd create <base> --name %s)\n", argv[1], argv[1]);
        return 2;
    }
    r->lockFd = lockSandbox(argv[1], shell ? "shell" : "run");
    if (r->lockFd < 0) return 1;
    snprintf(r->consoleLog, sizeof r->consoleLog, "%s/console.log", dir);
    snprintf(r->networkLog, sizeof r->networkLog, "%s/network.log", dir);
    snprintf(r->diskStop, sizeof r->diskStop, "%s/disk-stop", dir);
    if (access(r->diskStop, F_OK) == 0) {
        long long heldNow = heldBytes(dir), limit = diskLimit(dir);
        if (heldNow > limit) {
            fprintf(errors(), "forkd: sandbox '%s' holds %.2f GB on the Mac's disk and its limit is %lld GB: delete files in %s, or raise the "
                              "limit with: forkd disk %s <GB>\n", argv[1], heldNow / (double)(1 << 30), limit >> 30, r->workspace, argv[1]);
            close(r->lockFd);
            r->lockFd = -1;
            return 255;
        }
        unlink(r->diskStop);
    }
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

static int sendRequest(int sock, const char *verb, const struct runRequest *r, const char *extra) {
    size_t allowLength = 0;
    for (int i = 0; i < r->allowCount; i++) allowLength += strlen(r->allow[i]) + 1;
    size_t cap = strlen(verb) + strlen(r->workspace) + allowLength + (extra ? strlen(extra) : 0) + 8;
    char *request = malloc(cap);
    if (!request) abort();
    size_t len = (size_t)snprintf(request, cap, "%s %s\t", verb, r->workspace);
    for (int i = 0; i < r->allowCount; i++) len += (size_t)snprintf(request + len, cap - len, "%s%s", i ? "," : "", r->allow[i]);
    len += (size_t)snprintf(request + len, cap - len, "%s%s\n", extra ? "\t" : "", extra ? extra : "");
    int rc = write_all(sock, request, len);
    free(request);
    return rc;
}

static void readGuestTrace(int fd) {
    uint32_t type, length;
    if (recv_frame(fd, &type, guestPayload, &length) == 0 && type == MSG_TRACE) {
        guestMarkCount = (length < sizeof guestMarks ? length : sizeof guestMarks) / sizeof guestMarks[0];
        memcpy(guestMarks, guestPayload, guestMarkCount * sizeof guestMarks[0]);
    }
}

// Why the guest went away in the middle of a command: before it stops a VM, the disk watch leaves two lines in disk-stop,
// which rule stopped it (disk-limit or low-space) and the reason in words.
void reportLost(const struct runRequest *r) {
    char reason[512] = "";
    FILE *f = fopen(r->diskStop, "r");
    if (f) {
        if (!fgets(reason, sizeof reason, f) || !fgets(reason, sizeof reason, f)) reason[0] = '\0';
        fclose(f);
    }
    fprintf(errors(), "forkd: %s\n", reason[0] ? reason : "lost connection to guest before the command finished");
}

int runOnDaemon(int sock, struct runRequest *r) {
    char reply[512] = "";
    int fd = -1;
    if (sendRequest(sock, "run", r, tracing ? "trace" : NULL) != 0 || receiveWithFd(sock, reply, sizeof reply, &fd) <= 0 || fd < 0) {
        fprintf(errors(), "forkd: daemon refused: %s\n", reply[0] ? reply : "no reply");
        close(sock);
        return 255;
    }
    hostMarks[T_FD] = now();
    int32_t exitCode = r->shell ? streamShell(fd, r) : streamCommand(fd, r);
    if (r->shell) restoreTerminal();
    if (exitCode < 0) {
        reportLost(r);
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
            if (tracing) readGuestTrace(fd);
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
        fprintf(errors(), "forkd: blocked %lu network connection%s (see %s)\n", blocked, blocked == 1 ? "" : "s", r->networkLog);
    }
}

void releaseRun(struct runRequest *r) {
    if (r->lockFd >= 0) close(r->lockFd);
    r->lockFd = -1;
    for (int i = 0; i < r->allowCount; i++) free(r->allow[i]);
    free(r->allow);
    r->allow = NULL;
    r->allowCount = 0;
}

#define MAX_HELD 64

struct heldConnection {
    char sandbox[256];
    int fd;
    int vmId;
    uint64_t lastUse;
};

static struct heldConnection held[MAX_HELD];

static struct heldConnection *heldFor(const char *sandbox) {
    struct heldConnection *slot = &held[0];
    for (int i = 0; i < MAX_HELD; i++) {
        if (held[i].lastUse && strcmp(held[i].sandbox, sandbox) == 0) return &held[i];
        if (held[i].lastUse < slot->lastUse) slot = &held[i];
    }
    if (slot->lastUse && slot->fd >= 0) close(slot->fd);
    snprintf(slot->sandbox, sizeof slot->sandbox, "%s", sandbox);
    slot->fd = -1;
    slot->lastUse = 1;
    return slot;
}

static void dropHeld(struct heldConnection *h) {
    if (h->fd >= 0) close(h->fd);
    h->fd = -1;
}

static int stillOpen(int fd) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    if (poll(&p, 1, 0) == 0) return 1;
    char byte;
    ssize_t n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
    return n < 0 && errno == EAGAIN;
}

static void capture(struct capturedRun *c, int stream, const char *bytes, size_t n) {
    size_t room = c->limit > c->length[stream] ? c->limit - c->length[stream] : 0;
    size_t take = n < room ? n : room;
    if (take > 0) {
        c->output[stream] = realloc(c->output[stream], c->length[stream] + take);
        if (!c->output[stream]) abort();
        memcpy(c->output[stream] + c->length[stream], bytes, take);
        c->length[stream] += take;
    }
    if (n > room) c->truncated = 1;
}

static int connectHeld(struct heldConnection *h, const struct runRequest *r, int *sock) {
    if (h->fd >= 0 && stillOpen(h->fd)) {
        char id[16], reply[16] = "";
        snprintf(id, sizeof id, "%d", h->vmId);
        ssize_t n = sendRequest(*sock, "begin", r, id) == 0 ? read(*sock, reply, sizeof reply - 1) : -1;
        if (n > 0 && strncmp(reply, "ok", 2) == 0) return 0;
        close(*sock);
        *sock = daemonConnect();
    }
    dropHeld(h);
    char reply[512] = "";
    int fd = -1;
    if (sendRequest(*sock, "run", r, NULL) != 0 || receiveWithFd(*sock, reply, sizeof reply, &fd) <= 0 || fd < 0 ||
        sscanf(reply, "ok vm=%d", &h->vmId) != 1) {
        if (fd >= 0) close(fd);
        fprintf(errors(), "forkd: daemon refused: %s\n", reply[0] ? reply : "no reply");
        return -1;
    }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    h->fd = fd;
    return 0;
}

static int runPrepared(struct runRequest *r, const char *sandbox, int timeoutSeconds, struct capturedRun *c) {
    static uint64_t uses;
    struct heldConnection *h = heldFor(sandbox);
    h->lastUse = ++uses + 1;
    int sock = daemonConnect();
    if (sock < 0) return -1;
    if (connectHeld(h, r, &sock) != 0) {
        if (sock >= 0) close(sock);
        c->exitCode = 255;
        return 0;
    }
    hostMarks[T_FD] = now();
    if (tracing) send_frame(h->fd, MSG_TRACE, "", 0);
    send_frame(h->fd, MSG_EXEC, r->payload, r->length);
    hostMarks[T_SENT] = now();

    uint64_t deadline = hostMarks[T_SENT] + (uint64_t)timeoutSeconds * 1000000000ull;
    for (;;) {
        uint64_t t = now();
        if (t >= deadline) {
            dropHeld(h);
            c->timedOut = 1;
            c->exitCode = 128 + SIGTERM;
            break;
        }
        struct pollfd p = { .fd = h->fd, .events = POLLIN };
        int ready = poll(&p, 1, (int)((deadline - t + 999999) / 1000000));
        if (ready < 0 && errno != EINTR) ready = 1;
        if (ready <= 0) continue;
        uint32_t type, length;
        if (recv_frame(h->fd, &type, guestPayload, &length) != 0) {
            reportLost(r);
            dropHeld(h);
            c->exitCode = 255;
            break;
        }
        if (type == MSG_STDOUT || type == MSG_STDERR) {
            capture(c, type == MSG_STDOUT ? 0 : 1, guestPayload, length);
        } else if (type == MSG_EXIT && length == sizeof(int32_t)) {
            hostMarks[T_EXIT] = now();
            int32_t exitCode;
            memcpy(&exitCode, guestPayload, sizeof exitCode);
            c->exitCode = exitCode & 0xff;
            if (tracing) readGuestTrace(h->fd);
            break;
        }
    }
    reportBlocked(r);
    hostMarks[T_DONE] = now();
    if (tracing) printTrace("");
    close(sock);
    return 0;
}

int runHeld(int argc, char *argv[], int timeoutSeconds, struct capturedRun *c) {
    static struct runRequest r = { .lockFd = -1 };
    char *errorText = NULL;
    size_t errorLength = 0;
    runErrors = open_memstream(&errorText, &errorLength);
    if (!runErrors) abort();
    int handled = 0;
    c->exitCode = prepareRun(argc, argv, 0, &r);
    if (c->exitCode == 0) handled = runPrepared(&r, argv[1], timeoutSeconds, c);
    releaseRun(&r);
    fclose(runErrors);
    runErrors = NULL;
    if (handled == 0) capture(c, 1, errorText, errorLength);
    free(errorText);
    return handled;
}
