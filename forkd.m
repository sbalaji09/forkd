#import <Foundation/Foundation.h> // gives the basics: strings, URLs, arrays, and NSLog
#import <Virtualization/Virtualization.h> // Apple's VM framework where every VZ... class lives
#include <arpa/inet.h>
#include <ctype.h>
#include <fcntl.h>
#include <fts.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <sys/ioctl.h>
#include <sys/clonefile.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "proto.h"

#define GUEST_PORT 1024
#define PROXY_PORT 1025

static NSString *consoleLogPath;

// new class that inherits from NSObject
@interface VMDelegate : NSObject <VZVirtualMachineDelegate>
@end

// two methods
@implementation VMDelegate
// called when Linux shuts itself down before the command finished, which means something went wrong in the guest
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
    fprintf(stderr, "forkd: guest shut down unexpectedly (see %s)\n", consoleLogPath.UTF8String);
    exit(255);
}

// if VM crashes, we print why and exit with 1
- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
    fprintf(stderr, "forkd: vm stopped with error: %s\n", error.localizedDescription.UTF8String);
    exit(255);
}
@end

static VMDelegate *delegate;
static char guestPayload[MAX_PAYLOAD];
static char commandPayload[MAX_PAYLOAD];
static uint32_t commandLength;
static NSArray<NSString *> *runAllowList;
static NSString *networkLogPath;
static BOOL interactive;
static volatile sig_atomic_t windowChanged;
static struct termios originalTerminal;

enum { T_MAIN, T_READY, T_FD, T_SENT, T_EXIT, T_DONE, T_STEPS };
static const char *hostMarkNames[T_STEPS] = { "main", "ready", "fd", "sent", "exit", "done" };
static uint64_t hostMarks[T_STEPS];
static uint64_t guestMarks[16];
static uint32_t guestMarkCount;
static BOOL tracing;

static uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC);
}

static int usage(void) {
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

static NSString *forkdHome(void) {
    const char *env = getenv("FORKD_HOME");
    return env ? @(env) : [NSHomeDirectory() stringByAppendingPathComponent:@".forkd"];
}

static NSString *sandboxDir(NSString *name) {
    return [[forkdHome() stringByAppendingPathComponent:@"sandboxes"] stringByAppendingPathComponent:name];
}

static NSString *snapshotDir(NSString *name) {
    return [[forkdHome() stringByAppendingPathComponent:@"snapshots"] stringByAppendingPathComponent:name];
}

static double msSince(struct timespec start) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec - start.tv_sec) * 1e3 + (now.tv_nsec - start.tv_nsec) / 1e6;
}

static void writeMeta(NSString *dir, NSString *contents) {
    [contents writeToFile:[dir stringByAppendingPathComponent:@"meta"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *readMeta(NSString *dir, NSString *key) {
    NSString *contents = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"meta"]
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil];
    NSString *prefix = [key stringByAppendingString:@"="];
    for (NSString *line in [contents componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:prefix]) return [line substringFromIndex:prefix.length];
    }
    return nil;
}

static int cloneInto(NSString *source, NSString *dir) {
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *workspace = [dir stringByAppendingPathComponent:@"workspace"];
    if (clonefile(source.UTF8String, workspace.UTF8String, 0) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", source.UTF8String, strerror(errno));
        rmdir(dir.UTF8String);
        return -1;
    }
    return 0;
}

static NSString *guestDir(void) {
    char real[PATH_MAX];
    if (!realpath(NSBundle.mainBundle.executablePath.UTF8String, real)) return @"guest";
    return [[@(real) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"guest"];
}

static int validName(const char *s) {
    if (!isalnum((unsigned char)s[0])) return 0;
    for (; *s; s++) {
        if (!isalnum((unsigned char)*s) && *s != '-' && *s != '_' && *s != '.') return 0;
    }
    return 1;
}

static int isDirectory(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static BOOL validHostPattern(NSString *pattern) {
    NSString *host = [pattern hasPrefix:@"*."] ? [pattern substringFromIndex:2] : pattern;
    if (host.length == 0 || host.length > 253 || [host hasPrefix:@"."] || [host hasSuffix:@"."] ||
        [host containsString:@".."]) return NO;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:
                               @"abcdefghijklmnopqrstuvwxyz0123456789.-"] invertedSet];
    return [host rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static int addAllowHost(NSMutableArray<NSString *> *allow, const char *host) {
    NSString *pattern = @(host).lowercaseString;
    if (!allow || !validHostPattern(pattern)) {
        fprintf(stderr, "forkd: invalid --allow-host '%s'\n", host);
        return -1;
    }
    if (![allow containsObject:pattern]) [allow addObject:pattern];
    return 0;
}

static int parseTargetAndName(int argc, char *argv[], const char **target, const char **name,
                              NSMutableArray<NSString *> *allow) {
    *target = NULL;
    *name = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
            *name = argv[++i];
        } else if (strcmp(argv[i], "--allow-host") == 0 && i + 1 < argc) {
            if (addAllowHost(allow, argv[++i]) != 0) return -1;
        } else if (!*target && argv[i][0] != '-') {
            *target = argv[i];
        } else {
            return -1;
        }
    }
    return *target ? 0 : -1;
}

static int cmdInit(int argc, char *argv[]) {
    const char *repo, *name;
    if (parseTargetAndName(argc, argv, &repo, &name, nil) != 0) return usage();
    char real[PATH_MAX];
    if (!realpath(repo, real) || !isDirectory(real)) {
        fprintf(stderr, "forkd: %s is not a directory\n", repo);
        return 2;
    }
    NSString *base = name ? @(name) : @(real).lastPathComponent;
    if (!validName(base.UTF8String)) {
        fprintf(stderr, "forkd: invalid name '%s' (start with a letter or digit, then letters, digits, - _ .)\n", base.UTF8String);
        return 2;
    }
    NSString *basesDir = [forkdHome() stringByAppendingPathComponent:@"bases"];
    [NSFileManager.defaultManager createDirectoryAtPath:basesDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *link = [basesDir stringByAppendingPathComponent:base];
    if (symlink(real, link.UTF8String) != 0) {
        fprintf(stderr, "forkd: registering base '%s': %s\n", base.UTF8String, strerror(errno));
        return 1;
    }
    printf("registered base %s -> %s\n", base.UTF8String, real);
    return 0;
}

static int cmdCreate(int argc, char *argv[]) {
    const char *source, *name;
    NSMutableArray<NSString *> *allow = [NSMutableArray array];
    if (parseTargetAndName(argc, argv, &source, &name, allow) != 0) return usage();

    NSString *basePath = [[forkdHome() stringByAppendingPathComponent:@"bases"] stringByAppendingPathComponent:@(source)];
    const char *lookup = validName(source) && isDirectory(basePath.UTF8String) ? basePath.UTF8String : source;
    char real[PATH_MAX];
    if (!realpath(lookup, real) || !isDirectory(real)) {
        fprintf(stderr, "forkd: no base or directory named '%s'\n", source);
        return 2;
    }

    NSString *sandbox = name ? @(name) : @(real).lastPathComponent;
    if (!validName(sandbox.UTF8String)) {
        fprintf(stderr, "forkd: invalid name '%s' (use letters, digits, - _ .)\n", sandbox.UTF8String);
        return 2;
    }
    NSString *dir = sandboxDir(sandbox);
    if ([NSFileManager.defaultManager fileExistsAtPath:dir]) {
        fprintf(stderr, "forkd: sandbox '%s' already exists\n", sandbox.UTF8String);
        return 1;
    }

    NSString *snapshot = [sandbox stringByAppendingString:@".0"];
    if ([NSFileManager.defaultManager fileExistsAtPath:snapshotDir(snapshot)]) {
        fprintf(stderr, "forkd: checkpoint '%s' already exists\n", snapshot.UTF8String);
        return 1;
    }

    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    if (cloneInto(@(real), snapshotDir(snapshot)) != 0) return 1;
    writeMeta(snapshotDir(snapshot), [NSString stringWithFormat:@"source=%@\n", sandbox]);
    if (cloneInto([snapshotDir(snapshot) stringByAppendingPathComponent:@"workspace"], dir) != 0) return 1;
    writeMeta(dir, [NSString stringWithFormat:@"base=%s\nsnapshot=%@\n%@", real, snapshot,
                    allow.count ? [NSString stringWithFormat:@"allow=%@\n", [allow componentsJoinedByString:@","]] : @""]);
    printf("created sandbox %s from %s (clone took %.0f ms)\n", sandbox.UTF8String, real, msSince(start));
    return 0;
}

static NSArray<NSString *> *listNames(NSString *subdir) {
    NSString *root = [forkdHome() stringByAppendingPathComponent:subdir];
    return [[NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

static NSArray<NSString *> *sandboxesWhere(NSString *key, NSString *value) {
    NSMutableArray *matches = [NSMutableArray array];
    for (NSString *name in listNames(@"sandboxes")) {
        if ([readMeta(sandboxDir(name), key) isEqualToString:value]) [matches addObject:name];
    }
    return matches;
}

static void makeFoldersWritable(NSString *root) {
    char *paths[] = { (char *)root.UTF8String, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return;
    FTSENT *entry;
    while ((entry = fts_read(fts))) {
        if (entry->fts_info == FTS_D) chmod(entry->fts_path, (entry->fts_statp->st_mode & 07777) | S_IRWXU);
    }
    fts_close(fts);
}

static int removeTree(NSString *path) {
    makeFoldersWritable(path);
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtPath:path error:&error]) {
        fprintf(stderr, "forkd: removing %s: %s\n", path.UTF8String, error.localizedDescription.UTF8String);
        return -1;
    }
    return 0;
}

static void lockStore(void) {
    [NSFileManager.defaultManager createDirectoryAtPath:forkdHome() withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open([forkdHome() stringByAppendingPathComponent:@"lock"].UTF8String, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "forkd: waiting for another forkd command to finish...\n");
        flock(fd, LOCK_EX);
    }
}

static int lockSandbox(NSString *name, const char *command) {
    NSString *path = [sandboxDir(name) stringByAppendingPathComponent:@"lock"];
    int fd = open(path.UTF8String, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) {
        fprintf(stderr, "forkd: %s: %s\n", path.UTF8String, strerror(errno));
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        char holder[64] = "";
        ssize_t n = pread(fd, holder, sizeof holder - 1, 0);
        holder[n > 0 ? n : 0] = '\0';
        fprintf(stderr, "forkd: sandbox '%s' is busy (%s)\n", name.UTF8String, holder[0] ? holder : "another forkd command");
        close(fd);
        return -1;
    }
    char holder[64];
    int len = snprintf(holder, sizeof holder, "forkd %s, pid %d", command, getpid());
    ftruncate(fd, 0);
    pwrite(fd, holder, len, 0);
    return fd;
}

static NSString *makeSnapshot(NSString *sandbox, NSString *name, BOOL keep) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!name) {
        for (int k = 1;; k++) {
            name = [NSString stringWithFormat:@"%@.%d", sandbox, k];
            if (![fm fileExistsAtPath:snapshotDir(name)]) break;
        }
    }
    NSString *dir = snapshotDir(name);
    if ([fm fileExistsAtPath:dir]) {
        fprintf(stderr, "forkd: checkpoint '%s' already exists\n", name.UTF8String);
        return nil;
    }
    NSString *workspace = [sandboxDir(sandbox) stringByAppendingPathComponent:@"workspace"];
    if (cloneInto(workspace, dir) != 0) return nil;
    writeMeta(dir, [NSString stringWithFormat:@"source=%@\n%@", sandbox, keep ? @"checkpoint=1\n" : @""]);
    return name;
}

static int cmdCheckpoint(int argc, char *argv[]) {
    const char *sandbox, *name;
    if (parseTargetAndName(argc, argv, &sandbox, &name, nil) != 0 || !validName(sandbox)) return usage();
    if (!isDirectory([sandboxDir(@(sandbox)) stringByAppendingPathComponent:@"workspace"].UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s'\n", sandbox);
        return 2;
    }
    if (name && !validName(name)) {
        fprintf(stderr, "forkd: invalid name '%s' (use letters, digits, - _ .)\n", name);
        return 2;
    }
    if (name && isDirectory(sandboxDir(@(name)).UTF8String)) {
        fprintf(stderr, "forkd: '%s' is already a sandbox name; pick another checkpoint name\n", name);
        return 1;
    }
    if (lockSandbox(@(sandbox), "checkpoint") < 0) return 1;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    NSString *snapshot = makeSnapshot(@(sandbox), name ? @(name) : nil, YES);
    if (!snapshot) return 1;
    printf("%s\n", snapshot.UTF8String);
    fprintf(stderr, "checkpointed %s as %s (took %.0f ms)\n", sandbox, snapshot.UTF8String, msSince(start));
    return 0;
}

static int cmdFork(int argc, char *argv[]) {
    const char *parent = NULL;
    int count = 1;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) {
            count = atoi(argv[++i]);
        } else if (!parent && argv[i][0] != '-') {
            parent = argv[i];
        } else {
            return usage();
        }
    }
    if (!parent || !validName(parent)) return usage();
    const char *source = parent;
    if (count < 1 || count > 64) {
        fprintf(stderr, "forkd: -n must be between 1 and 64\n");
        return 2;
    }
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *snapshot;
    if (isDirectory([sandboxDir(@(source)) stringByAppendingPathComponent:@"workspace"].UTF8String)) {
        if (lockSandbox(@(source), "fork") < 0) return 1;
        snapshot = makeSnapshot(@(source), nil, NO);
        if (!snapshot) return 1;
    } else if (isDirectory(snapshotDir(@(source)).UTF8String)) {
        snapshot = @(source);
        parent = readMeta(snapshotDir(snapshot), @"source").UTF8String;
        if (!parent) {
            fprintf(stderr, "forkd: checkpoint '%s' has no source recorded\n", source);
            return 1;
        }
    } else {
        fprintf(stderr, "forkd: no sandbox or checkpoint named '%s'\n", source);
        return 2;
    }
    NSString *snapWorkspace = [snapshotDir(snapshot) stringByAppendingPathComponent:@"workspace"];

    int next = 1;
    for (int made = 0; made < count; made++) {
        NSString *child;
        do {
            child = [NSString stringWithFormat:@"%s-%d", parent, next++];
        } while ([fm fileExistsAtPath:sandboxDir(child)]);
        NSString *childDir = sandboxDir(child);
        if (cloneInto(snapWorkspace, childDir) != 0) return 1;
        NSString *inherited = readMeta(sandboxDir(@(parent)), @"allow");
        writeMeta(childDir, [NSString stringWithFormat:@"parent=%s\nsnapshot=%@\n%@", parent, snapshot,
                             inherited ? [NSString stringWithFormat:@"allow=%@\n", inherited] : @""]);
        printf("%s\n", child.UTF8String);
    }
    fprintf(stderr, "forked %s into %d (snapshot %s, took %.0f ms)\n", source, count, snapshot.UTF8String, msSince(start));
    return 0;
}

extern char **environ;

static NSString *originalOf(NSString *dir) {
    NSString *snapshot = readMeta(dir, @"snapshot");
    NSString *original = snapshot ? [snapshotDir(snapshot) stringByAppendingPathComponent:@"workspace"]
                                   : readMeta(dir, @"base");
    return original && isDirectory(original.UTF8String) ? original : nil;
}

static int spawnIn(NSString *dir, char *argv[], char *envp[], int stdoutFd, int stderrFd, pid_t *pid) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addchdir(&actions, dir.UTF8String);
    if (stdoutFd >= 0) posix_spawn_file_actions_adddup2(&actions, stdoutFd, STDOUT_FILENO);
    if (stderrFd >= 0) posix_spawn_file_actions_adddup2(&actions, stderrFd, STDERR_FILENO);
    int rc = posix_spawnp(pid, argv[0], &actions, NULL, argv, envp ? envp : environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) fprintf(stderr, "forkd: running %s: %s\n", argv[0], strerror(rc));
    return rc;
}

static int waitFor(pid_t pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static int runIn(NSString *dir, char *argv[], char *envp[], BOOL quiet) {
    int devnull = quiet ? open("/dev/null", O_WRONLY) : -1;
    pid_t pid;
    int rc = spawnIn(dir, argv, envp, devnull, devnull, &pid);
    if (devnull >= 0) close(devnull);
    return rc == 0 ? waitFor(pid) : -1;
}

static char **envWith(NSDictionary<NSString *, NSString *> *extra) {
    int count = 0;
    while (environ[count]) count++;
    char **envp = calloc(count + extra.count + 1, sizeof(char *));
    int i = 0;
    for (NSString *key in extra) {
        envp[i++] = strdup([NSString stringWithFormat:@"%@=%@", key, extra[key]].UTF8String);
    }
    memcpy(envp + i, environ, count * sizeof(char *));
    return envp;
}

static void freeEnv(char **envp, NSUInteger extraCount) {
    for (NSUInteger i = 0; i < extraCount; i++) free(envp[i]);
    free(envp);
}

static NSString *runCapture(NSString *dir, char *argv[], char *envp[]) {
    int out[2];
    if (pipe(out) != 0) return nil;
    int devnull = open("/dev/null", O_WRONLY);
    pid_t pid;
    int rc = spawnIn(dir, argv, envp, out[1], devnull, &pid);
    close(out[1]);
    close(devnull);
    NSFileHandle *reader = [[NSFileHandle alloc] initWithFileDescriptor:out[0] closeOnDealloc:YES];
    if (rc != 0) return nil;
    NSData *data = [reader readDataToEndOfFile];
    if (waitFor(pid) != 0) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *gitTree(NSString *gitDir, NSString *workTree, NSString *index) {
    NSDictionary *vars = @{ @"GIT_DIR" : gitDir, @"GIT_WORK_TREE" : workTree, @"GIT_INDEX_FILE" : index };
    char **envp = envWith(vars);
    char *add[] = { "git", "add", "-A", NULL };
    char *writeTree[] = { "git", "write-tree", NULL };
    NSString *tree = runIn(workTree, add, envp, YES) == 0 ? runCapture(workTree, writeTree, envp) : nil;
    freeEnv(envp, vars.count);
    if (!tree) fprintf(stderr, "forkd: git couldn't read %s\n", workTree.UTF8String);
    return tree;
}

static int writeDiff(NSString *original, NSString *workspace, FILE *dest, BOOL binary, BOOL color) {
    NSString *tmp = [forkdHome() stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"tmp/diff-%d", getpid()]];
    [NSFileManager.defaultManager createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *gitDir = [tmp stringByAppendingPathComponent:@"repo.git"];
    char *init[] = { "git", "init", "-q", "--bare", (char *)gitDir.UTF8String, NULL };

    int files = -1;
    NSString *treeA = nil, *treeB = nil;
    if (runIn(tmp, init, NULL, YES) == 0 &&
        (treeA = gitTree(gitDir, original, [tmp stringByAppendingPathComponent:@"a.index"])) &&
        (treeB = gitTree(gitDir, workspace, [tmp stringByAppendingPathComponent:@"b.index"]))) {
        char *diffArgs[9] = { "git", "-c", "core.quotepath=off", "diff", color ? "--color=always" : "--color=never" };
        int n = 5;
        if (binary) diffArgs[n++] = "--binary";
        diffArgs[n++] = (char *)treeA.UTF8String;
        diffArgs[n++] = (char *)treeB.UTF8String;
        diffArgs[n] = NULL;
        NSDictionary *vars = @{ @"GIT_DIR" : gitDir };
        char **envp = envWith(vars);
        int out[2];
        pid_t pid;
        if (pipe(out) == 0 && spawnIn(tmp, diffArgs, envp, out[1], -1, &pid) == 0) {
            close(out[1]);
            FILE *gitOut = fdopen(out[0], "r");
            char *line = NULL;
            size_t cap = 0;
            int count = 0;
            while (getline(&line, &cap, gitOut) > 0) {
                if (strstr(line, "diff --git ")) count++;
                fputs(line, dest);
            }
            free(line);
            fclose(gitOut);
            if (waitFor(pid) == 0) files = count;
        }
        freeEnv(envp, vars.count);
    }
    removeTree(tmp);
    return files;
}

static int cmdDiff(int argc, char *argv[]) {
    if (argc != 2 || !validName(argv[1])) return usage();
    NSString *dir = sandboxDir(@(argv[1]));
    NSString *workspace = [dir stringByAppendingPathComponent:@"workspace"];
    if (!isDirectory(workspace.UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s'\n", argv[1]);
        return 2;
    }
    NSString *original = originalOf(dir);
    if (!original) {
        fprintf(stderr, "forkd: can't find what '%s' started from\n", argv[1]);
        return 2;
    }
    int files = writeDiff(original, workspace, stdout, NO, isatty(STDOUT_FILENO));
    if (files < 0) return 2;
    return files > 0 ? 1 : 0;
}

static int cmdMerge(int argc, char *argv[]) {
    const char *name = NULL;
    BOOL dryRun = NO;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--dry-run") == 0) {
            dryRun = YES;
        } else if (!name && argv[i][0] != '-') {
            name = argv[i];
        } else {
            return usage();
        }
    }
    if (!name || !validName(name)) return usage();

    NSString *dir = sandboxDir(@(name));
    NSString *workspace = [dir stringByAppendingPathComponent:@"workspace"];
    if (!isDirectory(workspace.UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s'\n", name);
        return 2;
    }
    NSString *original = originalOf(dir);
    if (!original) {
        fprintf(stderr, "forkd: can't find what '%s' started from\n", name);
        return 2;
    }
    NSString *parent = readMeta(dir, @"parent");
    NSString *target = parent ? [sandboxDir(parent) stringByAppendingPathComponent:@"workspace"] : readMeta(dir, @"base");
    NSString *targetLabel = parent ?: target;
    if (!target || !isDirectory(target.UTF8String)) {
        fprintf(stderr, "forkd: '%s' has nowhere to merge into ('%s' no longer exists)\n", name, targetLabel.UTF8String);
        return 2;
    }
    if (lockSandbox(@(name), "merge") < 0 || (parent && lockSandbox(parent, "merge") < 0)) return 1;

    NSString *tmpDir = [forkdHome() stringByAppendingPathComponent:@"tmp"];
    [NSFileManager.defaultManager createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *patch = [tmpDir stringByAppendingPathComponent:[NSString stringWithFormat:@"merge-%d.patch", getpid()]];
    FILE *patchFile = fopen(patch.UTF8String, "w");
    if (!patchFile) {
        fprintf(stderr, "forkd: %s: %s\n", patch.UTF8String, strerror(errno));
        return 2;
    }
    int files = writeDiff(original, workspace, patchFile, YES, NO);
    fclose(patchFile);
    if (files <= 0) {
        unlink(patch.UTF8String);
        if (files == 0) printf("%s has no changes to merge\n", name);
        return files == 0 ? 0 : 2;
    }

    NSDictionary *vars = @{ @"GIT_CEILING_DIRECTORIES" : target.stringByDeletingLastPathComponent };
    char **envp = envWith(vars);

    char *patchPath = (char *)patch.UTF8String;
    char *check[] = { "git", "apply", "--check", "--whitespace=nowarn", patchPath, NULL };
    char *reverseCheck[] = { "git", "apply", "--check", "--reverse", "--whitespace=nowarn", patchPath, NULL };
    char *apply[] = { "git", "apply", "--whitespace=nowarn", patchPath, NULL };

    int result;
    if (runIn(target, check, envp, YES) != 0) {
        if (runIn(target, reverseCheck, envp, YES) == 0) {
            printf("%s is already merged into %s\n", name, targetLabel.UTF8String);
            result = 0;
        } else {
            runIn(target, check, envp, NO);
            fprintf(stderr, "forkd: can't merge %s into %s: the files above were also changed in %s. Nothing was changed.\n",
                    name, targetLabel.UTF8String, targetLabel.UTF8String);
            result = 1;
        }
    } else if (dryRun) {
        printf("%s merges cleanly into %s (%d file%s)\n", name, targetLabel.UTF8String, files, files == 1 ? "" : "s");
        result = 0;
    } else if (runIn(target, apply, envp, NO) == 0) {
        printf("merged %s into %s (%d file%s)\n", name, targetLabel.UTF8String, files, files == 1 ? "" : "s");
        result = 0;
    } else {
        fprintf(stderr, "forkd: applying %s to %s failed\n", name, targetLabel.UTF8String);
        result = 1;
    }
    freeEnv(envp, vars.count);
    unlink(patch.UTF8String);
    return result;
}

static int cmdRm(int argc, char *argv[]) {
    BOOL force = NO;
    int named = 0, failed = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--force") == 0) force = YES;
    }
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--force") == 0) continue;
        named++;
        const char *name = argv[i];
        if (!validName(name)) {
            fprintf(stderr, "forkd: invalid name '%s'\n", name);
            failed++;
            continue;
        }
        NSString *sandbox = sandboxDir(@(name));
        NSString *snapshot = snapshotDir(@(name));
        BOOL isSandbox = isDirectory(sandbox.UTF8String);
        if (!isSandbox && !isDirectory(snapshot.UTF8String)) {
            fprintf(stderr, "forkd: no sandbox or checkpoint named '%s'\n", name);
            failed++;
            continue;
        }
        NSArray *dependents = sandboxesWhere(isSandbox ? @"parent" : @"snapshot", @(name));
        if (dependents.count > 0 && !force) {
            fprintf(stderr, "forkd: not removing '%s': %s depend%s on it (remove %s first, or use --force)\n", name,
                    [dependents componentsJoinedByString:@", "].UTF8String, dependents.count == 1 ? "s" : "",
                    dependents.count == 1 ? "it" : "them");
            failed++;
            continue;
        }
        if (isSandbox && lockSandbox(@(name), "rm") < 0) {
            failed++;
            continue;
        }
        if (removeTree(isSandbox ? sandbox : snapshot) != 0) {
            failed++;
            continue;
        }
        printf("removed %s %s\n", isSandbox ? "sandbox" : "checkpoint", name);
    }
    if (named == 0) return usage();
    return failed ? 1 : 0;
}

static int cmdGc(int argc, char *argv[]) {
    BOOL dryRun = argc == 2 && strcmp(argv[1], "--dry-run") == 0;
    if (argc > 2 || (argc == 2 && !dryRun)) return usage();

    NSMutableSet *inUse = [NSMutableSet set];
    for (NSString *name in listNames(@"sandboxes")) {
        NSString *snapshot = readMeta(sandboxDir(name), @"snapshot");
        if (snapshot) [inUse addObject:snapshot];
    }

    int removed = 0;
    for (NSString *name in listNames(@"snapshots")) {
        if ([inUse containsObject:name] || [readMeta(snapshotDir(name), @"checkpoint") isEqualToString:@"1"]) continue;
        if (!dryRun && removeTree(snapshotDir(name)) != 0) continue;
        printf("%s snapshot %s\n", dryRun ? "would remove" : "removed", name.UTF8String);
        removed++;
    }

    NSString *tmp = [forkdHome() stringByAppendingPathComponent:@"tmp"];
    for (NSString *entry in listNames(@"tmp")) {
        NSRange dash = [entry rangeOfString:@"-"];
        pid_t pid = dash.location == NSNotFound ? 0 : [entry substringFromIndex:dash.location + 1].intValue;
        if (pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)) continue;
        if (!dryRun && removeTree([tmp stringByAppendingPathComponent:entry]) != 0) continue;
        printf("%s temp file %s\n", dryRun ? "would remove" : "removed", entry.UTF8String);
        removed++;
    }

    if (removed == 0) printf("nothing to clean up\n");
    return 0;
}

static int cmdList(void) {
    for (NSString *name in listNames(@"sandboxes")) {
        NSString *dir = sandboxDir(name);
        NSString *parent = readMeta(dir, @"parent");
        NSString *base = readMeta(dir, @"base");
        if (parent) {
            printf("%-20s forked from %s (snapshot %s)\n", name.UTF8String, parent.UTF8String, readMeta(dir, @"snapshot").UTF8String);
        } else if (base) {
            printf("%-20s created from %s\n", name.UTF8String, base.UTF8String);
        } else {
            printf("%s\n", name.UTF8String);
        }
    }

    NSArray *snapshots = listNames(@"snapshots");
    if (snapshots.count > 0) printf("\nsnapshots:\n");
    for (NSString *name in snapshots) {
        BOOL kept = [readMeta(snapshotDir(name), @"checkpoint") isEqualToString:@"1"];
        printf("%-20s from %s%s\n", name.UTF8String, readMeta(snapshotDir(name), @"source").UTF8String,
               kept ? " (checkpoint, kept by gc)" : "");
    }
    return 0;
}

// sets parameters associated with terminal
static void restoreTerminal(void) {
    tcsetattr(STDIN_FILENO, TCSANOW, &originalTerminal);
}

// we put terminal into raw mode so that every keystroke goes straight to the VM's shell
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

static int32_t streamCommand(int fd) {
    if (tracing) send_frame(fd, MSG_TRACE, "", 0);
    send_frame(fd, MSG_EXEC, commandPayload, commandLength);
    hostMarks[T_SENT] = now();

    // waits for the command's results and then displays the guest's output
    uint32_t type, length;
    while (recv_frame(fd, &type, guestPayload, &length) == 0) {
        if (type == MSG_STDOUT) {
            fwrite(guestPayload, 1, length, stdout);
            fflush(stdout);
        } else if (type == MSG_STDERR) {
            fwrite(guestPayload, 1, length, stderr);
        // detects when the command has finished
        } else if (type == MSG_EXIT && length == sizeof(int32_t)) {
            hostMarks[T_EXIT] = now();
            int32_t exitCode;
            memcpy(&exitCode, guestPayload, sizeof exitCode);
            if (tracing && recv_frame(fd, &type, guestPayload, &length) == 0 && type == MSG_TRACE) {
                guestMarkCount = MIN(length, sizeof guestMarks) / sizeof guestMarks[0];
                memcpy(guestMarks, guestPayload, guestMarkCount * sizeof guestMarks[0]);
            }
            return exitCode;
        }
    }
    return -1;
}

static int32_t streamShell(int fd) {
    send_frame(fd, MSG_EXEC_PTY, commandPayload, commandLength);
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

static void appendNetworkLog(NSString *logPath, NSString *line) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [[NSISO8601DateFormatter alloc] init]; });
    int fd = open(logPath.UTF8String, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return;
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:[NSDate date]], line];
    write_all(fd, entry.UTF8String, strlen(entry.UTF8String));
    close(fd);
}

static BOOL hostAllowed(NSString *host, NSArray<NSString *> *allow) {
    for (NSString *pattern in allow) {
        if ([pattern hasPrefix:@"*."]) {
            NSString *suffix = [pattern substringFromIndex:1];
            if ([host hasSuffix:suffix] && host.length > suffix.length) return YES;
        } else if ([host isEqualToString:pattern]) {
            return YES;
        }
    }
    return NO;
}

static BOOL isPublicAddress(const struct sockaddr *sa) {
    if (sa->sa_family == AF_INET) {
        uint32_t a = ntohl(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
        uint8_t b0 = a >> 24, b1 = (a >> 16) & 0xff;
        if (b0 == 0 || b0 == 10 || b0 == 127 || b0 >= 224) return NO;
        if (b0 == 169 && b1 == 254) return NO;
        if (b0 == 172 && (b1 & 0xf0) == 16) return NO;
        if (b0 == 192 && b1 == 168) return NO;
        if (b0 == 100 && (b1 & 0xc0) == 64) return NO;
        return YES;
    }
    if (sa->sa_family == AF_INET6) {
        const struct in6_addr *a = &((const struct sockaddr_in6 *)sa)->sin6_addr;
        if (IN6_IS_ADDR_LOOPBACK(a) || IN6_IS_ADDR_UNSPECIFIED(a) || IN6_IS_ADDR_LINKLOCAL(a) ||
            IN6_IS_ADDR_SITELOCAL(a) || IN6_IS_ADDR_MULTICAST(a) || IN6_IS_ADDR_V4MAPPED(a)) return NO;
        if ((a->s6_addr[0] & 0xfe) == 0xfc) return NO;
        return YES;
    }
    return NO;
}

static void relayBytes(int a, int b) {
    struct pollfd fds[2] = { { .fd = a, .events = POLLIN }, { .fd = b, .events = POLLIN } };
    int openDirections = 2;
    char buf[16384];
    while (openDirections > 0 && poll(fds, 2, -1) >= 0) {
        for (int i = 0; i < 2; i++) {
            if (fds[i].fd < 0 || fds[i].revents == 0) continue;
            ssize_t n = read(fds[i].fd, buf, sizeof buf);
            int other = i == 0 ? b : a;
            if (n > 0 && write_all(other, buf, (size_t)n) == 0) continue;
            shutdown(other, SHUT_WR);
            fds[i].fd = -1;
            openDirections--;
        }
    }
}

static void refuse(int fd, NSString *logPath, NSString *target, NSString *reason, const char *status) {
    appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (%@)", target, reason]);
    char reply[128];
    snprintf(reply, sizeof reply, "HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status);
    write_all(fd, reply, strlen(reply));
}

static void proxyConnection(int fd, NSArray<NSString *> *allow, NSString *logPath) {
    char request[4096];
    size_t length = 0;
    char *end = NULL;
    while (!end && length < sizeof request - 1) {
        ssize_t n = read(fd, request + length, sizeof request - 1 - length);
        if (n <= 0) return;
        length += (size_t)n;
        request[length] = '\0';
        end = strstr(request, "\r\n\r\n");
    }
    char host[256];
    unsigned port = 0;
    if (!end || sscanf(request, "CONNECT %255[^: \r\n]:%u HTTP/1.", host, &port) != 2) {
        char *lineEnd = strpbrk(request, "\r\n");
        if (lineEnd) *lineEnd = '\0';
        refuse(fd, logPath, @(request).length ? @(request) : @"(empty)", @"only HTTPS via CONNECT is supported", "405 Method Not Allowed");
        return;
    }
    NSString *name = @(host).lowercaseString;
    NSString *target = [NSString stringWithFormat:@"%@:%u", name, port];
    if (!validHostPattern(name)) {
        refuse(fd, logPath, target, @"malformed host", "400 Bad Request");
        return;
    }
    if (port != 443) {
        refuse(fd, logPath, target, @"only port 443 is allowed", "403 Forbidden");
        return;
    }
    if (!hostAllowed(name, allow)) {
        refuse(fd, logPath, target, @"not in allowlist", "403 Forbidden");
        return;
    }

    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM };
    struct addrinfo *results = NULL;
    if (getaddrinfo(host, "443", &hints, &results) != 0) {
        refuse(fd, logPath, target, @"name did not resolve", "502 Bad Gateway");
        return;
    }
    int upstream = -1;
    BOOL sawPrivate = NO;
    for (struct addrinfo *r = results; r && upstream < 0; r = r->ai_next) {
        if (!isPublicAddress(r->ai_addr)) {
            sawPrivate = YES;
            continue;
        }
        int s = socket(r->ai_family, SOCK_STREAM, 0);
        if (s >= 0 && connect(s, r->ai_addr, r->ai_addrlen) == 0) {
            upstream = s;
        } else if (s >= 0) {
            close(s);
        }
    }
    freeaddrinfo(results);
    if (upstream < 0) {
        refuse(fd, logPath, target, sawPrivate ? @"resolves to a private or local address" : @"could not connect",
               sawPrivate ? "403 Forbidden" : "502 Bad Gateway");
        return;
    }
    appendNetworkLog(logPath, [NSString stringWithFormat:@"allowed %@", target]);
    const char *ok = "HTTP/1.1 200 Connection established\r\n\r\n";
    write_all(fd, ok, strlen(ok));
    char *extra = end + 4;
    if (extra < request + length) write_all(upstream, extra, (size_t)(request + length - extra));
    relayBytes(fd, upstream);
    close(upstream);
}

@interface ProxyListener : NSObject <VZVirtioSocketListenerDelegate>
@property(nonatomic, copy) NSArray<NSString *> *allow;
@property(nonatomic, copy) NSString *logPath;
@property(nonatomic, strong) VZVirtioSocketListener *listener;
@end

@implementation ProxyListener
- (BOOL)listener:(VZVirtioSocketListener *)listener
    shouldAcceptNewConnection:(VZVirtioSocketConnection *)connection
             fromSocketDevice:(VZVirtioSocketDevice *)socketDevice {
    NSArray *allow = self.allow;
    NSString *logPath = self.logPath;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        proxyConnection(connection.fileDescriptor, allow, logPath);
        [connection close];
    });
    return YES;
}
@end

static ProxyListener *attachProxy(VZVirtualMachine *vm, NSArray<NSString *> *allow, NSString *logPath) {
    ProxyListener *proxy = [[ProxyListener alloc] init];
    proxy.allow = allow;
    proxy.logPath = logPath;
    proxy.listener = [[VZVirtioSocketListener alloc] init];
    proxy.listener.delegate = proxy;
    VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
    [device setSocketListener:proxy.listener forPort:PROXY_PORT];
    return proxy;
}

static off_t fileSize(NSString *path) {
    struct stat st;
    return stat(path.UTF8String, &st) == 0 ? st.st_size : 0;
}

static void reportBlocked(off_t logStart) {
    NSData *data = [NSData dataWithContentsOfFile:networkLogPath];
    if (!data || (off_t)data.length <= logStart) return;
    NSString *tail = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange((NSUInteger)logStart, data.length - (NSUInteger)logStart)]
                                           encoding:NSUTF8StringEncoding];
    NSUInteger blocked = 0;
    for (NSString *line in [tail componentsSeparatedByString:@"\n"]) {
        if ([line containsString:@" blocked "]) blocked++;
    }
    if (blocked > 0) {
        fprintf(stderr, "forkd: blocked %lu network connection%s (see %s)\n", (unsigned long)blocked,
                blocked == 1 ? "" : "s", networkLogPath.UTF8String);
    }
}

static dispatch_queue_t vmQueue;
static ProxyListener *coldProxy;
static off_t networkLogStart;

// function initialization for talking to the VM also known as the guest
static void talkToGuest(VZVirtualMachine *vm, int attemptsLeft) {
    // creates this vsock for the host (the user) to be able to talk to
    VZVirtioSocketDevice *socketDevice = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;

    // we then connect to the vsock through ports
    [socketDevice connectToPort:GUEST_PORT completionHandler:^(VZVirtioSocketConnection *connection, NSError *connectError) {
        if (connectError) {
            if (attemptsLeft == 0) {
                fprintf(stderr, "forkd: could not reach guest: %s\n", connectError.localizedDescription.UTF8String);
                exit(255);
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), vmQueue, ^{
                talkToGuest(vm, attemptsLeft - 1);
            });
            return;
        }

        // streaming blocks, so it runs on the main thread while the VM's own queue stays free for network connections
        dispatch_async(dispatch_get_main_queue(), ^{
            int fd = connection.fileDescriptor;
            int32_t exitCode = interactive ? streamShell(fd) : streamCommand(fd);

            // reports the result and shuts things down
            if (interactive) restoreTerminal();
            if (exitCode < 0) {
                fprintf(stderr, "forkd: lost connection to guest before the command finished\n");
                exitCode = 255;
            }
            reportBlocked(networkLogStart);
            dispatch_async(vmQueue, ^{
                [connection close];
                [vm stopWithCompletionHandler:^(NSError *stopError) {
                    exit(exitCode);
                }];
            });
        });
    }];
}

static VZSingleDirectoryShare *workspaceShare(NSString *workspace) {
    NSURL *url = [NSURL fileURLWithPath:workspace];
    return [[VZSingleDirectoryShare alloc] initWithDirectory:[[VZSharedDirectory alloc] initWithURL:url readOnly:NO]];
}

static VZVirtualMachineConfiguration *makeVMConfig(NSString *workspace, NSString *logPath) {
    NSString *guest = guestDir();

    // framework takes file locations as NSURL objects (represents the location of a resource in Objective-C)
    NSURL *kernelURL = [NSURL fileURLWithPath:[guest stringByAppendingPathComponent:@"Image"]];
    // two-step Objective-C way to make an object where alloc reserves the memory and initWithKernelURL: fills it in
    VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:kernelURL];
    // points at the initrd and without it, the kernel boots and panics because there is no first program to run
    loader.initialRamdiskURL = [NSURL fileURLWithPath:[guest stringByAppendingPathComponent:@"initrd"]];
    // text the kernel receives at startup which tells ito print its log
    loader.commandLine = @"console=hvc0";

    // makes an empty configuration and fills in all its fields with the variables from above
    VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
    config.bootLoader = loader; // previous loader
    config.CPUCount = 1; // VM gets one virtual CPU core
    config.memorySize = 512ull * 1024 * 1024; // how much memory = 1024 x 1024 x 1024

    int logFd = open(logPath.UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (logFd < 0) {
        fprintf(stderr, "forkd: %s: %s\n", logPath.UTF8String, strerror(errno));
        return nil;
    }
    NSFileHandle *out = [[NSFileHandle alloc] initWithFileDescriptor:logFd closeOnDealloc:YES];

    // host's end of the cable (guest gets no input, and its console output goes to the sandbox's console.log)
    VZFileHandleSerialPortAttachment *attachment =
        [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil
                                                          fileHandleForWriting:out];
    // virtual console device inside the VM
    VZVirtioConsoleDeviceSerialPortConfiguration *console =
        [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    // configuration accepts a list of ports so the one console goes inside an array
    console.attachment = attachment;
    config.serialPorts = @[ console ];

    config.socketDevices = @[ [[VZVirtioSocketDeviceConfiguration alloc] init] ];
    config.entropyDevices = @[ [[VZVirtioEntropyDeviceConfiguration alloc] init] ];

    NSURL *rootURL = [NSURL fileURLWithPath:[guest stringByAppendingPathComponent:@"rootfs.img"]];
    if ([NSFileManager.defaultManager fileExistsAtPath:rootURL.path]) {
        NSError *diskError = nil;
        VZDiskImageStorageDeviceAttachment *disk =
            [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:rootURL readOnly:YES error:&diskError];
        if (!disk) {
            fprintf(stderr, "forkd: %s: %s\n", rootURL.path.UTF8String, diskError.localizedDescription.UTF8String);
            return nil;
        }
        config.storageDevices = @[ [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:disk] ];
    }

    VZVirtioFileSystemDeviceConfiguration *fs =
        [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"workspace"];
    if (workspace) fs.share = workspaceShare(workspace);
    config.directorySharingDevices = @[ fs ];

    // checks the whole configuration before anything runs like whether memory is within limits and the files exist
    NSError *error = nil;
    if (![config validateWithError:&error]) {
        fprintf(stderr, "forkd: invalid config: %s\n", error.localizedDescription.UTF8String);
        return nil;
    }
    return config;
}

static int runInVM(NSString *workspace) {
    VZVirtualMachineConfiguration *config = makeVMConfig(workspace, consoleLogPath);
    if (!config) return 255;

    // actually creates the VM, on its own queue so it can serve network connections while the main thread streams output
    vmQueue = dispatch_queue_create("forkd.vm", DISPATCH_QUEUE_SERIAL);
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config queue:vmQueue];

    delegate = [[VMDelegate alloc] init];
    dispatch_async(vmQueue, ^{
        vm.delegate = delegate;
        coldProxy = attachProxy(vm, runAllowList, networkLogPath);

        // this actually starts the VM by beginning booting and returning immediately
        [vm startWithCompletionHandler:^(NSError *startError) {
            if (startError) {
                fprintf(stderr, "forkd: start failed: %s\n", startError.localizedDescription.UTF8String);
                exit(255);
            }
            talkToGuest(vm, 50);
        }];
    });

    // stops main returning and exiting the program before the VM starts up
    // hands the main thread to the system's event loop and never returns
    dispatch_main();
}

static int daemonAddress(struct sockaddr_un *addr) {
    memset(addr, 0, sizeof *addr);
    addr->sun_family = AF_UNIX;
    const char *path = [forkdHome() stringByAppendingPathComponent:@"daemon.sock"].UTF8String;
    if (strlen(path) >= sizeof addr->sun_path) return -1;
    strcpy(addr->sun_path, path);
    return 0;
}

static int sendWithFd(int sock, const char *text, int fd) {
    struct iovec iov = { .iov_base = (void *)text, .iov_len = strlen(text) };
    char control[CMSG_SPACE(sizeof(int))];
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (fd >= 0) {
        memset(control, 0, sizeof control);
        msg.msg_control = control;
        msg.msg_controllen = sizeof control;
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        cmsg->cmsg_level = SOL_SOCKET;
        cmsg->cmsg_type = SCM_RIGHTS;
        cmsg->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(cmsg), &fd, sizeof fd);
    }
    return sendmsg(sock, &msg, 0) < 0 ? -1 : 0;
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

static int runViaDaemon(NSString *workspace) {
    hostMarks[T_READY] = now();
    struct sockaddr_un addr;
    if (daemonAddress(&addr) != 0) return -1;
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) return -1;
    if (connect(sock, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(sock);
        return -1;
    }
    NSString *request = [NSString stringWithFormat:@"run %@\t%@%s\n", workspace, [runAllowList componentsJoinedByString:@","],
                                                    tracing ? "\ttrace" : ""];
    char reply[512];
    int fd = -1;
    if (write_all(sock, request.UTF8String, strlen(request.UTF8String)) != 0 ||
        receiveWithFd(sock, reply, sizeof reply, &fd) <= 0 || fd < 0) {
        fprintf(stderr, "forkd: daemon refused: %s\n", reply[0] ? reply : "no reply");
        close(sock);
        return 255;
    }
    hostMarks[T_FD] = now();
    int32_t exitCode = interactive ? streamShell(fd) : streamCommand(fd);
    if (interactive) restoreTerminal();
    if (exitCode < 0) {
        fprintf(stderr, "forkd: lost connection to guest before the command finished\n");
        exitCode = 255;
    }
    reportBlocked(networkLogStart);
    hostMarks[T_DONE] = now();
    if (tracing) printTrace(reply + 2);
    return exitCode;
}

@interface WarmVM : NSObject
@property(nonatomic, strong) VZVirtualMachine *vm;
@property(nonatomic, strong) VZVirtioSocketConnection *connection;
@property(nonatomic, strong) dispatch_source_t clientWatch;
@property(nonatomic, strong) ProxyListener *proxy;
@property(nonatomic) BOOL traced;
@end

@implementation WarmVM
@end

static NSMutableArray<WarmVM *> *readyVMs;
static NSMutableSet<WarmVM *> *busyVMs;
static NSMutableSet<VZVirtualMachine *> *bootingVMs;
static NSMutableArray<NSArray *> *waitingClients;
static id<VZVirtualMachineDelegate> poolDelegate;
static int poolSize = 2;
static int vmCounter = 0;
static void refillPool(void);

static void finishVM(WarmVM *w) {
    uint64_t start = now();
    if (w.clientWatch) dispatch_source_cancel(w.clientWatch);
    w.clientWatch = nil;
    [w.connection close];
    [w.vm stopWithCompletionHandler:^(NSError *error) {
        [busyVMs removeObject:w];
        if (w.traced) printf("daemon: trace finishVM stopped_us=%llu\n", (now() - start) / 1000);
    }];
    if (w.traced) printf("daemon: trace finishVM call_us=%llu\n", (now() - start) / 1000);
}

static void handOver(WarmVM *w, int client, NSString *workspace, NSArray<NSString *> *allow, NSString *trace) {
    uint64_t handover = now();
    VZVirtioFileSystemDevice *fs = (VZVirtioFileSystemDevice *)w.vm.directorySharingDevices.firstObject;
    fs.share = workspaceShare(workspace);
    uint64_t shared = now();
    w.proxy = attachProxy(w.vm, allow, [workspace.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"network.log"]);
    uint64_t proxied = now();
    [busyVMs addObject:w];
    w.traced = trace.length > 0;
    NSString *reply = w.traced ? [NSString stringWithFormat:@"ok %@ handover=%llu share=%llu proxy=%llu", trace, handover, shared, proxied]
                               : @"ok";
    if (sendWithFd(client, reply.UTF8String, w.connection.fileDescriptor) != 0) {
        close(client);
        finishVM(w);
        return;
    }
    printf("daemon: handed a warm VM to %s\n", workspace.UTF8String);
    dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, client, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(watch, ^{
        char byte;
        if (read(client, &byte, 1) <= 0) finishVM(w);
    });
    dispatch_source_set_cancel_handler(watch, ^{
        close(client);
    });
    w.clientWatch = watch;
    dispatch_resume(watch);
}

static void connectWarm(VZVirtualMachine *vm, int attemptsLeft) {
    VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
    [device connectToPort:GUEST_PORT completionHandler:^(VZVirtioSocketConnection *connection, NSError *error) {
        if (error) {
            if (attemptsLeft > 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    connectWarm(vm, attemptsLeft - 1);
                });
                return;
            }
            fprintf(stderr, "daemon: a VM booted but never answered: %s\n", error.localizedDescription.UTF8String);
            [bootingVMs removeObject:vm];
            [vm stopWithCompletionHandler:^(NSError *e) {}];
            return;
        }
        [bootingVMs removeObject:vm];
        WarmVM *w = [[WarmVM alloc] init];
        w.vm = vm;
        w.connection = connection;
        if (waitingClients.count > 0) {
            NSArray *waiting = waitingClients.firstObject;
            [waitingClients removeObjectAtIndex:0];
            handOver(w, [waiting[0] intValue], waiting[1], waiting[2], waiting[3]);
            refillPool();
        } else {
            [readyVMs addObject:w];
            printf("daemon: %lu warm VM%s ready\n", (unsigned long)readyVMs.count, readyVMs.count == 1 ? "" : "s");
        }
    }];
}

static BOOL bootWarm(void) {
    NSString *log = [forkdHome() stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"pool/vm-%d.log", vmCounter++ % (poolSize * 4)]];
    VZVirtualMachineConfiguration *config = makeVMConfig(nil, log);
    if (!config) return NO;
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
    vm.delegate = poolDelegate;
    [bootingVMs addObject:vm];
    [vm startWithCompletionHandler:^(NSError *error) {
        if (error) {
            fprintf(stderr, "daemon: VM failed to start: %s\n", error.localizedDescription.UTF8String);
            [bootingVMs removeObject:vm];
            return;
        }
        connectWarm(vm, 100);
    }];
    return YES;
}

static void refillPool(void) {
    while ((int)(readyVMs.count + bootingVMs.count) < poolSize) {
        if (!bootWarm()) break;
    }
}

static void retireVM(VZVirtualMachine *vm) {
    for (WarmVM *w in [readyVMs copy]) {
        if (w.vm == vm) [readyVMs removeObject:w];
    }
    for (WarmVM *w in [busyVMs copy]) {
        if (w.vm == vm) {
            if (w.clientWatch) dispatch_source_cancel(w.clientWatch);
            [busyVMs removeObject:w];
        }
    }
    [bootingVMs removeObject:vm];
    refillPool();
}

@interface PoolDelegate : NSObject <VZVirtualMachineDelegate>
@end

@implementation PoolDelegate
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
    fprintf(stderr, "daemon: a VM shut itself down\n");
    retireVM(vm);
}

- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
    fprintf(stderr, "daemon: a VM stopped with error: %s\n", error.localizedDescription.UTF8String);
    retireVM(vm);
}
@end

static BOOL validWorkspaceRequest(NSString *path) {
    NSString *prefix = [[forkdHome() stringByAppendingPathComponent:@"sandboxes"] stringByAppendingString:@"/"];
    NSArray *parts = [[path substringFromIndex:MIN(prefix.length, path.length)] componentsSeparatedByString:@"/"];
    return [path hasPrefix:prefix] && parts.count == 2 && validName([parts[0] UTF8String]) &&
           [parts[1] isEqualToString:@"workspace"] && isDirectory(path.UTF8String);
}

static void acceptClient(int listener) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) return;
    fcntl(client, F_SETFD, FD_CLOEXEC);
    char request[PATH_MAX + 16];
    ssize_t n = read(client, request, sizeof request - 1);
    uint64_t received = now();
    request[n > 0 ? n : 0] = '\0';
    char *newline = strchr(request, '\n');
    if (newline) *newline = '\0';
    char *tab = strchr(request, '\t');
    if (tab) *tab = '\0';
    char *traceField = tab ? strchr(tab + 1, '\t') : NULL;
    if (traceField) *traceField++ = '\0';
    NSString *workspace = strncmp(request, "run ", 4) == 0 ? @(request + 4) : nil;
    NSMutableArray<NSString *> *allow = [NSMutableArray array];
    BOOL validAllow = YES;
    for (NSString *host in [(tab ? @(tab + 1) : @"") componentsSeparatedByString:@","]) {
        if (host.length == 0) continue;
        if (validHostPattern(host)) {
            [allow addObject:host];
        } else {
            validAllow = NO;
        }
    }
    if (!workspace || !validWorkspaceRequest(workspace) || !validAllow || (traceField && strcmp(traceField, "trace") != 0)) {
        sendWithFd(client, "bad request", -1);
        close(client);
        return;
    }
    NSString *trace = traceField ? [NSString stringWithFormat:@"received=%llu parsed=%llu", received, now()] : @"";
    if (readyVMs.count > 0) {
        WarmVM *w = readyVMs.firstObject;
        [readyVMs removeObjectAtIndex:0];
        handOver(w, client, workspace, allow, trace);
    } else {
        [waitingClients addObject:@[ @(client), workspace, allow, trace ]];
    }
    refillPool();
}

static int cmdDaemon(int argc, char *argv[]) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--pool") == 0 && i + 1 < argc) {
            poolSize = atoi(argv[++i]);
        } else {
            return usage();
        }
    }
    if (poolSize < 1 || poolSize > 16) {
        fprintf(stderr, "forkd: --pool must be between 1 and 16\n");
        return 2;
    }
    struct sockaddr_un addr;
    if (daemonAddress(&addr) != 0) {
        fprintf(stderr, "forkd: socket path too long; use a shorter FORKD_HOME\n");
        return 2;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:[forkdHome() stringByAppendingPathComponent:@"pool"]
                            withIntermediateDirectories:YES attributes:nil error:nil];

    int probe = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(probe, (struct sockaddr *)&addr, sizeof addr) == 0) {
        fprintf(stderr, "forkd: a daemon is already running (%s)\n", addr.sun_path);
        return 1;
    }
    close(probe);
    unlink(addr.sun_path);

    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    mode_t oldMask = umask(077);
    int bound = bind(listener, (struct sockaddr *)&addr, sizeof addr);
    umask(oldMask);
    if (bound != 0 || listen(listener, 16) != 0) {
        fprintf(stderr, "forkd: %s: %s\n", addr.sun_path, strerror(errno));
        return 1;
    }

    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    readyVMs = [NSMutableArray array];
    busyVMs = [NSMutableSet set];
    bootingVMs = [NSMutableSet set];
    waitingClients = [NSMutableArray array];
    poolDelegate = [[PoolDelegate alloc] init];

    dispatch_source_t acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(acceptSource, ^{
        acceptClient(listener);
    });
    dispatch_resume(acceptSource);

    static dispatch_source_t stopSources[2];
    int stopSignals[2] = { SIGINT, SIGTERM };
    for (int i = 0; i < 2; i++) {
        signal(stopSignals[i], SIG_IGN);
        stopSources[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, stopSignals[i], 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(stopSources[i], ^{
            unlink(addr.sun_path);
            printf("daemon: stopped\n");
            exit(0);
        });
        dispatch_resume(stopSources[i]);
    }

    printf("daemon: listening on %s, keeping %d VM%s warm\n", addr.sun_path, poolSize, poolSize == 1 ? "" : "s");
    refillPool();
    dispatch_main();
}

static int startSandbox(int argc, char *argv[], BOOL shell) {
    if (argc < 2 || !validName(argv[1])) return usage();
    NSMutableArray<NSString *> *allow = [NSMutableArray array];
    for (NSString *host in [readMeta(sandboxDir(@(argv[1])), @"allow") componentsSeparatedByString:@","]) {
        if (host.length > 0 && validHostPattern(host)) [allow addObject:host];
    }
    int i = 2;
    while (i + 1 < argc && strcmp(argv[i], "--allow-host") == 0) {
        if (addAllowHost(allow, argv[i + 1]) != 0) return 2;
        i += 2;
    }
    runAllowList = allow;
    if (i < argc && strcmp(argv[i], "--") == 0) i++;
    if (i >= argc && !shell) return usage();
    interactive = shell;
    commandLength = 0;
    if (i >= argc) {
        memcpy(commandPayload, "sh", 3);
        commandLength = 3;
    }
    for (; i < argc; i++) {
        size_t n = strlen(argv[i]) + 1;
        if (commandLength + n > MAX_PAYLOAD) {
            fprintf(stderr, "forkd: command is too long\n");
            return 2;
        }
        memcpy(commandPayload + commandLength, argv[i], n);
        commandLength += (uint32_t)n;
    }

    NSString *dir = sandboxDir(@(argv[1]));
    NSString *workspace = [dir stringByAppendingPathComponent:@"workspace"];
    if (!isDirectory(workspace.UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s' (create it with: forkd create <base> --name %s)\n", argv[1], argv[1]);
        return 2;
    }
    if (lockSandbox(@(argv[1]), shell ? "shell" : "run") < 0) return 1;
    consoleLogPath = [dir stringByAppendingPathComponent:@"console.log"];
    networkLogPath = [dir stringByAppendingPathComponent:@"network.log"];
    networkLogStart = fileSize(networkLogPath);
    signal(SIGPIPE, SIG_IGN);
    int viaDaemon = runViaDaemon(workspace);
    if (viaDaemon >= 0) return viaDaemon;
    return runInVM(workspace);
}

#define MCP_OUTPUT_LIMIT (100 * 1024)
#define MCP_FILE_LIMIT (1024 * 1024)

static NSString *decodeText(NSData *data) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
}

static NSDictionary *runSelf(NSArray<NSString *> *args, int timeoutSeconds) {
    char exe[PATH_MAX];
    if (!realpath(NSBundle.mainBundle.executablePath.UTF8String, exe)) return nil;
    char **argv = calloc(args.count + 2, sizeof(char *));
    argv[0] = exe;
    for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = (char *)args[i].UTF8String;

    int out[2], err[2];
    if (pipe(out) != 0 || pipe(err) != 0) {
        free(argv);
        return nil;
    }
    int devnull = open("/dev/null", O_RDONLY);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, devnull, STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, err[1], STDERR_FILENO);
    int fdsToClose[] = { out[0], out[1], err[0], err[1], devnull };
    for (int i = 0; i < 5; i++) posix_spawn_file_actions_addclose(&actions, fdsToClose[i]);
    pid_t pid;
    int rc = posix_spawn(&pid, exe, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    free(argv);
    close(out[1]);
    close(err[1]);
    close(devnull);
    if (rc != 0) {
        close(out[0]);
        close(err[0]);
        return nil;
    }

    NSMutableData *buffers[2] = { [NSMutableData data], [NSMutableData data] };
    BOOL truncated = NO, timedOut = NO;
    struct pollfd fds[2] = { { .fd = out[0], .events = POLLIN }, { .fd = err[0], .events = POLLIN } };
    int open_pipes = 2;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    char chunk[16384];
    while (open_pipes > 0) {
        int remaining = timedOut ? -1 : (int)(timeoutSeconds * 1000 - msSince(start));
        if (!timedOut && remaining <= 0) {
            kill(pid, SIGTERM);
            timedOut = YES;
            continue;
        }
        int ready = poll(fds, 2, remaining);
        if (ready < 0 && errno != EINTR) break;
        for (int i = 0; i < 2 && ready > 0; i++) {
            if (fds[i].fd < 0 || fds[i].revents == 0) continue;
            ssize_t n = read(fds[i].fd, chunk, sizeof chunk);
            if (n > 0) {
                NSUInteger room = MCP_OUTPUT_LIMIT > buffers[i].length ? MCP_OUTPUT_LIMIT - buffers[i].length : 0;
                [buffers[i] appendBytes:chunk length:MIN((NSUInteger)n, room)];
                if ((NSUInteger)n > room) truncated = YES;
            } else {
                close(fds[i].fd);
                fds[i].fd = -1;
                open_pipes--;
            }
        }
    }
    int exitCode = waitFor(pid);
    return @{
        @"exit" : @(exitCode),
        @"stdout" : decodeText(buffers[0]),
        @"stderr" : decodeText(buffers[1]),
        @"timedOut" : @(timedOut),
        @"truncated" : @(truncated),
    };
}

static NSDictionary *toolResult(NSString *text, BOOL isError) {
    return @{ @"content" : @[ @{ @"type" : @"text", @"text" : text } ], @"isError" : @(isError) };
}

static NSDictionary *commandResult(NSDictionary *r, BOOL (^failed)(int exitCode)) {
    if (!r) return toolResult(@"forkd: couldn't run the command", YES);
    int exitCode = [r[@"exit"] intValue];
    NSMutableString *text = [NSMutableString string];
    NSString *out = r[@"stdout"], *err = r[@"stderr"];
    if (out.length) [text appendString:out];
    if (err.length) [text appendFormat:@"%@%@", text.length ? @"\n" : @"", err];
    if ([r[@"truncated"] boolValue]) [text appendFormat:@"\n[output truncated at %d KB]", MCP_OUTPUT_LIMIT / 1024];
    if ([r[@"timedOut"] boolValue]) [text appendString:@"\n[timed out; the command was stopped]"];
    if (text.length == 0) [text appendString:@"(no output)"];
    return toolResult(text, failed(exitCode) || [r[@"timedOut"] boolValue]);
}

static NSString *stringArg(NSDictionary *args, NSString *key) {
    id value = args[key];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static BOOL addAllowArgs(NSMutableArray *cli, NSDictionary *args) {
    id hosts = args[@"allow_hosts"];
    if (!hosts) return YES;
    if (![hosts isKindOfClass:[NSArray class]]) return NO;
    for (id host in hosts) {
        if (![host isKindOfClass:[NSString class]]) return NO;
        [cli addObjectsFromArray:@[ @"--allow-host", host ]];
    }
    return YES;
}

static NSString *workspaceFile(NSString *sandbox, NSString *relative, BOOL forWrite, NSString **problem) {
    if (!sandbox || !validName(sandbox.UTF8String)) {
        *problem = @"invalid sandbox name";
        return nil;
    }
    char root[PATH_MAX];
    NSString *workspace = [sandboxDir(sandbox) stringByAppendingPathComponent:@"workspace"];
    if (!realpath(workspace.UTF8String, root)) {
        *problem = [NSString stringWithFormat:@"no sandbox named '%@'", sandbox];
        return nil;
    }
    NSString *rootPath = @(root);
    if (!relative.length || [relative hasPrefix:@"/"]) {
        *problem = @"path must be relative to the workspace";
        return nil;
    }
    NSString *full = [rootPath stringByAppendingPathComponent:relative];
    NSString *checked = forWrite ? full.stringByDeletingLastPathComponent : full;
    char real[PATH_MAX];
    if (!realpath(checked.UTF8String, real)) {
        *problem = [NSString stringWithFormat:@"%@: %s", relative, strerror(errno)];
        return nil;
    }
    NSString *realPath = @(real);
    if (![realPath isEqualToString:rootPath] && ![realPath hasPrefix:[rootPath stringByAppendingString:@"/"]]) {
        *problem = [NSString stringWithFormat:@"%@ resolves outside the workspace; refusing", relative];
        return nil;
    }
    return forWrite ? [realPath stringByAppendingPathComponent:full.lastPathComponent] : realPath;
}

static NSDictionary *readWorkspaceFile(NSDictionary *args) {
    NSString *problem = nil;
    NSString *path = workspaceFile(stringArg(args, @"sandbox"), stringArg(args, @"path"), NO, &problem);
    if (!path) return toolResult(problem, YES);
    int fd = open(path.UTF8String, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        if (fd >= 0) close(fd);
        return toolResult([NSString stringWithFormat:@"%@ is not a readable file", stringArg(args, @"path")], YES);
    }
    if (st.st_size > MCP_FILE_LIMIT) {
        close(fd);
        return toolResult([NSString stringWithFormat:@"file is %lld bytes; the limit is %d", (long long)st.st_size, MCP_FILE_LIMIT], YES);
    }
    NSData *data = [[[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES] readDataToEndOfFile];
    return toolResult(decodeText(data), NO);
}

static NSDictionary *writeWorkspaceFile(NSDictionary *args) {
    NSString *content = stringArg(args, @"content");
    if (!content) return toolResult(@"content must be a string", YES);
    NSString *problem = nil;
    NSString *path = workspaceFile(stringArg(args, @"sandbox"), stringArg(args, @"path"), YES, &problem);
    if (!path) return toolResult(problem, YES);
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) return toolResult([NSString stringWithFormat:@"%@: %s", stringArg(args, @"path"), strerror(errno)], YES);
    const char *bytes = content.UTF8String;
    int rc = write_all(fd, bytes, strlen(bytes));
    close(fd);
    if (rc != 0) return toolResult(@"write failed", YES);
    return toolResult([NSString stringWithFormat:@"wrote %lu bytes to %@", strlen(bytes), stringArg(args, @"path")], NO);
}

static NSArray *mcpTools(void) {
    NSDictionary *nameProp = @{ @"type" : @"string", @"description" : @"Sandbox name" };
    NSDictionary *hostsProp = @{ @"type" : @"array", @"items" : @{ @"type" : @"string" },
                                 @"description" : @"Hosts the sandbox may reach over HTTPS (port 443). '*.example.com' matches subdomains." };
    NSDictionary *(^tool)(NSString *, NSString *, NSDictionary *, NSArray *) =
        ^(NSString *name, NSString *description, NSDictionary *props, NSArray *required) {
            return @{ @"name" : name, @"description" : description,
                      @"inputSchema" : @{ @"type" : @"object", @"properties" : props, @"required" : required } };
        };
    return @[
        tool(@"forkd_list", @"List sandboxes (with where each came from) and snapshots.", @{}, @[]),
        tool(@"forkd_init", @"Register a repository directory as a base that sandboxes can be created from.",
             @{ @"path" : @{ @"type" : @"string", @"description" : @"Absolute path to the repository" },
                @"name" : @{ @"type" : @"string", @"description" : @"Base name (defaults to the directory name)" } },
             @[ @"path" ]),
        tool(@"forkd_create", @"Create an isolated sandbox: an instant copy-on-write clone of a base or directory. Commands run in its own Linux VM with no network except allow_hosts.",
             @{ @"source" : @{ @"type" : @"string", @"description" : @"Base name, or absolute path to a directory" },
                @"name" : nameProp, @"allow_hosts" : hostsProp },
             @[ @"source" ]),
        tool(@"forkd_run", @"Run a shell command inside a sandbox's VM, in /workspace (the sandbox's copy of the repo). Each run gets a fresh VM; files in /workspace persist. Returns output and exit code.",
             @{ @"sandbox" : nameProp,
                @"command" : @{ @"type" : @"string", @"description" : @"Shell command, run with sh -c" },
                @"allow_hosts" : hostsProp,
                @"timeout_seconds" : @{ @"type" : @"integer", @"description" : @"Stop the command after this long (default 300, max 3600)" } },
             @[ @"sandbox", @"command" ]),
        tool(@"forkd_fork", @"Copy a sandbox (or a checkpoint) into N independent children named <sandbox>-1, -2, ... Use it to try several approaches in parallel.",
             @{ @"source" : @{ @"type" : @"string", @"description" : @"Sandbox or checkpoint name" },
                @"count" : @{ @"type" : @"integer", @"description" : @"Number of children (default 1, max 64)" } },
             @[ @"source" ]),
        tool(@"forkd_checkpoint", @"Freeze a sandbox's current state under a name, to fork from later.",
             @{ @"sandbox" : nameProp, @"name" : @{ @"type" : @"string", @"description" : @"Checkpoint name (auto if omitted)" } },
             @[ @"sandbox" ]),
        tool(@"forkd_diff", @"Show what a sandbox changed since it was created or forked, as a unified diff. Ignored files (.gitignore) are left out.",
             @{ @"sandbox" : nameProp }, @[ @"sandbox" ]),
        tool(@"forkd_merge", @"Apply a sandbox's changes to its parent: the original repo for a created sandbox, the parent sandbox for a fork. All or nothing; reports conflicts.",
             @{ @"sandbox" : nameProp, @"dry_run" : @{ @"type" : @"boolean", @"description" : @"Only check whether it would apply" } },
             @[ @"sandbox" ]),
        tool(@"forkd_rm", @"Delete sandboxes or checkpoints. Refuses while others depend on them unless force is true.",
             @{ @"names" : @{ @"type" : @"array", @"items" : @{ @"type" : @"string" } },
                @"force" : @{ @"type" : @"boolean" } },
             @[ @"names" ]),
        tool(@"forkd_read_file", @"Read a file from a sandbox's workspace (path relative to the workspace, max 1 MB).",
             @{ @"sandbox" : nameProp, @"path" : @{ @"type" : @"string" } }, @[ @"sandbox", @"path" ]),
        tool(@"forkd_write_file", @"Write a file into a sandbox's workspace (path relative to the workspace; the folder must exist).",
             @{ @"sandbox" : nameProp, @"path" : @{ @"type" : @"string" }, @"content" : @{ @"type" : @"string" } },
             @[ @"sandbox", @"path", @"content" ]),
    ];
}

static NSDictionary *callTool(NSString *name, NSDictionary *args) {
    BOOL (^nonZero)(int) = ^BOOL(int code) { return code != 0; };
    NSMutableArray *cli = [NSMutableArray array];
    if ([name isEqualToString:@"forkd_list"]) {
        return commandResult(runSelf(@[ @"list" ], 60), nonZero);
    }
    if ([name isEqualToString:@"forkd_init"]) {
        NSString *path = stringArg(args, @"path");
        if (![path hasPrefix:@"/"]) return toolResult(@"path must be absolute", YES);
        [cli addObjectsFromArray:@[ @"init", path ]];
        if (stringArg(args, @"name")) [cli addObjectsFromArray:@[ @"--name", stringArg(args, @"name") ]];
        return commandResult(runSelf(cli, 60), nonZero);
    }
    if ([name isEqualToString:@"forkd_create"]) {
        NSString *source = stringArg(args, @"source");
        if (!source || !([source hasPrefix:@"/"] || validName(source.UTF8String))) {
            return toolResult(@"source must be a base name or an absolute path", YES);
        }
        [cli addObjectsFromArray:@[ @"create", source ]];
        if (stringArg(args, @"name")) [cli addObjectsFromArray:@[ @"--name", stringArg(args, @"name") ]];
        if (!addAllowArgs(cli, args)) return toolResult(@"allow_hosts must be a list of strings", YES);
        return commandResult(runSelf(cli, 300), nonZero);
    }
    if ([name isEqualToString:@"forkd_run"]) {
        NSString *sandbox = stringArg(args, @"sandbox"), *command = stringArg(args, @"command");
        if (!sandbox || !command) return toolResult(@"sandbox and command are required strings", YES);
        int timeout = [args[@"timeout_seconds"] isKindOfClass:[NSNumber class]] ? [args[@"timeout_seconds"] intValue] : 300;
        timeout = MAX(1, MIN(timeout, 3600));
        [cli addObjectsFromArray:@[ @"run", sandbox ]];
        if (!addAllowArgs(cli, args)) return toolResult(@"allow_hosts must be a list of strings", YES);
        [cli addObjectsFromArray:@[ @"--", @"sh", @"-c", command ]];
        NSDictionary *r = runSelf(cli, timeout);
        if (!r) return toolResult(@"forkd: couldn't run the command", YES);
        NSDictionary *result = commandResult(r, ^BOOL(int code) { return NO; });
        NSString *text = [NSString stringWithFormat:@"exit code: %@\n%@", r[@"exit"], result[@"content"][0][@"text"]];
        return toolResult(text, [r[@"timedOut"] boolValue] || [r[@"exit"] intValue] == 255);
    }
    if ([name isEqualToString:@"forkd_fork"]) {
        NSString *source = stringArg(args, @"source");
        int count = [args[@"count"] isKindOfClass:[NSNumber class]] ? [args[@"count"] intValue] : 1;
        if (!source) return toolResult(@"source is required", YES);
        return commandResult(runSelf(@[ @"fork", source, @"-n", [NSString stringWithFormat:@"%d", count] ], 300), nonZero);
    }
    if ([name isEqualToString:@"forkd_checkpoint"]) {
        NSString *sandbox = stringArg(args, @"sandbox");
        if (!sandbox) return toolResult(@"sandbox is required", YES);
        [cli addObjectsFromArray:@[ @"checkpoint", sandbox ]];
        if (stringArg(args, @"name")) [cli addObjectsFromArray:@[ @"--name", stringArg(args, @"name") ]];
        return commandResult(runSelf(cli, 300), nonZero);
    }
    if ([name isEqualToString:@"forkd_diff"]) {
        NSString *sandbox = stringArg(args, @"sandbox");
        if (!sandbox) return toolResult(@"sandbox is required", YES);
        NSDictionary *r = runSelf(@[ @"diff", sandbox ], 300);
        if (r && [r[@"exit"] intValue] == 0) return toolResult(@"no changes", NO);
        return commandResult(r, ^BOOL(int code) { return code > 1; });
    }
    if ([name isEqualToString:@"forkd_merge"]) {
        NSString *sandbox = stringArg(args, @"sandbox");
        if (!sandbox) return toolResult(@"sandbox is required", YES);
        [cli addObjectsFromArray:@[ @"merge", sandbox ]];
        if ([args[@"dry_run"] boolValue]) [cli addObject:@"--dry-run"];
        return commandResult(runSelf(cli, 300), nonZero);
    }
    if ([name isEqualToString:@"forkd_rm"]) {
        id names = args[@"names"];
        if (![names isKindOfClass:[NSArray class]] || [names count] == 0) return toolResult(@"names must be a non-empty list", YES);
        [cli addObject:@"rm"];
        if ([args[@"force"] boolValue]) [cli addObject:@"--force"];
        for (id n in names) {
            if (![n isKindOfClass:[NSString class]] || !validName([n UTF8String])) {
                return toolResult([NSString stringWithFormat:@"invalid name: %@", n], YES);
            }
            [cli addObject:n];
        }
        return commandResult(runSelf(cli, 300), nonZero);
    }
    if ([name isEqualToString:@"forkd_read_file"]) return readWorkspaceFile(args);
    if ([name isEqualToString:@"forkd_write_file"]) return writeWorkspaceFile(args);
    return nil;
}

static void sendMessage(NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:NSJSONWritingWithoutEscapingSlashes error:nil];
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void sendError(id requestId, int code, NSString *message) {
    sendMessage(@{ @"jsonrpc" : @"2.0", @"id" : requestId ?: [NSNull null],
                   @"error" : @{ @"code" : @(code), @"message" : message } });
}

static int cmdMcp(void) {
    signal(SIGPIPE, SIG_IGN);
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    while ((n = getline(&line, &cap, stdin)) > 0) {
        @autoreleasepool {
            NSData *data = [NSData dataWithBytes:line length:(NSUInteger)n];
            id message = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![message isKindOfClass:[NSDictionary class]]) {
                if ([[decodeText(data) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] length]) {
                    sendError(nil, -32700, @"parse error");
                }
                continue;
            }
            id requestId = message[@"id"];
            NSString *method = [message[@"method"] isKindOfClass:[NSString class]] ? message[@"method"] : nil;
            NSDictionary *params = [message[@"params"] isKindOfClass:[NSDictionary class]] ? message[@"params"] : @{};
            if (!requestId) continue;
            if (!method) {
                sendError(requestId, -32600, @"invalid request");
            } else if ([method isEqualToString:@"initialize"]) {
                NSString *version = [params[@"protocolVersion"] isKindOfClass:[NSString class]] ? params[@"protocolVersion"] : @"2025-06-18";
                sendMessage(@{ @"jsonrpc" : @"2.0", @"id" : requestId, @"result" : @{
                    @"protocolVersion" : version,
                    @"capabilities" : @{ @"tools" : @{} },
                    @"serverInfo" : @{ @"name" : @"forkd", @"version" : @"0.1.0" },
                    @"instructions" : @"forkd gives you isolated Linux sandboxes, each with its own copy-on-write copy of a repo. "
                                      @"Typical flow: forkd_create (or forkd_fork to try several approaches), forkd_run commands, "
                                      @"forkd_diff to review, forkd_merge to apply the result, forkd_rm to clean up. Sandboxes have "
                                      @"no network except the hosts passed in allow_hosts.",
                } });
            } else if ([method isEqualToString:@"ping"]) {
                sendMessage(@{ @"jsonrpc" : @"2.0", @"id" : requestId, @"result" : @{} });
            } else if ([method isEqualToString:@"tools/list"]) {
                sendMessage(@{ @"jsonrpc" : @"2.0", @"id" : requestId, @"result" : @{ @"tools" : mcpTools() } });
            } else if ([method isEqualToString:@"tools/call"]) {
                NSString *tool = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
                NSDictionary *args = [params[@"arguments"] isKindOfClass:[NSDictionary class]] ? params[@"arguments"] : @{};
                NSDictionary *result = tool ? callTool(tool, args) : nil;
                if (result) {
                    sendMessage(@{ @"jsonrpc" : @"2.0", @"id" : requestId, @"result" : result });
                } else {
                    sendError(requestId, -32602, [NSString stringWithFormat:@"unknown tool: %@", tool ?: @"(none)"]);
                }
            } else {
                sendError(requestId, -32601, [NSString stringWithFormat:@"method not found: %@", method]);
            }
        }
    }
    free(line);
    return 0;
}

int main(int argc, char *argv[]) {
    // block that releases temporary objects when it ends
    // compiler automatically adds cleanup for memory in heap
    hostMarks[T_MAIN] = now();
    tracing = getenv("FORKD_TRACE") != NULL;
    @autoreleasepool {
        if (argc < 2) return usage();
        const char *command = argv[1];
        const char *changesStore[] = { "create", "fork", "checkpoint", "rm", "gc" };
        for (size_t i = 0; i < sizeof changesStore / sizeof changesStore[0]; i++) {
            if (strcmp(command, changesStore[i]) == 0) lockStore();
        }
        if (strcmp(command, "init") == 0) return cmdInit(argc - 1, argv + 1);
        if (strcmp(command, "create") == 0) return cmdCreate(argc - 1, argv + 1);
        if (strcmp(command, "checkpoint") == 0) return cmdCheckpoint(argc - 1, argv + 1);
        if (strcmp(command, "fork") == 0) return cmdFork(argc - 1, argv + 1);
        if (strcmp(command, "diff") == 0) return cmdDiff(argc - 1, argv + 1);
        if (strcmp(command, "merge") == 0) return cmdMerge(argc - 1, argv + 1);
        if (strcmp(command, "rm") == 0) return cmdRm(argc - 1, argv + 1);
        if (strcmp(command, "gc") == 0) return cmdGc(argc - 1, argv + 1);
        if (strcmp(command, "list") == 0) return cmdList();
        if (strcmp(command, "daemon") == 0) return cmdDaemon(argc - 1, argv + 1);
        if (strcmp(command, "mcp") == 0) return cmdMcp();
        if (strcmp(command, "run") == 0) return startSandbox(argc - 1, argv + 1, NO);
        if (strcmp(command, "shell") == 0) return startSandbox(argc - 1, argv + 1, YES);
        return usage();
    }
}
