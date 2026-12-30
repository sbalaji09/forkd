#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/random.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <linux/loop.h>
#include <linux/vm_sockets.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include "../proto.h"

#define PORT 1024
#define PROXY_VSOCK_PORT 1025
#define PROXY_LOCAL_PORT 3128
#define MAX_ARGS 256
#define MAX_CONNS 32

static char payload[MAX_PAYLOAD];
static int root_writable;
static char workdir[PATH_MAX];
static int upper_fd = -1, root_upper_fd = -1;
static pid_t relay_pid = -1;
static int reported_running = 0;

enum { G_MOUNTED, G_MOUNT_LOGGED, G_EXEC_LOGGED, G_FORKED, G_DRAINED, G_REAPED, G_STEPS };
static struct timespec trace_start;
static uint64_t trace_marks[G_STEPS];

static void trace_begin(void) {
    clock_gettime(CLOCK_MONOTONIC, &trace_start);
    memset(trace_marks, 0, sizeof trace_marks);
}

static void mark(int step) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    trace_marks[step] = (uint64_t)(now.tv_sec - trace_start.tv_sec) * 1000000000ull + (uint64_t)now.tv_nsec - (uint64_t)trace_start.tv_nsec;
}

// this handles any fatal errors by printing a label and the reason for the most recent system error
static void die(const char *what) {
    perror(what);
    sync();
    reboot(RB_POWER_OFF);
}

// opens a kernel module file and kills the fd if it isn't valid
static void load_module(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) die(path);
    if (syscall(SYS_finit_module, fd, "", 0) != 0) die(path);
    close(fd);
}

static void load_modules(void) {
    FILE *order = fopen("/modules/order", "r");
    if (!order) die("/modules/order");
    char name[128], path[192];
    while (fscanf(order, "%127s", name) == 1) {
        snprintf(path, sizeof path, "/modules/%s.ko", name);
        load_module(path);
    }
    fclose(order);
}

static int switch_to_disk_root(void) {
    mkdir("/mnt", 0755);
    mkdir("/mnt/lower", 0755);
    mkdir("/mnt/rw", 0755);
    mkdir("/mnt/root", 0755);
    if (mount("/dev/vda", "/mnt/root", "ext4", 0, NULL) == 0) {
        root_writable = 1;
    } else {
        if (mount("/dev/vda", "/mnt/lower", "ext4", MS_RDONLY, NULL) != 0) return -1;
        if (mount("tmpfs", "/mnt/rw", "tmpfs", 0, "mode=0755") != 0) die("tmpfs");
        mkdir("/mnt/rw/upper", 0755);
        mkdir("/mnt/rw/work", 0755);
        if (mount("overlay", "/mnt/root", "overlay", 0,
                  "lowerdir=/mnt/lower,upperdir=/mnt/rw/upper,workdir=/mnt/rw/work") != 0) die("overlay");
    }
    if (mount("/dev", "/mnt/root/dev", NULL, MS_MOVE, NULL) != 0) die("move /dev");
    if (mount("/proc", "/mnt/root/proc", NULL, MS_MOVE, NULL) != 0) die("move /proc");
    mount("sysfs", "/mnt/root/sys", "sysfs", 0, NULL);
    if (chdir("/mnt/root") != 0) die("chdir /mnt/root");
    if (mount(".", "/", NULL, MS_MOVE, NULL) != 0) die("move root");
    if (chroot(".") != 0) die("chroot");
    if (chdir("/") != 0) die("chdir /");
    return 0;
}

static void load_image_config(void) {
    FILE *env = fopen("/etc/forkd/env", "r");
    if (env) {
        char line[4096];
        while (fgets(line, sizeof line, env)) {
            line[strcspn(line, "\n")] = '\0';
            char *eq = strchr(line, '=');
            if (eq && eq != line) {
                *eq = '\0';
                setenv(line, eq + 1, 1);
            }
        }
        fclose(env);
    }
    FILE *dir = fopen("/etc/forkd/workdir", "r");
    if (dir) {
        if (fgets(workdir, sizeof workdir, dir)) workdir[strcspn(workdir, "\n")] = '\0';
        fclose(dir);
    }
}

// Attaches file to a free loop device, puts its path in dev and returns it open, or -1. The device detaches itself
// once nothing holds it, so the caller keeps this fd until the mount does.
// The loop reads and writes the file without caching it (direct I/O), so only the filesystem on top caches its pages;
// cached, every page read or written was held twice, once by each.
static int attach_loop(const char *file, int read_only, char *dev, size_t size) {
    int control = open("/dev/loop-control", O_RDWR | O_CLOEXEC);
    int n = control < 0 ? -1 : ioctl(control, LOOP_CTL_GET_FREE);
    if (control >= 0) close(control);
    int backing = n < 0 ? -1 : open(file, (read_only ? O_RDONLY : O_RDWR) | O_CLOEXEC);
    snprintf(dev, size, "/dev/loop%d", n);
    int loop = backing < 0 ? -1 : open(dev, O_RDWR | O_CLOEXEC);
    struct loop_config config = { .fd = (uint32_t)backing };
    config.info.lo_flags = LO_FLAGS_AUTOCLEAR | (read_only ? LO_FLAGS_READ_ONLY : 0) | LO_FLAGS_DIRECT_IO;
    int ok = loop >= 0 && ioctl(loop, LOOP_CONFIGURE, &config) == 0;
    if (backing >= 0) close(backing);
    if (!ok && loop >= 0) close(loop);
    return ok ? loop : -1;
}

// Every sandbox's root is the read-only disk under an overlay. At boot the overlay writes to a tmpfs; for a sandbox's
// commands it writes to own/root-upper.img, the sandbox's own ext4 image, so what a command writes outside /workspace
// (/tmp included) is still there after the VM stops. A pool VM boots before it knows its sandbox, so the switch
// happens at the first command, after node_modules is mounted: a second overlay of the same disk over the image is
// mounted, /dev, /proc, /sys, /workspace (node_modules with it) and the share's mounts move into it, and init chroots
// there. Every later command starts inside it.
static void switch_to_sandbox_root(void) {
    char dev[32];
    if (root_writable || access("/mnt/deps/own/root-upper.img", F_OK) != 0) return;
    mkdir("/mnt/sbx-rw", 0755);
    mkdir("/mnt/sbx-lower", 0755);
    mkdir("/mnt/sbx", 0755);
    int fd = attach_loop("/mnt/deps/own/root-upper.img", 0, dev, sizeof dev);
    int ok = fd >= 0 && mount(dev, "/mnt/sbx-rw", "ext4", MS_NODEV | MS_NOSUID, NULL) == 0 &&
             mount("/dev/vda", "/mnt/sbx-lower", "ext4", MS_RDONLY, NULL) == 0;
    int error = errno;
    if (fd >= 0) close(fd);
    if (ok) {
        mkdir("/mnt/sbx-rw/upper", 0755);
        mkdir("/mnt/sbx-rw/work", 0755);
        ok = mount("overlay", "/mnt/sbx", "overlay", 0, "lowerdir=/mnt/sbx-lower,upperdir=/mnt/sbx-rw/upper,workdir=/mnt/sbx-rw/work") == 0;
        error = errno;
    }
    if (ok) {
        root_upper_fd = open("/mnt/sbx-rw", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        // the share's mounts move too, so the guest sees them where it always did; deps-base and deps-own exist only
        // with a dependency image
        const char *moves[] = { "/dev", "/proc", "/sys", "/workspace", "/mnt/deps", "/mnt/deps-base", "/mnt/deps-own" };
        mkdir("/mnt/sbx/mnt", 0755);
        for (size_t i = 0; ok && i < sizeof moves / sizeof moves[0]; i++) {
            char to[64];
            snprintf(to, sizeof to, "/mnt/sbx%s", moves[i]);
            if (access(moves[i], F_OK) != 0) continue;
            mkdir(to, 0755);
            ok = mount(moves[i], to, NULL, MS_MOVE, NULL) == 0;
            error = errno;
        }
    }
    if (ok && (chroot("/mnt/sbx") != 0 || chdir("/workspace") != 0)) {
        ok = 0;
        error = errno;
    }
    if (!ok) {
        printf("init: couldn't switch to the sandbox's root image: %s\n", strerror(error));
        return;
    }
    printf("init: root writes go to the sandbox's image\n");
}

// A sandbox with a dependency image gets base/node_modules.img (read-only, the same for every sandbox of its base) and
// own/upper.img (this sandbox's writes) in its second share, "deps". node_modules in the workspace becomes an overlay
// of the two, so reads come from a real ext4 disk and writes stay in this sandbox.
static void mount_deps(void) {
    char base[32], own[32];
    mkdir("/mnt", 0755);
    mkdir("/mnt/deps", 0755);
    if (mount("deps", "/mnt/deps", "virtiofs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0) return;
    if (access("/mnt/deps/base/node_modules.img", F_OK) != 0) return;
    mkdir("/mnt/deps-base", 0755);
    mkdir("/mnt/deps-own", 0755);
    int base_fd = attach_loop("/mnt/deps/base/node_modules.img", 1, base, sizeof base);
    int own_fd = attach_loop("/mnt/deps/own/upper.img", 0, own, sizeof own);
    int ok = base_fd >= 0 && own_fd >= 0 && mount(base, "/mnt/deps-base", "ext4", MS_RDONLY | MS_NODEV | MS_NOSUID, NULL) == 0 &&
             mount(own, "/mnt/deps-own", "ext4", MS_NODEV | MS_NOSUID, NULL) == 0;
    int error = errno;
    if (base_fd >= 0) close(base_fd);
    if (own_fd >= 0) close(own_fd);
    if (!ok) {
        printf("init: couldn't mount the dependency image: %s\n", strerror(error));
        return;
    }
    mkdir("/mnt/deps-own/upper", 0755);
    mkdir("/mnt/deps-own/work", 0755);
    mkdir("/workspace/node_modules", 0755);
    if (mount("overlay", "/workspace/node_modules", "overlay", 0,
              "lowerdir=/mnt/deps-base,upperdir=/mnt/deps-own/upper,workdir=/mnt/deps-own/work") != 0) {
        printf("init: couldn't mount node_modules: %s\n", strerror(errno));
        return;
    }
    upper_fd = open("/mnt/deps-own", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    printf("init: mounted node_modules from the dependency image\n");
}

// The host gives a warm VM its share just before the first command, and the share can arrive after this mount. Then
// mount succeeds but the host refuses the FUSE handshake, and every access fails with ECONNREFUSED until a new mount.
// chdir is the first access, so it tells: on failure, detach and mount again until the share is there or 5 s pass.
// Returns 0, or the errno of the last attempt.
static int ensure_workspace(void) {
    static int mounted = 0;
    if (mounted) {
        mark(G_MOUNTED);
        return 0;
    }
    int error = 0;
    for (int attempt = 1; attempt <= 500; attempt++) {
        if (mount("workspace", "/workspace", "virtiofs", 0, NULL) != 0) {
            error = errno;
        } else if (chdir("/workspace") != 0) {
            error = errno;
            umount2("/workspace", MNT_DETACH);
        } else {
            mark(G_MOUNTED);
            mounted = 1;
            printf("init: mounted /workspace%s\n", attempt > 1 ? " (after the share arrived late)" : "");
            mount_deps();
            switch_to_sandbox_root();
            return 0;
        }
        usleep(10000);
    }
    mark(G_MOUNTED);
    printf("init: couldn't mount /workspace: %s\n", strerror(error));
    return error;
}

static void bring_up_loopback(void) {
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    struct ifreq ifr = { 0 };
    strcpy(ifr.ifr_name, "lo");
    if (fd >= 0 && ioctl(fd, SIOCGIFFLAGS, &ifr) == 0) {
        ifr.ifr_flags |= IFF_UP;
        ioctl(fd, SIOCSIFFLAGS, &ifr);
    }
    if (fd >= 0) close(fd);
}

static void relay(int a, int b) {
    struct pollfd fds[2] = { { .fd = a, .events = POLLIN }, { .fd = b, .events = POLLIN } };
    int open_dirs = 2;
    char buf[16384];
    while (open_dirs > 0 && poll(fds, 2, -1) >= 0) {
        for (int i = 0; i < 2; i++) {
            if (fds[i].fd < 0 || fds[i].revents == 0) continue;
            ssize_t n = read(fds[i].fd, buf, sizeof buf);
            int other = i == 0 ? b : a;
            if (n > 0 && write_all(other, buf, (size_t)n) == 0) continue;
            shutdown(other, SHUT_WR);
            fds[i].fd = -1;
            open_dirs--;
        }
    }
}

static void start_proxy_relay(void) {
    pid_t pid = fork();
    if (pid != 0) {
        relay_pid = pid;
        return;
    }
    signal(SIGCHLD, SIG_IGN);
    int server = socket(AF_INET, SOCK_STREAM, 0);
    int on = 1;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons(PROXY_LOCAL_PORT) };
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(server, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(server, 64) != 0) {
        perror("init: proxy relay");
        _exit(1);
    }
    for (;;) {
        int client = accept(server, NULL, NULL);
        if (client < 0) continue;
        // without this, Nagle holds each small TLS handshake write for an ACK: ~90 ms on every new HTTPS connection
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &(int){ 1 }, sizeof(int));
        if (fork() == 0) {
            close(server);
            int host = socket(AF_VSOCK, SOCK_STREAM, 0);
            struct sockaddr_vm hostAddr = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = PROXY_VSOCK_PORT };
            if (host >= 0 && connect(host, (struct sockaddr *)&hostAddr, sizeof hostAddr) == 0) relay(client, host);
            _exit(0);
        }
        close(client);
    }
}

static void run_quietly(char *const argv[]) {
    pid_t pid = fork();
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        dup2(devnull, 0);
        dup2(devnull, 1);
        dup2(devnull, 2);
        execvp(argv[0], argv);
        _exit(127);
    }
    int status;
    if (pid > 0) while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
}

static void warm_up(void) {
    static char *const commands[][4] = {
        { "true", NULL },
        { "sh", "-c", "true", NULL },
        { "bash", "-c", "true", NULL },
        { "git", "--version", NULL },
    };
    struct timespec start, random_ready, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    char byte;
    while (getrandom(&byte, 1, 0) < 0 && errno == EINTR) {}
    clock_gettime(CLOCK_MONOTONIC, &random_ready);
    for (size_t i = 0; i < sizeof commands / sizeof commands[0]; i++) run_quietly(commands[i]);
    clock_gettime(CLOCK_MONOTONIC, &end);
    printf("init: warmed up in %ld ms (getrandom %ld us)\n",
           (end.tv_sec - start.tv_sec) * 1000 + (end.tv_nsec - start.tv_nsec) / 1000000,
           (random_ready.tv_sec - start.tv_sec) * 1000000 + (random_ready.tv_nsec - start.tv_nsec) / 1000);
}

// Whether anything is still running that a command started: every process but init, its proxy relay and the relay's
// connections, kernel threads (children of kthreadd, pid 2) and zombies.
static int commands_left_running(void) {
    DIR *proc = opendir("/proc");
    if (!proc) return 1;
    int running = 0;
    struct dirent *e;
    while (!running && (e = readdir(proc))) {
        int pid = atoi(e->d_name);
        if (pid <= 2 || pid == relay_pid) continue;
        char path[64], stat[512];
        snprintf(path, sizeof path, "/proc/%d/stat", pid);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        ssize_t n = read(fd, stat, sizeof stat - 1);
        close(fd);
        if (n <= 0) continue;
        stat[n] = '\0';
        // the name is in parentheses and may itself contain spaces or ")": state and parent come after the last ")"
        char *end = strrchr(stat, ')');
        char state;
        int ppid;
        if (!end || sscanf(end + 1, " %c %d", &state, &ppid) != 2) continue;
        if (state != 'Z' && ppid != 2 && ppid != relay_pid) running = 1;
    }
    closedir(proc);
    return running;
}

// Tells the daemon whether this VM still runs anything a command started, so it can stop a VM with nothing in it
// soon instead of after the usual idle. Waits for the daemon to close the connection, so the report is in before the
// command's exit. With no daemon listening (a VM of a single `forkd run`) the connect just fails.
static void report_running(void) {
    reported_running = commands_left_running();
    int sock = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_vm host = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = IDLE_PORT };
    if (sock < 0) return;
    char byte = reported_running ? 'r' : 'q';
    if (connect(sock, (struct sockaddr *)&host, sizeof host) == 0 && write_all(sock, &byte, 1) == 0) {
        while (read(sock, &byte, 1) > 0) {}
    }
    close(sock);
}

// the uppers are ext4 images in this VM's page cache: flush them before reporting the exit, so a fork or a stopped VM
// right after a command has everything the command wrote
static void send_exit(int conn, int32_t code) {
    if (upper_fd >= 0) syncfs(upper_fd);
    if (root_upper_fd >= 0) syncfs(root_upper_fd);
    send_frame(conn, MSG_EXIT, &code, sizeof code);
}

static int32_t exit_code(int status) {
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

struct request {
    char *cwd;
    char *env[MAX_ARGS + 1];
    char *argv[MAX_ARGS + 1];
};

static int parse_request(char *args, uint32_t length, struct request *q) {
    if (length == 0 || args[length - 1] != '\0') return -1;
    char *end = args + length;
    char *p = args;
    q->cwd = p;
    p += strlen(p) + 1;
    int envc = 0;
    while (p < end && *p) {
        if (envc == MAX_ARGS || !strchr(p, '=')) return -1;
        q->env[envc++] = p;
        p += strlen(p) + 1;
    }
    q->env[envc] = NULL;
    if (p >= end) return -1;
    p++;
    int argc = 0;
    for (; p < end && argc < MAX_ARGS; p += strlen(p) + 1) q->argv[argc++] = p;
    q->argv[argc] = NULL;
    return argc > 0 ? 0 : -1;
}

static int file_equals(const char *path, const char *text) {
    char buf[8192];
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = '\0';
    return strcmp(buf, text) == 0;
}

static void write_file(const char *path, const char *text) {
    FILE *f = fopen(path, "w");
    if (!f) return;
    fputs(text, f);
    fclose(f);
}

// A sandbox with secrets gets forkd's CA certificate (never a key) with each command. Trusting it lets the host's
// proxy answer TLS for the secret's host; every other host is still verified against the system store. The
// certificate goes in a bundle next to the system one so curl, Python and Node all find it through their usual
// variables, and the variable that carried it is removed so the command never sees it.
static void install_ca(struct request *q) {
    static const char var[] = "FORKD_CA_PEM=";
    static const char *system_bundles[] = { "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/cert.pem", NULL };
    char **e = q->env;
    while (*e && strncmp(*e, var, sizeof var - 1) != 0) e++;
    if (!*e) return;
    const char *pem = *e + sizeof var - 1;
    for (char **p = e; *p; p++) *p = p[1];

    mkdir("/etc/forkd", 0755);
    int changed = !file_equals("/etc/forkd/ca.pem", pem);
    if (changed) write_file("/etc/forkd/ca.pem", pem);
    // the system bundle can appear or change after the first command (ca-certificates installed later), so compare
    // it with the forkd bundle by stat instead of reading it each time
    const char *system_bundle = NULL;
    struct stat sys, cur;
    for (const char **b = system_bundles; *b; b++) {
        if (stat(*b, &sys) == 0) { system_bundle = *b; break; }
    }
    int stale = stat("/etc/forkd/ca-bundle.pem", &cur) != 0;
    if (!stale && system_bundle)
        stale = sys.st_mtime > cur.st_mtime || cur.st_size != sys.st_size + 1 + (off_t)strlen(pem);
    if (changed || stale) {
        // written aside and renamed so a concurrent command never reads a half-written bundle
        char tmp[64];
        snprintf(tmp, sizeof tmp, "/etc/forkd/ca-bundle.pem.%d", (int)getpid());
        FILE *out = fopen(tmp, "w");
        if (out) {
            FILE *in = system_bundle ? fopen(system_bundle, "r") : NULL;
            if (in) {
                char chunk[4096];
                size_t n;
                while ((n = fread(chunk, 1, sizeof chunk, in)) > 0) fwrite(chunk, 1, n, out);
                fclose(in);
            }
            fputs("\n", out);
            fputs(pem, out);
            if (fclose(out) == 0) rename(tmp, "/etc/forkd/ca-bundle.pem");
            else unlink(tmp);
        }
    }
    setenv("SSL_CERT_FILE", "/etc/forkd/ca-bundle.pem", 1);
    setenv("REQUESTS_CA_BUNDLE", "/etc/forkd/ca-bundle.pem", 1);
    setenv("CURL_CA_BUNDLE", "/etc/forkd/ca-bundle.pem", 1);
    setenv("NODE_EXTRA_CA_CERTS", "/etc/forkd/ca.pem", 1);
}

// per-command values go in after init's own env so they win
static void apply_request(const struct request *q) {
    if (q->cwd[0] && chdir(q->cwd) != 0) {
        dprintf(2, "forkd: cannot chdir to %s: %s\n", q->cwd, strerror(errno));
        _exit(127);
    }
    if (!q->cwd[0] && workdir[0]) chdir(workdir);
    for (char *const *e = q->env; *e; e++) {
        char *eq = strchr(*e, '=');
        *eq = '\0';
        setenv(*e, eq + 1, 1);
    }
}

static void run_command(int conn, char *args, uint32_t length) {
    struct request q;
    if (parse_request(args, length, &q) != 0) {
        send_exit(conn, 127);
        return;
    }
    install_ca(&q);
    printf("init: exec %s\n", q.argv[0]);
    mark(G_EXEC_LOGGED);

    int out[2], err[2];
    if (pipe2(out, O_CLOEXEC) != 0) {
        send_exit(conn, 127);
        return;
    }
    if (pipe2(err, O_CLOEXEC) != 0) {
        close(out[0]);
        close(out[1]);
        send_exit(conn, 127);
        return;
    }

    pid_t pid = fork();
    if (pid == 0) {
        setpgid(0, 0);
        int devnull = open("/dev/null", O_RDONLY);
        dup2(devnull, 0);
        dup2(out[1], 1);
        dup2(err[1], 2);
        if (devnull > 2) close(devnull);
        apply_request(&q);
        execvp(q.argv[0], q.argv);
        dprintf(2, "%s: %s\n", q.argv[0], strerror(errno));
        _exit(127);
    }
    mark(G_FORKED);
    close(out[1]);
    close(err[1]);
    if (pid < 0) {
        close(out[0]);
        close(err[0]);
        send_exit(conn, 127);
        return;
    }
    setpgid(pid, pid);

    struct pollfd fds[3] = {
        { .fd = out[0], .events = POLLIN },
        { .fd = err[0], .events = POLLIN },
        { .fd = conn, .events = POLLIN },
    };
    const uint32_t types[2] = { MSG_STDOUT, MSG_STDERR };
    int open_pipes = 2;
    int host_gone = 0;
    char chunk[4096];
    while (open_pipes > 0 && !host_gone) {
        if (poll(fds, 3, -1) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (fds[2].revents) {
            char byte;
            ssize_t n = recv(conn, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
            if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) host_gone = 1;
            else if (n > 0) fds[2].fd = -1;
        }
        for (int i = 0; i < 2 && !host_gone; i++) {
            if (fds[i].revents == 0) continue;
            ssize_t n = read(fds[i].fd, chunk, sizeof chunk);
            if (n > 0) {
                if (send_frame(conn, types[i], chunk, (uint32_t)n) != 0) host_gone = 1;
            } else if (n == 0 || errno != EINTR) {
                close(fds[i].fd);
                fds[i].fd = -1;
                open_pipes--;
            }
        }
    }
    if (host_gone) killpg(pid, SIGKILL);
    for (int i = 0; i < 2; i++) {
        if (fds[i].fd >= 0) close(fds[i].fd);
    }

    mark(G_DRAINED);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    mark(G_REAPED);
    // the daemon stops idle VMs hard, which would drop unflushed writes to a read-write root
    if (root_writable) sync();
    report_running();
    if (!host_gone) send_exit(conn, exit_code(status));
}

static void run_pty(int conn, char *args, uint32_t length) {
    struct request q;
    if (parse_request(args, length, &q) != 0) {
        send_exit(conn, 127);
        return;
    }
    install_ca(&q);
    printf("init: exec %s (pty)\n", q.argv[0]);

    int master = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0) {
        if (master >= 0) close(master);
        send_exit(conn, 127);
        return;
    }
    const char *slave_path = ptsname(master);

    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        int slave = open(slave_path, O_RDWR);
        ioctl(slave, TIOCSCTTY, 0);
        dup2(slave, 0);
        dup2(slave, 1);
        dup2(slave, 2);
        if (slave > 2) close(slave);
        setenv("TERM", "xterm-256color", 1);
        setenv("PS1", "[forkd] \\w # ", 1);
        apply_request(&q);
        execvp(q.argv[0], q.argv);
        dprintf(2, "%s: %s\n", q.argv[0], strerror(errno));
        _exit(127);
    }
    if (pid < 0) {
        close(master);
        send_exit(conn, 127);
        return;
    }

    struct pollfd fds[2] = {
        { .fd = master, .events = POLLIN },
        { .fd = conn, .events = POLLIN },
    };
    char chunk[4096];
    for (;;) {
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (fds[0].revents) {
            ssize_t n = read(master, chunk, sizeof chunk);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            if (send_frame(conn, MSG_STDOUT, chunk, (uint32_t)n) != 0) break;
        }
        if (fds[1].revents) {
            uint32_t type, len;
            if (recv_frame(conn, &type, payload, &len) != 0) break;
            if (type == MSG_STDIN) {
                write_all(master, payload, len);
            } else if (type == MSG_RESIZE && len == 2 * sizeof(uint16_t)) {
                uint16_t size[2];
                memcpy(size, payload, sizeof size);
                struct winsize ws = { .ws_row = size[0], .ws_col = size[1] };
                ioctl(master, TIOCSWINSZ, &ws);
            }
        }
    }
    close(master);
    kill(pid, SIGHUP);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (root_writable) sync();
    report_running();
    send_exit(conn, exit_code(status));
}

int main(void) {
    // starts by making device files available
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    mount("proc", "/proc", "proc", 0, NULL);
    // connects standard input and output to the console
    int console = open("/dev/console", O_RDWR);
    if (console >= 0) {
        dup2(console, 0);
        dup2(console, 1);
        dup2(console, 2);
    }
    // disables buffering for standard output
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("init: started\n");

    // loads the drivers listed in /modules/order (vsock, virtiofs, the root disk and its filesystems)
    load_modules();

    if (switch_to_disk_root() == 0) {
        printf("init: switched to root disk\n");
        setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
        setenv("HOME", "/root", 1);
        load_image_config();
    } else {
        printf("init: no root disk, using busybox from the initrd\n");
        setenv("PATH", "/bin", 1);
    }
    bring_up_loopback();
    start_proxy_relay();
    setenv("HTTPS_PROXY", "http://127.0.0.1:3128", 1);
    setenv("HTTP_PROXY", "http://127.0.0.1:3128", 1);
    setenv("https_proxy", "http://127.0.0.1:3128", 1);
    setenv("http_proxy", "http://127.0.0.1:3128", 1);
    setenv("NO_PROXY", "localhost,127.0.0.1", 1);
    setenv("no_proxy", "localhost,127.0.0.1", 1);
    setenv("NODE_USE_ENV_PROXY", "1", 1);
    mkdir("/dev/pts", 0755);
    mount("devpts", "/dev/pts", "devpts", 0, NULL);
    mkdir("/workspace", 0755);


    warm_up();

    // creates the server socket
    int server = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (server < 0) die("socket");
    // chooses the listening address and builds a vscock address
    struct sockaddr_vm addr = {
        .svm_family = AF_VSOCK,
        .svm_cid = VMADDR_CID_ANY,
        .svm_port = PORT,
    };
    // associates the socket with the chosen local address and port
    if (bind(server, (struct sockaddr *)&addr, sizeof addr) != 0) die("bind");
    if (listen(server, 1) != 0) die("listen"); // socket is now listening
    printf("init: listening on vsock port %d\n", PORT);

    // serves every open connection: a held one (forkd mcp) must not block a new one (forkd run)
    struct pollfd fds[1 + MAX_CONNS] = { { .fd = server, .events = POLLIN } };
    int tracing[1 + MAX_CONNS] = { 0 };
    int conns = 0;
    for (;;) {
        while (waitpid(-1, NULL, WNOHANG) > 0) {}
        // while a command's background process runs, look each second for it to end, and say so when it has
        int ready = poll(fds, 1 + conns, reported_running ? 1000 : -1);
        if (ready == 0 && !commands_left_running()) report_running();
        if (ready <= 0) continue;
        if (fds[0].revents) {
            int conn = accept4(server, NULL, NULL, SOCK_CLOEXEC);
            if (conn >= 0 && conns == MAX_CONNS) {
                close(conn);
            } else if (conn >= 0) {
                conns++;
                fds[conns] = (struct pollfd){ .fd = conn, .events = POLLIN };
                tracing[conns] = 0;
            }
        }
        for (int i = conns; i >= 1; i--) {
            if (fds[i].revents == 0) continue;
            int conn = fds[i].fd;
            uint32_t type, length;
            if (recv_frame(conn, &type, payload, &length) != 0) {
                close(conn);
                fds[i] = fds[conns];
                tracing[i] = tracing[conns];
                conns--;
                continue;
            }
            if (type == MSG_TRACE) tracing[i] = 1;
            int workspace_error = 0;
            if (type == MSG_EXEC || type == MSG_EXEC_PTY) {
                trace_begin();
                workspace_error = ensure_workspace();
                mark(G_MOUNT_LOGGED);
            }
            if (workspace_error) {
                char text[160];
                int n = snprintf(text, sizeof text, "forkd: the sandbox's workspace couldn't be mounted in its VM (%s); "
                                                    "the command didn't run\n", strerror(workspace_error));
                send_frame(conn, type == MSG_EXEC ? MSG_STDERR : MSG_STDOUT, text, (uint32_t)n);
                send_exit(conn, 127);
            } else if (type == MSG_EXEC) {
                run_command(conn, payload, length);
            } else if (type == MSG_EXEC_PTY) {
                run_pty(conn, payload, length);
            }
            if (tracing[i] && type == MSG_EXEC) {
                send_frame(conn, MSG_TRACE, trace_marks, sizeof trace_marks);
                tracing[i] = 0;
            }
        }
    }
}
