#import <Foundation/Foundation.h> // gives the basics: strings, URLs, arrays, and NSLog
#import <Network/Network.h>
#import <Security/Security.h>
#import <Virtualization/Virtualization.h> // Apple's VM framework where every VZ... class lives
#include <arpa/inet.h>
#include <ctype.h>
#include <fcntl.h>
#include <fts.h>
#include <libproc.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <regex.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <sys/ioctl.h>
#include <sys/clonefile.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "proto.h"
#include "run.h"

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
static struct runRequest sandboxRun;
static NSString *forkdHome(void) {
    return @(forkdHomePath());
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

static int removeTree(NSString *path);
static int runIn(NSString *dir, char *argv[], char *envp[], BOOL quiet);

// The dependency folder that goes on a disk image instead of being cloned into each workspace.
static NSString *const depsFolder = @"node_modules";
static const char *const upperSize = "4G";

static NSString *depsDir(NSString *key) {
    return [[forkdHome() stringByAppendingPathComponent:@"deps"] stringByAppendingPathComponent:key];
}

static NSString *upperTemplate(void) {
    return [[forkdHome() stringByAppendingPathComponent:@"deps"] stringByAppendingPathComponent:@"upper.img"];
}

// Clones source's top-level entries into dir/workspace one at a time, leaving `skip` as an empty folder for the guest
// to mount the dependency image on. Without skip it's one clone of the whole folder.
static int cloneWorkspaceInto(NSString *source, NSString *dir, NSString *skip) {
    if (!skip) return cloneInto(source, dir);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *workspace = [dir stringByAppendingPathComponent:@"workspace"];
    struct stat st;
    NSError *error = nil;
    NSArray<NSString *> *entries = stat(source.UTF8String, &st) == 0 ? [fm contentsOfDirectoryAtPath:source error:&error] : nil;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if (!entries || mkdir(workspace.UTF8String, st.st_mode & 07777) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", source.UTF8String, strerror(errno));
        rmdir(dir.UTF8String);
        return -1;
    }
    for (NSString *entry in entries) {
        if ([entry isEqualToString:skip]) continue;
        NSString *from = [source stringByAppendingPathComponent:entry];
        if (clonefile(from.UTF8String, [workspace stringByAppendingPathComponent:entry].UTF8String, CLONE_NOFOLLOW) != 0) {
            fprintf(stderr, "forkd: cloning %s: %s\n", from.UTF8String, strerror(errno));
            removeTree(dir);
            return -1;
        }
    }
    mkdir([workspace stringByAppendingPathComponent:skip].UTF8String, 0755);
    return 0;
}

static NSString *guestDir(void);

// A base gets a dependency image when it has a package-lock.json. The image is installed from that lockfile inside a VM
// of this guest, so its native packages are built for the guest's libc, not copied from the Mac. The key hashes the
// lockfile and the guest root's key (guest/rootfs.key), so a new guest root never mounts an image built for another.
static NSString *dependencyKey(NSString *base) {
    NSData *lock = [NSData dataWithContentsOfFile:[base stringByAppendingPathComponent:@"package-lock.json"]];
    if (!lock) return nil;
    NSString *root = [NSString stringWithContentsOfFile:[guestDir() stringByAppendingPathComponent:@"rootfs.key"]
                                               encoding:NSUTF8StringEncoding error:nil] ?: @"no-rootfs-key";
    NSMutableData *both = [lock mutableCopy];
    [both appendData:[[@"\0" stringByAppendingString:root] dataUsingEncoding:NSUTF8StringEncoding]];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(both.bytes, (CC_LONG)both.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < 16; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// node_modules on the Mac holds native binaries for macOS, which the guest can't load, so a base that has one but no
// package-lock.json to install from is refused rather than copied.
static BOOL refuseUnlockedDependencies(NSString *base) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:[base stringByAppendingPathComponent:depsFolder]] ||
        [fm fileExistsAtPath:[base stringByAppendingPathComponent:@"package-lock.json"]]) return NO;
    BOOL other = [fm fileExistsAtPath:[base stringByAppendingPathComponent:@"yarn.lock"]] ||
                 [fm fileExistsAtPath:[base stringByAppendingPathComponent:@"pnpm-lock.yaml"]];
    fprintf(stderr, "forkd: %s has node_modules but no package-lock.json. forkd installs a sandbox's dependencies from "
                    "package-lock.json with npm ci, because node_modules from the Mac holds macOS builds of native packages%s. "
                    "Create one with: npm install --package-lock-only\n", base.UTF8String,
            other ? " (yarn.lock and pnpm-lock.yaml aren't supported)" : "");
    return YES;
}

static int askDaemon(const char *verb, const char *sandbox, char reply[16]);

extern char **environ;

#ifndef DEPS_BUILD_SECONDS
#define DEPS_BUILD_SECONDS 600
#endif

// Runs argv in its own process group with its output in log, and kills the whole group if it outlives timeout seconds.
// Returns its exit status, or -2 when it was killed.
static int runWithTimeout(char *argv[], NSString *log, int timeout) {
    int fd = open(log.UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, fd, STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, fd, STDERR_FILENO);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    // an agent may run for long: it must not hold a pipe that another thread is reading a git command's output from
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawnattr_setpgroup(&attr, 0);
    pid_t pid;
    int rc = posix_spawn(&pid, argv[0], &actions, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(fd);
    if (rc != 0) return -1;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    int status;
    while (waitpid(pid, &status, WNOHANG) == 0) {
        if (msSince(start) > timeout * 1000.0) {
            kill(-pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            return -2;
        }
        usleep(10000);
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static NSString *lastStep(NSString *log) {
    NSString *text = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil];
    NSString *step = @"before the VM ran anything";
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"deps-build: "]) step = [line substringFromIndex:12];
    }
    return step;
}

// Builds deps/<key>/node_modules.img (and deps/upper.img, the empty upper every sandbox starts from, if missing) once.
// A temporary sandbox gets the base without node_modules and may reach only the npm registry. In its VM an empty ext4
// image is loop-mounted on node_modules and npm ci installs into it from the lockfile; the images are renamed into
// place afterwards, so a half-built image never has the final name. Nothing writes to them after that: VMs get them
// through a read-only share.
static int ensureDependencyImage(NSString *base, NSString *key) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL needTemplate = ![fm fileExistsAtPath:upperTemplate()];
    if (isDirectory(depsDir(key).UTF8String) && !needTemplate) return 0;
    NSString *name = [NSString stringWithFormat:@"deps-build-%d", getpid()];
    NSString *box = sandboxDir(name), *workspace = [box stringByAppendingPathComponent:@"workspace"];
    NSString *out = [workspace stringByAppendingPathComponent:@".forkd-deps-out"];
    if (cloneWorkspaceInto(base, box, depsFolder) != 0) return -1;
    [fm createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    writeMeta(box, @"allow=registry.npmjs.org\ndisk=32\n"); // the image may reach 16 GB, with npm's cache beside it
    NSString *script = [NSString stringWithFormat:
        @"set -e; cd /workspace; echo 'deps-build: empty image' >&2; "
         "mke2fs -q -t ext4 -O ^has_journal -L forkd-deps .forkd-deps-out/node_modules.img 16G; "
         "%@"
         "mount -o loop .forkd-deps-out/node_modules.img %@; rmdir %@/lost+found; "
         "echo 'deps-build: npm ci' >&2; npm_config_cache=/workspace/.forkd-deps-out/npm-cache npm ci --no-audit --no-fund --loglevel=error; "
         "echo 'deps-build: unmount' >&2; umount %@; rm -rf .forkd-deps-out/npm-cache; sync; echo 'deps-build: done' >&2",
        needTemplate ? [NSString stringWithFormat:@"echo 'deps-build: mke2fs of the empty upper' >&2; "
                                                   "mke2fs -q -t ext4 -L forkd-upper .forkd-deps-out/upper.img %s; ", upperSize] : @"",
        depsFolder, depsFolder, depsFolder];    NSString *client = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"forkd"];
    char *argv[] = { (char *)client.UTF8String, "run", (char *)name.UTF8String, "--", "sh", "-c", (char *)script.UTF8String, NULL };
    NSString *log = [box stringByAppendingPathComponent:@"build.log"];
    int rc = runWithTimeout(argv, log, DEPS_BUILD_SECONDS);
    if (rc == -2) {
        fprintf(stderr, "forkd: building the dependency image for %s took over %d s and was stopped (last step: %s); "
                        "the next create builds it again\n", base.UTF8String, DEPS_BUILD_SECONDS, lastStep(log).UTF8String);
    } else if (rc != 0) {
        fprintf(stderr, "forkd: building the dependency image failed (last step: %s):\n%s", lastStep(log).UTF8String,
                [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "");
    }
    char reply[16];
    int sock = askDaemon("stop", name.UTF8String, reply);
    if (sock >= 0) close(sock);
    NSString *image = [out stringByAppendingPathComponent:@"node_modules.img"], *upper = [out stringByAppendingPathComponent:@"upper.img"];
    // npm ci ran packages' install scripts in that VM, which could write the output folder; its VM has stopped, so
    // what's there now stays: take the images only as regular files, so a planted link can't point forkd at a Mac file
    struct stat st;
    if (rc == 0 && (lstat(image.UTF8String, &st) != 0 || !S_ISREG(st.st_mode) ||
                    (needTemplate && (lstat(upper.UTF8String, &st) != 0 || !S_ISREG(st.st_mode))))) {
        fprintf(stderr, "forkd: the dependency image build left something other than a regular file; not using it\n");
        rc = -1;
    }
    if (rc == 0) {
        chmod(image.UTF8String, 0444);
        chmod(upper.UTF8String, 0444);
        [fm createDirectoryAtPath:upperTemplate().stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ((needTemplate && rename(upper.UTF8String, upperTemplate().UTF8String) != 0) ||
            (!isDirectory(depsDir(key).UTF8String) && rename(out.UTF8String, depsDir(key).UTF8String) != 0)) {
            fprintf(stderr, "forkd: moving the dependency image into place: %s\n", strerror(errno));
            rc = -1;
        }
    }
    removeTree(box);
    return rc == 0 ? 0 : -1;
}

// The uppers sit in a folder the guest can write, so one may have been replaced by a link or something else: clone it
// only as a regular file and never follow a link. A source with none (a create's snapshot, or a sandbox from before
// root images) gives the empty template.
static int cloneImage(NSString *fromDir, NSString *toDir, NSString *file, NSString *template) {
    NSString *source = [[fromDir stringByAppendingPathComponent:@"deps"] stringByAppendingPathComponent:file];
    struct stat st;
    if (lstat(source.UTF8String, &st) != 0) {
        source = template;
    } else if (!S_ISREG(st.st_mode)) {
        fprintf(stderr, "forkd: %s is not a regular file\n", source.UTF8String);
        return -1;
    }
    NSString *deps = [toDir stringByAppendingPathComponent:@"deps"];
    mkdir(deps.UTF8String, 0755);
    if (clonefile(source.UTF8String, [deps stringByAppendingPathComponent:file].UTF8String, CLONE_NOFOLLOW) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", source.UTF8String, strerror(errno));
        return -1;
    }
    chmod([deps stringByAppendingPathComponent:file].UTF8String, 0644);
    return 0;
}

static NSString *guestDir(void) {
    char real[PATH_MAX];
    if (!realpath(NSBundle.mainBundle.executablePath.UTF8String, real)) return @"guest";
    return [[@(real) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"guest"];
}

// node_modules' upper, for a sandbox with a dependency image, and the root's upper, for every sandbox
static int cloneUppers(NSString *fromDir, NSString *toDir, BOOL deps) {
    if (deps && cloneImage(fromDir, toDir, @"upper.img", upperTemplate()) != 0) return -1;
    return cloneImage(fromDir, toDir, @"root-upper.img", [guestDir() stringByAppendingPathComponent:@"root-upper.img"]);
}

static int addAllowHost(NSMutableArray<NSString *> *allow, const char *host) {
    NSString *pattern = @(host).lowercaseString;
    if (!allow || !validHostPattern(pattern.UTF8String)) {
        fprintf(stderr, "forkd: invalid host to allow '%s'\n", host);
        return -1;
    }
    if (![allow containsObject:pattern]) [allow addObject:pattern];
    return 0;
}

static int parseTargetAndName(int argc, char *argv[], const char **target, const char **name,
                              NSMutableArray<NSString *> *allow, const char **image, const char **cpus, const char **memory,
                              const char **disk, BOOL *keepVM, NSMutableArray<NSString *> *secrets) {
    *target = NULL;
    *name = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
            *name = argv[++i];
        } else if (image && strcmp(argv[i], "--image") == 0 && i + 1 < argc) {
            *image = argv[++i];
        } else if (keepVM && strcmp(argv[i], "--keep-vm") == 0) {
            *keepVM = YES;
        } else if (cpus && strcmp(argv[i], "--cpus") == 0 && i + 1 < argc) {
            *cpus = argv[++i];
        } else if (memory && strcmp(argv[i], "--memory") == 0 && i + 1 < argc) {
            *memory = argv[++i];
        } else if (disk && strcmp(argv[i], "--disk") == 0 && i + 1 < argc) {
            *disk = argv[++i];
        } else if (secrets && strcmp(argv[i], "--secret") == 0 && i + 1 < argc) {
            [secrets addObject:@(argv[++i])];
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
    if (parseTargetAndName(argc, argv, &repo, &name, nil, nil, nil, nil, nil, nil, nil) != 0) return usage();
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

static int removeTree(NSString *path);
static BOOL initRepo(NSString *gitDir);
static NSString *gitTree(NSString *gitDir, NSString *workTree, NSString *index);
static NSArray<NSString *> *listNames(NSString *subdir);

// FORKD_TRACE: steps of a store command or a grade, printed on stderr as one line for bench/run.py --create and
// bench/env_throughput.py
static NSMutableString *traceMarks;
static void mark(const char *step) {
    if (!traceMarks) return;
    @synchronized (traceMarks) { // race and tree grade on several threads
        [traceMarks appendFormat:@" %s=%llu", step, now()];
    }
}
static void printMarks(void) {
    if (traceMarks) fprintf(stderr, "forkd trace: main=%llu%s\n", hostMarks[T_MAIN], traceMarks.UTF8String);
}
static int runIn(NSString *dir, char *argv[], char *envp[], BOOL quiet);
static NSString *daemonLine(NSString *request);
static NSString *defaultSecretHost(NSString *name);
static NSString *newSecretId(void);
static BOOL validEnvName(NSString *name);
static BOOL validSecretHost(NSString *host);
static NSString *printable(NSString *text);
static int wholeNumber(const char *s);
static NSMutableArray<NSString *> *metaWithout(NSString *dir, NSArray<NSString *> *keys);

// --secret NAME[=host]: the value comes from this process's environment and goes to the daemon only
static int parseSecretSpecs(NSArray<NSString *> *specs, NSMutableArray<NSString *> *secretMeta, NSMutableArray<NSString *> *secretEntries) {
    for (NSString *spec in specs) {
        NSRange eq = [spec rangeOfString:@"="];
        NSString *secretName = eq.location == NSNotFound ? spec : [spec substringToIndex:eq.location];
        NSString *host = eq.location == NSNotFound ? defaultSecretHost(secretName) : [spec substringFromIndex:eq.location + 1].lowercaseString;
        const char *value = validEnvName(secretName) ? getenv(secretName.UTF8String) : NULL;
        if (!validEnvName(secretName) || !host || !validSecretHost(host)) {
            fprintf(stderr, "forkd: invalid --secret '%s' (want NAME or NAME=host; only ANTHROPIC_API_KEY and OPENAI_API_KEY have a default host)\n", spec.UTF8String);
            return 2;
        }
        if (!value || !*value) {
            fprintf(stderr, "forkd: --secret %s: %s is not set in this environment\n", secretName.UTF8String, secretName.UTF8String);
            return 2;
        }
        char *hex = hexEncode(value, strlen(value));
        [secretEntries addObject:[NSString stringWithFormat:@"%@:%@:%s", secretName, host, hex]];
        memset(hex, 0, strlen(hex));
        free(hex);
        [secretMeta addObject:[NSString stringWithFormat:@"%@@%@", secretName, host]];
    }
    return 0;
}

static BOOL daemonReachableForSecrets(void) {
    int probe = daemonConnect();
    if (probe < 0) {
        fprintf(stderr, "forkd: --secret needs the daemon (forkd daemon): it holds the values so no sandbox file ever does\n");
        return NO;
    }
    close(probe);
    return YES;
}

static NSString *newSnapshotName(NSString *sandbox) {
    for (int k = 0;; k++) {
        NSString *name = [NSString stringWithFormat:@"%@.%d", sandbox, k];
        if (![NSFileManager.defaultManager fileExistsAtPath:snapshotDir(name)]) return name;
    }
}

// Clones base into dir/workspace and returns the snapshot it started from. diff and merge only read files git doesn't
// ignore, so an earlier snapshot of the same base whose tree matches serves every later create. The tree is taken after
// the clone, from the base: a snapshot's base.index is git's stat cache for the base folder, so this re-reads only files
// whose size or times changed. With no match, the new snapshot is a clone of the workspace itself.
static NSString *baseSnapshot(NSString *base, NSString *sandbox, NSString *dir, NSString *depsKey, BOOL *made) {
    NSString *skip = depsKey ? depsFolder : nil;
    NSString *depsLine = depsKey ? [NSString stringWithFormat:@"deps=%@\n", depsKey] : @"";
    NSFileManager *fm = NSFileManager.defaultManager;
    *made = NO;
    if (cloneWorkspaceInto(base, dir, skip) != 0) return nil;
    mark("clone");

    // only the trees and the blobs of changed files land here; gc deletes it, and the next create starts it again
    NSString *gitDir = [forkdHome() stringByAppendingPathComponent:@"git"];
    NSString *index = [forkdHome() stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp/create-%d.index", getpid()]];
    [fm createDirectoryAtPath:index.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL haveGit = isDirectory(gitDir.UTF8String) || initRepo(gitDir);

    NSString *newestIndex = nil;
    NSDate *newest = nil;
    NSMutableDictionary<NSString *, NSString *> *byTree = [NSMutableDictionary dictionary];
    for (NSString *name in listNames(@"snapshots")) {
        NSString *tree = readMeta(snapshotDir(name), @"tree");
        if (!tree || ![readMeta(snapshotDir(name), @"base") isEqualToString:base]) continue;
        byTree[tree] = name;
        NSString *candidate = [snapshotDir(name) stringByAppendingPathComponent:@"base.index"];
        NSDate *date = [fm attributesOfItemAtPath:candidate error:nil].fileModificationDate;
        if (date && (!newest || [date compare:newest] == NSOrderedDescending)) {
            newest = date;
            newestIndex = candidate;
        }
    }
    if (newestIndex) [fm copyItemAtPath:newestIndex toPath:index error:nil];
    mark("findsnapshot");
    NSString *tree = haveGit ? gitTree(gitDir, base, index) : nil;
    NSString *snapshot = tree ? byTree[tree] : nil;

    if (!snapshot) {
        snapshot = newSnapshotName(sandbox);
        if (cloneInto([dir stringByAppendingPathComponent:@"workspace"], snapshotDir(snapshot)) != 0) {
            removeTree(dir);
            unlink(index.UTF8String);
            return nil;
        }
        mark("clonesnapshot");
        *made = YES;
        writeMeta(snapshotDir(snapshot), [NSString stringWithFormat:@"source=%@\n%@%@", sandbox, depsLine,
                                          tree ? [NSString stringWithFormat:@"base=%@\ntree=%@\n", base, tree] : @""]);
    }
    if (tree) rename(index.UTF8String, [snapshotDir(snapshot) stringByAppendingPathComponent:@"base.index"].UTF8String);
    unlink(index.UTF8String);
    mark("saveindex");
    return snapshot;
}

static int cmdCreate(int argc, char *argv[]) {
    const char *source, *name, *image = NULL, *cpusArg = NULL, *memoryArg = NULL, *diskArg = "10";
    BOOL keepVM = NO;
    NSMutableArray<NSString *> *allow = [NSMutableArray array], *secretSpecs = [NSMutableArray array];
    if (parseTargetAndName(argc, argv, &source, &name, allow, &image, &cpusArg, &memoryArg, &diskArg, &keepVM, secretSpecs) != 0) return usage();
    long cpus = cpusArg ? strtol(cpusArg, NULL, 10) : 0, memory = memoryArg ? strtol(memoryArg, NULL, 10) : 0;
    if ((cpusArg && (cpus < (long)VZVirtualMachineConfiguration.minimumAllowedCPUCount || cpus > (long)VZVirtualMachineConfiguration.maximumAllowedCPUCount)) ||
        (memoryArg && (memory < (long)(VZVirtualMachineConfiguration.minimumAllowedMemorySize >> 20) || memory > (long)(VZVirtualMachineConfiguration.maximumAllowedMemorySize >> 20)))) {
        fprintf(stderr, "forkd: --cpus must be %lu to %lu and --memory %llu to %llu (MB) on this Mac\n",
                (unsigned long)VZVirtualMachineConfiguration.minimumAllowedCPUCount, (unsigned long)VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                VZVirtualMachineConfiguration.minimumAllowedMemorySize >> 20, VZVirtualMachineConfiguration.maximumAllowedMemorySize >> 20);
        return 2;
    }

    int disk = wholeNumber(diskArg);
    if (!disk) {
        fprintf(stderr, "forkd: --disk must be a whole number of GB, 1 or more\n");
        return 2;
    }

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
    char imageReal[PATH_MAX];
    struct stat imageStat;
    if (image && (!realpath(image, imageReal) || stat(imageReal, &imageStat) != 0 || !S_ISREG(imageStat.st_mode))) {
        fprintf(stderr, "forkd: --image %s is not a regular file\n", image);
        return 2;
    }
    NSString *dir = sandboxDir(sandbox);
    if ([NSFileManager.defaultManager fileExistsAtPath:dir]) {
        fprintf(stderr, "forkd: sandbox '%s' already exists\n", sandbox.UTF8String);
        return 1;
    }
    NSMutableArray<NSString *> *secretMeta = [NSMutableArray array], *secretEntries = [NSMutableArray array];
    if (parseSecretSpecs(secretSpecs, secretMeta, secretEntries) != 0) return 2;
    if (secretSpecs.count && !daemonReachableForSecrets()) return 1;

    NSString *secretId = secretEntries.count ? newSecretId() : nil;

    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    BOOL madeSnapshot;
    mark("setup");
    // a sandbox with its own root disk boots its own image, so it keeps a plain copy of its dependencies
    if (!image && refuseUnlockedDependencies(@(real))) return 2;
    NSString *depsKey = image ? nil : dependencyKey(@(real));
    if (depsKey && ensureDependencyImage(@(real), depsKey) != 0) return 1;
    mark("depsimage");
    NSString *snapshot = baseSnapshot(@(real), sandbox, dir, depsKey, &madeSnapshot);
    if (!snapshot) return 1;
    if (cloneUppers(snapshotDir(snapshot), dir, depsKey != nil) != 0) {
        removeTree(dir);
        if (madeSnapshot) removeTree(snapshotDir(snapshot));
        return 1;
    }
    if (image && clonefile(imageReal, [dir stringByAppendingPathComponent:@"root.img"].UTF8String, 0) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", imageReal, strerror(errno));
        removeTree(dir);
        return 1;
    }
    writeMeta(dir, [NSString stringWithFormat:@"base=%@\nsnapshot=%@\ndisk=%d\n%@%@%@%@%@%@%@", @(real), snapshot, disk,
                    depsKey ? [NSString stringWithFormat:@"deps=%@\n", depsKey] : @"",
                    allow.count ? [NSString stringWithFormat:@"allow=%@\n", [allow componentsJoinedByString:@","]] : @"",
                    image ? [NSString stringWithFormat:@"image=%@\n", @(imageReal)] : @"",
                    cpusArg ? [NSString stringWithFormat:@"cpus=%ld\n", cpus] : @"",
                    memoryArg ? [NSString stringWithFormat:@"memory=%ld\n", memory] : @"",
                    keepVM ? @"keep=1\n" : @"",
                    secretMeta.count ? [NSString stringWithFormat:@"secrets=%@\nsecretid=%@\n", [secretMeta componentsJoinedByString:@","], secretId] : @""]);
    if (secretEntries.count) {
        NSString *reply = daemonLine([NSString stringWithFormat:@"secret %@\t%@\t%@", sandbox, secretId, [secretEntries componentsJoinedByString:@","]]);
        if (![reply isEqualToString:@"ok"]) {
            fprintf(stderr, "forkd: registering the secrets failed: %s\n",
                    reply.length ? [reply stringByReplacingOccurrencesOfString:@"error\t" withString:@""].UTF8String : "no reply from the daemon");
            removeTree(dir);
            if (madeSnapshot) removeTree(snapshotDir(snapshot));
            return 1;
        }
    }
    mark("meta");
    printMarks();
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

// Moves dir to tmp/rm-<pid> and deletes it from a detached sh, so rm returns before the filesystem finishes
// freeing a fragmented clone. The pid is the sh's own: gc skips tmp entries whose pid is alive, so it never
// deletes under a running sh, and finishes the delete if the sh died (crash, reboot) first.
// The sh waits on its stdin for the new path, which the parent sends after the rename; an empty stdin means
// the rename failed and it exits. Returns -1, with dir untouched, if the move or the spawn failed.
extern char **environ;
static int removeTreeLater(NSString *dir) {
    NSString *tmp = [forkdHome() stringByAppendingPathComponent:@"tmp"];
    [NSFileManager.defaultManager createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
    int gate[2];
    if (pipe(gate) != 0) return -1;
    fcntl(gate[1], F_SETFD, FD_CLOEXEC);
    int devnull = open("/dev/null", O_RDWR | O_CLOEXEC);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, gate[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, devnull, STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, devnull, STDERR_FILENO);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
    // Only a whole line naming a tmp/rm-<digits> entry is deleted, so a short write can never aim rm at a parent.
    char *argv[] = { "sh", "-c",
                     "read -r d || exit 0; case \"$d\" in */tmp/rm-*[!0-9]*|*/tmp/rm-) exit 0;; */tmp/rm-*) ;; *) exit 0;; esac; "
                     "find \"$d\" -type d -exec chmod u+w {} +; rm -rf \"$d\"", NULL };
    pid_t pid;
    int rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(gate[0]);
    if (devnull >= 0) close(devnull);
    int moved = -1;
    if (rc == 0) {
        NSString *dest = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"rm-%d", pid]];
        moved = rename(dir.UTF8String, dest.UTF8String);
        if (moved == 0) {
            const char *line = [dest stringByAppendingString:@"\n"].UTF8String;
            (void)write(gate[1], line, strlen(line));
        }
    }
    close(gate[1]);
    return moved;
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

static int askDaemon(const char *verb, const char *sandbox, char reply[16]) {
    int sock = daemonConnect();
    if (sock < 0) return -1;
    char request[PATH_MAX + 16];
    int len = snprintf(request, sizeof request, "%s %s/sandboxes/%s/workspace\n", verb, forkdHomePath(), sandbox);
    ssize_t n = write_all(sock, request, (size_t)len) == 0 ? read(sock, reply, 15) : -1;
    reply[n > 0 ? n : 0] = '\0';
    if (n <= 0) {
        close(sock);
        return -1;
    }
    return sock;
}

static int lockAndPause(const char *sandbox, const char *command) {
    int fd = lockSandbox(sandbox, command);
    if (fd < 0) return -1;
    char reply[16];
    int sock = askDaemon("pause", sandbox, reply);
    if (sock < 0 || strcmp(reply, "ok") == 0) return fd;
    close(sock);
    if (strcmp(reply, "none") != 0) {
        fprintf(stderr, "forkd: couldn't pause %s's VM; files its background processes are writing may be half-written\n", sandbox);
    }
    return fd;
}

static const int defaultCPUs = 2, defaultMemoryMB = 1024;

static int metaInt(NSString *dir, NSString *key, int fallback) {
    NSString *value = readMeta(dir, key);
    return value ? value.intValue : fallback;
}

// pool VMs are 1 CPU / 512 MB with the Alpine disk, so anything else needs a VM of its own
static BOOL hasOwnVM(NSString *dir) {
    return access([dir stringByAppendingPathComponent:@"root.img"].UTF8String, F_OK) == 0 ||
           metaInt(dir, @"cpus", defaultCPUs) != defaultCPUs || metaInt(dir, @"memory", defaultMemoryMB) != defaultMemoryMB;
}

// the keys that make a sandbox's VM what it is; they ride along into snapshots and forks
static NSString *vmMeta(NSString *dir) {
    NSMutableString *lines = [NSMutableString string];
    for (NSString *key in @[@"allow", @"cpus", @"memory", @"disk", @"keep", @"secrets", @"deps"]) {
        NSString *value = readMeta(dir, key);
        if (value) [lines appendFormat:@"%@=%@\n", key, value];
    }
    return lines;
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
    NSString *rootImg = [sandboxDir(sandbox) stringByAppendingPathComponent:@"root.img"];
    if (access(rootImg.UTF8String, F_OK) == 0 && clonefile(rootImg.UTF8String, [dir stringByAppendingPathComponent:@"root.img"].UTF8String, 0) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", rootImg.UTF8String, strerror(errno));
        removeTree(dir);
        return nil;
    }
    if (cloneUppers(sandboxDir(sandbox), dir, readMeta(sandboxDir(sandbox), @"deps") != nil) != 0) {
        removeTree(dir);
        return nil;
    }
    // which registration this snapshot's secrets came from: a later sandbox of the same name has a different id
    NSString *sourceId = readMeta(sandboxDir(sandbox), @"secretid");
    writeMeta(dir, [NSString stringWithFormat:@"source=%@\n%@%@%@", sandbox, keep ? @"checkpoint=1\n" : @"", vmMeta(sandboxDir(sandbox)),
                    sourceId ? [NSString stringWithFormat:@"sourcesecretid=%@\n", sourceId] : @""]);
    return name;
}

static int cmdCheckpoint(int argc, char *argv[]) {
    const char *sandbox, *name;
    if (parseTargetAndName(argc, argv, &sandbox, &name, nil, nil, nil, nil, nil, nil, nil) != 0 || !validName(sandbox)) return usage();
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
    if (lockAndPause(sandbox, "checkpoint") < 0) return 1;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    NSString *snapshot = makeSnapshot(@(sandbox), name ? @(name) : nil, YES);
    if (!snapshot) return 1;
    printf("%s\n", snapshot.UTF8String);
    fprintf(stderr, "checkpointed %s as %s (took %.0f ms)\n", sandbox, snapshot.UTF8String, msSince(start));
    return 0;
}

// A new sandbox's files as from has them, a snapshot's or a sandbox's folder (the layout is the same): the workspace
// and the disk images. Its meta is the caller's to write.
static int cloneSnapshot(NSString *from, NSString *dir) {
    if (cloneInto([from stringByAppendingPathComponent:@"workspace"], dir) != 0) return -1;
    NSString *root = [from stringByAppendingPathComponent:@"root.img"];
    if (access(root.UTF8String, F_OK) == 0 && clonefile(root.UTF8String, [dir stringByAppendingPathComponent:@"root.img"].UTF8String, 0) != 0) {
        fprintf(stderr, "forkd: cloning %s: %s\n", root.UTF8String, strerror(errno));
        removeTree(dir);
        return -1;
    }
    if (cloneUppers(from, dir, readMeta(from, @"deps") != nil) != 0) {
        removeTree(dir);
        return -1;
    }
    return 0;
}

static int cmdFork(int argc, char *argv[]) {
    const char *parent = NULL;
    int count = 1;
    BOOL sameStart = NO;
    NSMutableArray<NSString *> *secretSpecs = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) {
            count = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--same-start") == 0) {
            sameStart = YES;
        } else if (strcmp(argv[i], "--secret") == 0 && i + 1 < argc) {
            [secretSpecs addObject:@(argv[++i])];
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
    // --secret on a fork registers fresh secrets for each child from this environment instead of inheriting the source's
    NSMutableArray<NSString *> *secretMeta = [NSMutableArray array], *secretEntries = [NSMutableArray array];
    if (parseSecretSpecs(secretSpecs, secretMeta, secretEntries) != 0) return 2;
    if (secretSpecs.count && !daemonReachableForSecrets()) return 1;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *snapshot;
    BOOL madeSnapshot = NO;
    if (isDirectory([sandboxDir(@(source)) stringByAppendingPathComponent:@"workspace"].UTF8String)) {
        if (lockAndPause(source, "fork") < 0) return 1;
        snapshot = makeSnapshot(@(source), nil, NO);
        if (!snapshot) return 1;
        madeSnapshot = YES;
    } else if (sameStart) {
        fprintf(stderr, "forkd: --same-start needs a sandbox, and there is none named '%s'\n", source);
        return 2;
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

    // Where the children's diffs start and merge to. Normally that is the source as it is now. With --same-start it is what
    // the source itself has, so a child is graded on everything since then: were the source's own changes part of the
    // start, a test it rewrote before the fork would be the one put back.
    NSMutableString *origin = [NSMutableString string];
    if (sameStart) {
        for (NSString *key in @[ @"base", @"parent", @"snapshot" ]) {
            NSString *value = readMeta(sandboxDir(@(source)), key);
            if (value) [origin appendFormat:@"%@=%@\n", key, value];
        }
    } else {
        [origin appendFormat:@"parent=%s\nsnapshot=%@\n", parent, snapshot];
    }

    int next = 1;
    __block int made = 0;
    // a fork of a live sandbox takes a snapshot first; when no child comes out of it, nothing refers to it
    int (^fail)(void) = ^int{
        if (madeSnapshot && made == 0) removeTree(snapshotDir(snapshot));
        return 1;
    };
    for (; made < count; made++) {
        NSString *child;
        do {
            child = [NSString stringWithFormat:@"%s-%d", parent, next++];
        } while ([fm fileExistsAtPath:sandboxDir(child)]);
        NSString *childDir = sandboxDir(child);
        if (cloneSnapshot(snapshotDir(snapshot), childDir) != 0) return fail();
        NSString *vm = vmMeta(snapshotDir(snapshot));
        if (![vm containsString:@"allow="]) {
            NSString *inherited = readMeta(sandboxDir(@(parent)), @"allow");
            if (inherited) vm = [vm stringByAppendingFormat:@"allow=%@\n", inherited];
        }
        NSString *childSecretId;
        if (secretEntries.count) {
            NSMutableArray<NSString *> *kept = [NSMutableArray array];
            for (NSString *line in [vm componentsSeparatedByString:@"\n"]) {
                if (line.length && ![line hasPrefix:@"secrets="]) [kept addObject:line];
            }
            [kept addObject:[NSString stringWithFormat:@"secrets=%@", [secretMeta componentsJoinedByString:@","]]];
            vm = [[kept componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
            childSecretId = newSecretId();
        } else {
            childSecretId = [vm containsString:@"secrets="] ? newSecretId() : nil;
        }
        writeMeta(childDir, [NSString stringWithFormat:@"%@%@%@", origin, vm,
                             childSecretId ? [NSString stringWithFormat:@"secretid=%@\n", childSecretId] : @""]);
        if (secretEntries.count) {
            NSString *reply = daemonLine([NSString stringWithFormat:@"secret %@\t%@\t%@", child, childSecretId, [secretEntries componentsJoinedByString:@","]]);
            if (![reply isEqualToString:@"ok"]) {
                fprintf(stderr, "forkd: registering the secrets for %s failed: %s\n", child.UTF8String,
                        reply.length ? [reply stringByReplacingOccurrencesOfString:@"error\t" withString:@""].UTF8String : "no reply from the daemon");
                removeTree(childDir);
                return fail();
            }
        } else if (childSecretId) {
            NSString *reply = daemonLine([NSString stringWithFormat:@"secretfork %s\t%@\t%@\t%@", parent, child, childSecretId,
                                                               readMeta(snapshotDir(snapshot), @"sourcesecretid") ?: @""]);
            if (![reply isEqualToString:@"ok"]) {
                fprintf(stderr, "forkd: %s has secrets but the daemon doesn't hold %s's; runs in %s are refused until you create it again with --secret (or fork with --secret)\n",
                        child.UTF8String, parent, child.UTF8String);
            }
        }
        printf("%s\n", child.UTF8String);
    }
    fprintf(stderr, "forked %s into %d (snapshot %s, took %.0f ms)\n", source, count, snapshot.UTF8String, msSince(start));
    if (sameStart) removeTree(snapshotDir(snapshot)); // no child refers to it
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
    posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
    if (stdoutFd >= 0) posix_spawn_file_actions_adddup2(&actions, stdoutFd, STDOUT_FILENO);
    else posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO);
    if (stderrFd >= 0) posix_spawn_file_actions_adddup2(&actions, stderrFd, STDERR_FILENO);
    else posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
    // race runs git on several threads: a pipe one thread has open must not reach another's child
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    int rc = posix_spawnp(pid, argv[0], &actions, &attr, argv, envp ? envp : environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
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

// stdout of argv, trimmed; nil when it can't run, or when it exits non-zero and status is NULL (else status gets the exit)
static NSString *runCapture(NSString *dir, char *argv[], char *envp[], int *status) {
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
    int exit = waitFor(pid);
    if (status) *status = exit;
    else if (exit != 0) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// The environment for git over a workspace: without the user's git settings, which could make git miss changes
// (core.checkStat), carry files over altered (filters, autocrlf) or run files a VM wrote (core.hooksPath).
static char **quietGitEnv(NSDictionary<NSString *, NSString *> *vars, NSUInteger *count) {
    NSMutableDictionary *all = [vars mutableCopy];
    all[@"GIT_CONFIG_GLOBAL"] = @"/dev/null";
    all[@"GIT_CONFIG_NOSYSTEM"] = @"1";
    all[@"GIT_LITERAL_PATHSPECS"] = @"1";
    *count = all.count;
    char **envp = envWith(all), **keep = envp + all.count;
    for (char **e = keep; *e; e++) {
        if (strncmp(*e, "GIT_", 4) != 0) *keep++ = *e;
    }
    *keep = NULL;
    return envp;
}

// without the user's template, whose hooks and ignore rules would come with it
static BOOL initRepo(NSString *gitDir) {
    NSUInteger vars;
    char **envp = quietGitEnv(@{}, &vars);
    char *init[] = { "git", "init", "-q", "--bare", "--template=", (char *)gitDir.UTF8String, NULL };
    BOOL ok = runIn(forkdHome(), init, envp, YES) == 0;
    freeEnv(envp, vars);
    return ok;
}

// Runs git with args in workTree, whose files a VM may have written, and returns its exit status. macOS's own sandbox
// holds it, so whatever those files get git to do, it can't start another program, write outside forkd's folders (and
// workTree, for apply), use the network, or read a device such as /dev/zero into memory. Output goes to *text when text
// isn't NULL, else to log, or nowhere when that is -1.
static int confinedGit(NSString *workTree, BOOL writes, NSArray<NSString *> *args, char *envp[], int log, NSString **text) {
    static NSString *program;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char *get[] = { "git", "--exec-path", NULL };
        char real[PATH_MAX];
        NSString *found = [runCapture(@"/", get, NULL, NULL) stringByAppendingPathComponent:@"git"];
        if (found && realpath(found.UTF8String, real)) program = @(real);
    });
    char home[PATH_MAX], tree[PATH_MAX];
    if (!program || !realpath(forkdHomePath(), home) || !realpath(workTree.UTF8String, tree)) return -1;
    NSString *profile = @"(version 1)(allow default)(deny network*)"
                         "(deny process-exec*)(allow process-exec* (literal (param \"GIT\")))"
                         "(deny file-read* (subpath \"/dev\"))(allow file-read* (literal \"/dev/null\"))"
                         "(deny file-write*)(allow file-write* (literal \"/dev/null\") (subpath (param \"TMP\")) (subpath (param \"STORE\")))";
    if (writes) profile = [profile stringByAppendingString:@"(allow file-write* (subpath (param \"TREE\")))"];
    NSArray<NSString *> *all = [@[ @"/usr/bin/sandbox-exec", @"-D", [@"GIT=" stringByAppendingString:program],
                                   @"-D", [NSString stringWithFormat:@"TMP=%@/tmp", @(home)], @"-D", [NSString stringWithFormat:@"STORE=%@/git", @(home)],
                                   @"-D", [@"TREE=" stringByAppendingString:@(tree)], @"-p", profile,
                                   program ] arrayByAddingObjectsFromArray:args];
    char **argv = calloc(all.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < all.count; i++) argv[i] = (char *)all[i].UTF8String;
    int rc = -1;
    pid_t pid;
    if (text) *text = runCapture(workTree, argv, envp, &rc);
    else if (log < 0) rc = runIn(workTree, argv, envp, YES);
    else if (spawnIn(workTree, argv, envp, log, log, &pid) == 0) rc = waitFor(pid);
    free(argv);
    return rc;
}

// the one user setting that has to count: files their global ignore file names never reach a diff or a merge. nil when
// there's none; git's own default place for the file counts either way.
static NSString *userExcludes(void) {
    static NSString *setting;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char *get[] = { "git", "config", "--type=path", "--get", "core.excludesFile", NULL };
        NSString *file = runCapture(@"/", get, NULL, NULL);
        if (file.length) setting = [@"core.excludesFile=" stringByAppendingString:file];
    });
    return setting;
}

// The tree of workTree's files, by way of index. Nested repositories index already has are taken out of it first: for
// one that is tracked, git add runs git status inside it, under a config a VM could write. They are then recorded again
// without a look inside, ignored since or not.
static NSString *gitTree(NSString *gitDir, NSString *workTree, NSString *index) {
    NSUInteger vars;
    char **envp = quietGitEnv(@{ @"GIT_DIR" : gitDir, @"GIT_WORK_TREE" : workTree, @"GIT_INDEX_FILE" : index }, &vars);
    NSMutableArray<NSString *> *nested = [NSMutableArray array];
    BOOL ok = YES;
    if (access(index.UTF8String, F_OK) == 0) {
        NSString *entries; // "<mode> <hash> <stage>\t<path>", NUL-separated
        ok = confinedGit(workTree, NO, @[ @"ls-files", @"-s", @"-z" ], envp, -1, &entries) == 0 && entries;
        for (NSString *entry in [entries componentsSeparatedByString:@"\0"]) {
            // literally: by default a tab before a combining accent isn't found
            NSRange tab = [entry rangeOfString:@"\t" options:NSLiteralSearch];
            if (!ok || ![entry hasPrefix:@"160000 "]) continue;
            NSString *path = [entry substringFromIndex:NSMaxRange(tab)];
            ok = confinedGit(workTree, NO, @[ @"update-index", @"--force-remove", @"--", path ], envp, -1, NULL) == 0;
            [nested addObject:path];
        }
    }
    NSString *excludes = userExcludes();
    ok = ok && confinedGit(workTree, NO, [excludes ? @[ @"-c", excludes ] : @[] arrayByAddingObjectsFromArray:@[ @"add", @"-A" ]], envp, -1, NULL) == 0;
    for (NSString *path in nested) {
        struct stat st;
        NSString *repo = [[workTree stringByAppendingPathComponent:path] stringByAppendingPathComponent:@".git"];
        if (ok && lstat(repo.UTF8String, &st) == 0) ok = confinedGit(workTree, NO, @[ @"add", @"-f", @"--", path ], envp, -1, NULL) == 0;
    }
    mark("add");
    NSString *tree = nil;
    if (ok && confinedGit(workTree, NO, @[ @"write-tree", @"--missing-ok" ], envp, -1, &tree) != 0) tree = nil;
    mark("writetree");
    freeEnv(envp, vars);
    if (!tree) fprintf(stderr, "forkd: git couldn't read %s\n", workTree.UTF8String);
    return tree;
}

// The tree of a folder that started as the one indexed in originalIndex. Starting from that index keeps a file tracked
// when an ignore rule added since covers it, as in any repository; from an empty one it would look deleted.
static NSString *gitTreeSince(NSString *gitDir, NSString *originalIndex, NSString *workTree, NSString *index) {
    [NSFileManager.defaultManager removeItemAtPath:index error:nil];
    [NSFileManager.defaultManager copyItemAtPath:originalIndex toPath:index error:nil];
    return gitTree(gitDir, workTree, index);
}

// Whether git can read all of a folder a VM wrote. git add leaves out what's under a folder it can't list or a path too
// long for the Mac, saying only a warning, and waits forever on a FIFO it opens (.gitignore, a nested .git/HEAD).
static BOOL gitReadable(NSString *folder) {
    char *paths[] = { (char *)folder.UTF8String, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return NO;
    BOOL ok = YES;
    FTSENT *entry;
    errno = 0;
    while (ok && (entry = fts_read(fts))) {
        BOOL fifo = entry->fts_info == FTS_DEFAULT && S_ISFIFO(entry->fts_statp->st_mode);
        if (fifo || entry->fts_info == FTS_DNR || entry->fts_info == FTS_ERR || entry->fts_info == FTS_NS) {
            fprintf(stderr, "forkd: git can't read %s: %s\n", printable(@(entry->fts_path) ?: @"?").UTF8String,
                    fifo ? "a FIFO" : strerror(entry->fts_errno));
            ok = NO;
        }
    }
    if (ok && errno) ok = NO;
    fts_close(fts);
    return ok;
}

// git apply. With forkd's own repository as GIT_DIR git doesn't read one a VM wrote, and still follows the workspace's
// .gitattributes, as gitTree did. Those go first, since a rule and a file it covers may come in the same patch; the check
// before keeps a patch that doesn't apply from being half applied.
static int applyPatch(NSString *gitDir, NSString *workTree, NSString *patch, int log) {
    NSUInteger vars;
    char **envp = quietGitEnv(@{ @"GIT_DIR" : gitDir, @"GIT_WORK_TREE" : workTree }, &vars);
    int rc = 0;
    for (NSString *step in @[ @"--check", @"--include=*.gitattributes", @"--exclude=*.gitattributes" ]) {
        if (rc == 0) rc = confinedGit(workTree, YES, @[ @"apply", @"--whitespace=nowarn", step, patch ], envp, log, NULL);
    }
    freeEnv(envp, vars);
    return rc;
}

// a new folder under tmp/ holding an empty repo.git, for the caller to remove; nil when it can't be made
static NSString *tempRepo(void) {
    NSString *tmpRoot = [forkdHome() stringByAppendingPathComponent:@"tmp"];
    [NSFileManager.defaultManager createDirectoryAtPath:tmpRoot withIntermediateDirectories:YES attributes:nil error:nil];
    char unique[PATH_MAX];
    snprintf(unique, sizeof unique, "%s/diff-%d.XXXXXX", tmpRoot.UTF8String, getpid());
    if (!mkdtemp(unique)) {
        fprintf(stderr, "forkd: creating %s: %s\n", unique, strerror(errno));
        return nil;
    }
    NSString *gitDir = [@(unique) stringByAppendingPathComponent:@"repo.git"];
    if (!initRepo(gitDir)) {
        removeTree(@(unique));
        return nil;
    }
    // create's store has the base's files, which git add would otherwise write out again for every diff
    NSString *store = [forkdHome() stringByAppendingPathComponent:@"git/objects"];
    if (isDirectory(store.UTF8String)) {
        [[store stringByAppendingString:@"\n"] writeToFile:[gitDir stringByAppendingPathComponent:@"objects/info/alternates"]
                                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    return @(unique);
}

// Returns the number of files that differ, -1 when forkd failed, or -2 when original could be read but workspace, which
// an agent wrote, couldn't. changes, when not NULL, gets each changed path's git status letter.
static int writeDiff(NSString *original, NSString *workspace, FILE *dest, BOOL binary, BOOL color,
                     NSMutableDictionary<NSString *, NSString *> *changes) {
    NSString *tmp = tempRepo();
    if (!tmp) return -1;
    NSString *gitDir = [tmp stringByAppendingPathComponent:@"repo.git"];
    int files = -1;
    NSString *treeA = nil, *treeB = nil;
    NSString *indexA = [tmp stringByAppendingPathComponent:@"a.index"];
    if (gitReadable(original) && (treeA = gitTree(gitDir, original, indexA))) {
        files = -2;
        if (gitReadable(workspace)) treeB = gitTreeSince(gitDir, indexA, workspace, [tmp stringByAppendingPathComponent:@"b.index"]);
    }
    if (treeB) {
        files = -1;
        char *diffArgs[10] = { "git", "-c", "core.quotepath=off", "diff", color ? "--color=always" : "--color=never" };
        int n = 5;
        if (binary) {
            diffArgs[n++] = "--binary";
            diffArgs[n++] = "--no-renames";
        }
        diffArgs[n++] = (char *)treeA.UTF8String;
        diffArgs[n++] = (char *)treeB.UTF8String;
        diffArgs[n] = NULL;
        // a binary diff is for git apply, so the user's git config mustn't shape it
        NSUInteger vars = 1;
        char **envp = binary ? quietGitEnv(@{ @"GIT_DIR" : gitDir }, &vars) : envWith(@{ @"GIT_DIR" : gitDir });
        int out[2];
        pid_t pid;
        if (pipe(out) == 0 && spawnIn(tmp, diffArgs, envp, out[1], -1, &pid) == 0) {
            close(out[1]);
            FILE *gitOut = fdopen(out[0], "r");
            char *line = NULL;
            size_t cap = 0;
            int count = 0;
            ssize_t length;
            while ((length = getline(&line, &cap, gitOut)) > 0) {
                if (strstr(line, "diff --git ")) count++;
                fwrite(line, 1, length, dest);
            }
            free(line);
            fclose(gitOut);
            if (waitFor(pid) == 0) files = count;
        }
        if (changes && files >= 0) {
            char *status[] = { "git", "diff", "--name-status", "--no-renames", "-z", (char *)treeA.UTF8String, (char *)treeB.UTF8String, NULL };
            NSString *entries = runCapture(tmp, status, envp, NULL); // status, path, status, path, ...
            NSArray<NSString *> *fields = [entries componentsSeparatedByString:@"\0"];
            for (NSUInteger i = 0; i + 1 < fields.count; i += 2) changes[fields[i + 1]] = fields[i];
            if (!entries) files = -1;
        }
        freeEnv(envp, vars);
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
    int files = writeDiff(original, workspace, stdout, NO, isatty(STDOUT_FILENO), NULL);
    if (files < 0) return 2;
    return files > 0 ? 1 : 0;
}

// git merge-tree --write-tree arrived in 2.38
static BOOL gitCanMerge(void) {
    char *version[] = { "git", "--version", NULL };
    NSString *out = runCapture(forkdHome(), version, NULL, NULL);
    int major = 0, minor = 0;
    if (out && sscanf(out.UTF8String, "git version %d.%d", &major, &minor) == 2 && (major > 2 || (major == 2 && minor >= 38))) return YES;
    fprintf(stderr, "forkd: merge needs git 2.38 or later (for merge-tree --write-tree); found %s\n", out.length ? out.UTF8String : "no git");
    return NO;
}

// A three-way merge of a sandbox into its target (its parent sandbox, or the repo it was created from), with the
// snapshot it started from as the base, by git merge-tree over the three trees. Only the diff from the target's files as
// they are to the merged tree is applied, so the target's other edits and its ignored files stay as they were.
static int cmdMerge(int argc, char *argv[]) {
    const char *name = NULL;
    BOOL dryRun = NO, markers = NO;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--dry-run") == 0) {
            dryRun = YES;
        } else if (strcmp(argv[i], "--markers") == 0) {
            markers = YES;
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
    if (markers && !parent) {
        fprintf(stderr, "forkd: --markers only merges into a sandbox, never into your repo (%s)\n", target.UTF8String);
        return 2;
    }
    if (!gitCanMerge()) return 2;
    if (lockAndPause(name, "merge") < 0 || (parent && lockAndPause(parent.UTF8String, "merge") < 0)) return 1;
    if (!gitReadable(original) || !gitReadable(workspace) || (parent && !gitReadable(target))) return 2;

    NSString *tmp = [forkdHome() stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp/merge-%d", getpid()]];
    [NSFileManager.defaultManager createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *gitDir = [tmp stringByAppendingPathComponent:@"repo.git"];
    // the labels conflict markers and messages show: the two sandbox names, or "repo" for the user's repo
    NSString *ours = parent ?: [@(name) isEqualToString:@"repo"] ? @"repo-target" : @"repo";
    NSDictionary *vars = @{ @"GIT_DIR" : gitDir, @"GIT_AUTHOR_NAME" : @"forkd", @"GIT_AUTHOR_EMAIL" : @"forkd@localhost",
                            @"GIT_COMMITTER_NAME" : @"forkd", @"GIT_COMMITTER_EMAIL" : @"forkd@localhost",
                            @"GIT_AUTHOR_DATE" : @"2000-01-01T00:00:00Z", @"GIT_COMMITTER_DATE" : @"2000-01-01T00:00:00Z" };
    NSUInteger varCount;
    char **envp = quietGitEnv(vars, &varCount);
    NSString *(^git)(NSArray<NSString *> *, int *) = ^NSString *(NSArray<NSString *> *args, int *status) {
        char **gargv = calloc(args.count + 2, sizeof(char *));
        gargv[0] = "git";
        for (NSUInteger i = 0; i < args.count; i++) gargv[i + 1] = (char *)args[i].UTF8String;
        NSString *out = runCapture(tmp, gargv, envp, status);
        free(gargv);
        return out;
    };
    int result = 2;
    NSString *baseTree, *oursTree, *theirsTree, *b, *o, *t, *merged;
    NSString *baseIndex = [tmp stringByAppendingPathComponent:@"base.index"];
    int status = -1;
    if (!initRepo(gitDir) ||
        !(baseTree = gitTree(gitDir, original, baseIndex)) ||
        !(oursTree = gitTreeSince(gitDir, baseIndex, target, [tmp stringByAppendingPathComponent:@"ours.index"])) ||
        !(theirsTree = gitTreeSince(gitDir, baseIndex, workspace, [tmp stringByAppendingPathComponent:@"theirs.index"]))) {
        goto done;
    }
    if ([theirsTree isEqualToString:baseTree]) {
        printf("%s has no changes to merge\n", name);
        result = 0;
        goto done;
    }
    if (!(b = git(@[ @"commit-tree", baseTree, @"-m", @"base" ], NULL)) ||
        !(o = git(@[ @"commit-tree", oursTree, @"-p", b, @"-m", ours ], NULL)) ||
        !(t = git(@[ @"commit-tree", theirsTree, @"-p", b, @"-m", @(name) ], NULL)) ||
        !git(@[ @"update-ref", [@"refs/heads/" stringByAppendingString:ours], o ], NULL) ||
        !git(@[ @"update-ref", [@"refs/heads/" stringByAppendingString:@(name)], t ], NULL)) {
        fprintf(stderr, "forkd: git couldn't record the three sides of the merge\n");
        goto done;
    }
    merged = git(@[ @"-c", @"core.quotepath=off", @"merge-tree", @"--write-tree", @"--name-only", ours, @(name) ], &status);
    if (!merged || (status != 0 && status != 1)) {
        fprintf(stderr, "forkd: git merge-tree failed (exit %d)\n", status);
        goto done;
    }
    {
        NSArray<NSString *> *lines = [merged componentsSeparatedByString:@"\n"];
        NSString *mergedTree = lines.firstObject;
        NSMutableArray<NSString *> *conflicts = [NSMutableArray array];
        for (NSString *line in lines) {
            if ([line hasPrefix:@"CONFLICT ("]) [conflicts addObject:line];
        }
        if (status == 0 && [mergedTree isEqualToString:oursTree]) {
            printf("%s is already merged into %s\n", name, targetLabel.UTF8String);
            result = 0;
            goto done;
        }
        if (conflicts.count && (!markers || dryRun)) {
            fprintf(stderr, "forkd: can't merge %s into %s without conflicts:\n", name, targetLabel.UTF8String);
            for (NSString *c in conflicts) fprintf(stderr, "  %s\n", c.UTF8String);
            fprintf(stderr, "Nothing was changed.%s\n", parent && !dryRun ? " (--markers writes the conflicts into the files for resolving)" : "");
            result = 1;
            goto done;
        }
        NSString *changes = git(@[ @"diff", @"--name-only", oursTree, mergedTree ], NULL);
        NSUInteger files = changes.length ? [changes componentsSeparatedByString:@"\n"].count : 0;
        if (dryRun) {
            printf("%s merges cleanly into %s (%lu file%s)\n", name, targetLabel.UTF8String, (unsigned long)files, files == 1 ? "" : "s");
            result = 0;
            goto done;
        }
        NSString *patches = [forkdHome() stringByAppendingPathComponent:@"merges"];
        [NSFileManager.defaultManager createDirectoryAtPath:patches withIntermediateDirectories:YES attributes:nil error:nil];
        char stamp[32];
        time_t now = time(NULL);
        strftime(stamp, sizeof stamp, "%Y%m%d-%H%M%S", localtime(&now));
        NSString *patch = [patches stringByAppendingPathComponent:[NSString stringWithFormat:@"%s-%s.patch", stamp, name]];
        if (!git(@[ @"diff", @"--binary", @"--full-index", [@"--output=" stringByAppendingString:patch], oursTree, mergedTree ], NULL)) {
            fprintf(stderr, "forkd: couldn't save the merge to %s\n", patch.UTF8String);
            goto done;
        }
        // the target's files were read before the merge was worked out; if they changed since, the patch is stale
#ifdef FORKD_TESTING
        if (getenv("FORKD_TEST_MERGE_HOOK")) system(getenv("FORKD_TEST_MERGE_HOOK"));
#endif
        NSString *again = gitTreeSince(gitDir, baseIndex, target, [tmp stringByAppendingPathComponent:@"ours.index"]);
        if (![again isEqualToString:oursTree]) {
            fprintf(stderr, "forkd: %s changed while merging %s into it; nothing was changed. Run merge again.\n", targetLabel.UTF8String, name);
            unlink(patch.UTF8String);
            result = 1;
            goto done;
        }
        if (applyPatch(gitDir, target, patch, -1) != 0) {
            fprintf(stderr, "forkd: applying %s to %s failed\n", name, targetLabel.UTF8String);
            unlink(patch.UTF8String);
            result = 1;
            goto done;
        }
        printf("merged %s into %s (%lu file%s)\n", name, targetLabel.UTF8String, (unsigned long)files, files == 1 ? "" : "s");
        if (conflicts.count) {
            printf("with conflicts, marked in the files:\n");
            for (NSString *c in conflicts) printf("  %s\n", c.UTF8String);
        }
        printf("to undo it: git -C '%s' apply -R '%s'\n", target.UTF8String, patch.UTF8String);
        result = conflicts.count ? 1 : 0;
    }
done:
    freeEnv(envp, varCount);
    removeTree(tmp);
    return result;
}

// forkd disk: what a sandbox may hold from now on. A running VM's next count reads it too, so it needs no lock.
static int cmdDisk(int argc, char *argv[]) {
    int gb = argc == 3 && validName(argv[1]) ? wholeNumber(argv[2]) : 0;
    if (!gb) return usage();
    NSString *dir = sandboxDir(@(argv[1]));
    if (!isDirectory(dir.UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s'\n", argv[1]);
        return 2;
    }
    NSArray<NSString *> *lines = [metaWithout(dir, @[ @"disk" ]) arrayByAddingObject:[NSString stringWithFormat:@"disk=%d", gb]];
    writeMeta(dir, [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
    printf("%s may hold %d GB; it holds %.2f GB now\n", argv[1], gb, heldBytes(dir.UTF8String) / (double)(1 << 30));
    return 0;
}

// forkd race: the same agent command in N sandboxes, then the same test in each, ranked (M7-RACE.md).

// Restores one --protect path in workspace from original (the sandbox's starting snapshot). The agent could have
// turned any folder on the way into a link or a file, so each prefix that is a link is removed first: the copy and the
// delete then stay inside the workspace. A file in the way goes only when original has the path, which then needs a
// folder there. The sandbox's VM is stopped while this runs.
static int restoreProtected(NSString *original, NSString *workspace, NSString *path) {
    NSString *target = [workspace stringByAppendingPathComponent:path], *source = [original stringByAppendingPathComponent:path];
    struct stat st;
    BOOL had = lstat(source.UTF8String, &st) == 0;
    NSString *prefix = workspace;
    for (NSString *part in path.pathComponents) {
        prefix = [prefix stringByAppendingPathComponent:part];
        if (lstat(prefix.UTF8String, &st) == 0 && (S_ISLNK(st.st_mode) || (had && !S_ISDIR(st.st_mode)))) unlink(prefix.UTF8String);
    }
    if (lstat(target.UTF8String, &st) == 0 && removeTree(target) != 0) return -1;
    if (lstat(source.UTF8String, &st) != 0) return 0;
    [NSFileManager.defaultManager createDirectoryAtPath:target.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    return clonefile(source.UTF8String, target.UTF8String, CLONE_NOFOLLOW) == 0 ? 0 : -1;
}

// Whether what every sandbox of a race or tree starts from can be graded, checked before any agent is paid for. original
// may hold what --setup ran: a --protect path is read through no link, which could lead to the Mac's own files.
static BOOL canGrade(NSString *original, NSArray<NSString *> *protect) {
    for (NSString *path in protect) {
        NSString *folder = original;
        NSArray<NSString *> *parts = path.pathComponents;
        for (NSUInteger i = 0; i + 1 < parts.count; i++) {
            folder = [folder stringByAppendingPathComponent:parts[i]];
            struct stat st;
            if (lstat(folder.UTF8String, &st) == 0 && S_ISLNK(st.st_mode)) {
                fprintf(stderr, "forkd: --protect %s goes through a link (%s)\n", path.UTF8String, folder.UTF8String);
                return NO;
            }
        }
    }
    if (!original || !gitReadable(original)) return NO;
    NSString *tmp = tempRepo();
    if (!tmp) return NO;
    NSString *tree = gitTree([tmp stringByAppendingPathComponent:@"repo.git"], original, [tmp stringByAppendingPathComponent:@"index"]);
    removeTree(tmp);
    if (!tree) fprintf(stderr, "forkd: the starting files can't be graded; a nested git repository without commits does this\n");
    return tree != nil;
}

static BOOL validProtectPath(const char *path) {
    if (!*path || path[0] == '/') return NO;
    for (NSString *part in @(path).pathComponents) {
        if ([part isEqualToString:@".."] || [part isEqualToString:@"/"]) return NO;
    }
    return YES;
}

static FILE *raceOutput; // stdout unless set

static void raceSay(NSString *line) {
    @synchronized([NSFileHandle class]) {
        fprintf(raceOutput ?: stdout, "%s\n", line.UTF8String);
        fflush(raceOutput ?: stdout);
    }
}

@interface Racer : NSObject
@property NSString *name;
@property NSString *agent, *test; // outcomes, as race/result has them
@property NSString *passes;       // the test summary's passing count, nil when its log has none
@property NSString *reason;       // low-space when that stopped the test's VM, else nil
@property int index, added, removed;
@property double agentSeconds, testSeconds;
@property NSArray<NSString *> *files, *protectedChanged;
@end
@implementation Racer
@end

// runs this forkd's client with args, output to log (or nowhere), for at most timeout seconds; the exit status, or -2
// on timeout
static int forkdRun(NSArray<NSString *> *args, NSString *log, int timeout) {
    NSString *client = [NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"forkd"];
    char **argvv = calloc(args.count + 2, sizeof(char *));
    argvv[0] = (char *)client.UTF8String;
    for (NSUInteger i = 0; i < args.count; i++) argvv[i + 1] = (char *)args[i].UTF8String;
    int rc = runWithTimeout(argvv, log ?: @"/dev/null", timeout);
    free(argvv);
    return rc;
}

// An agent's VM is smaller than a test's: Claude Code ran in 512 MB with room to spare, and an agent VM holds on to
// whatever its guest touched, so a smaller VM caps that. A sandbox whose meta names its own memory gets a VM of that
// size instead of a pool VM (hasOwnVM), so the agent phase sets it and the test phase takes it away again.
#define AGENT_VM_MB 512

// dir's meta lines, without those of keys
static NSMutableArray<NSString *> *metaWithout(NSString *dir, NSArray<NSString *> *keys) {
    NSString *contents = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"meta"] encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *line in [contents componentsSeparatedByString:@"\n"]) {
        if (line.length && ![keys containsObject:[line componentsSeparatedByString:@"="].firstObject]) [lines addObject:line];
    }
    return lines;
}

static void setAgentVM(NSString *dir, BOOL agent) {
    NSMutableArray<NSString *> *lines = metaWithout(dir, @[ @"memory" ]);
    if (agent) [lines addObject:[NSString stringWithFormat:@"memory=%d", AGENT_VM_MB]];
    writeMeta(dir, [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
}

static NSString *gradeName(NSString *name) {
    return [name stringByAppendingString:@".grade"];
}

static NSString *testName(NSString *name) {
    return [name stringByAppendingString:@".test"];
}

// what to pass to forkd rm: grade and test sandboxes go before their sandbox's parent, which rm won't remove first
static NSString *rmList(NSArray<NSString *> *names) {
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (NSString *name in names) {
        for (NSString *copy in @[ testName(name), gradeName(name) ]) {
            if (isDirectory(sandboxDir(copy).UTF8String)) [all addObject:copy];
        }
        [all addObject:name];
    }
    return [all componentsJoinedByString:@" "];
}

// text an agent chose, for a file or the terminal: control characters shown as ?, so it can't add lines or escapes
static NSString *printable(NSString *text) {
    NSMutableString *out = [text mutableCopy];
    for (NSUInteger i = 0; i < out.length; i++) {
        unichar c = [out characterAtIndex:i];
        if (c < 32 || (c >= 127 && c < 160)) [out replaceCharactersInRange:NSMakeRange(i, 1) withString:@"?"];
    }
    return out;
}

static NSArray<NSString *> *pathSteps(NSString *path) {
    return [path.pathComponents filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF != '.'"]];
}

static BOOL isProtected(NSString *file, NSArray<NSString *> *protect) {
    NSArray<NSString *> *steps = pathSteps(file);
    for (NSString *path in protect) {
        NSArray<NSString *> *want = pathSteps(path);
        if (steps.count >= want.count && [[steps subarrayWithRange:NSMakeRange(0, want.count)] isEqualToArray:want]) return YES;
    }
    return NO;
}

// A file the agent stopped ignoring is new in its patch, but the snapshot the grade is cloned from has it already, and
// git apply won't write over it. No link is followed: one may lead to the Mac's own files. A file the patch also deletes
// under another spelling of its name (the disk folds case) is left for git apply.
static void removeUnignored(NSString *workspace, NSDictionary<NSString *, NSString *> *changes) {
    int fd = open(workspace.UTF8String, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st;
    NSMutableSet<NSNumber *> *deleted = [NSMutableSet set];
    for (NSString *path in changes) {
        if ([changes[path] isEqualToString:@"D"] && fstatat(fd, path.UTF8String, &st, AT_SYMLINK_NOFOLLOW_ANY) == 0) [deleted addObject:@(st.st_ino)];
    }
    for (NSString *path in changes) {
        if ([changes[path] isEqualToString:@"A"] && fstatat(fd, path.UTF8String, &st, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
            !S_ISDIR(st.st_mode) && ![deleted containsObject:@(st.st_ino)]) {
            unlinkat(fd, path.UTF8String, AT_SYMLINK_NOFOLLOW_ANY);
        }
    }
    close(fd);
}

// Removes an earlier <name>.grade (a group is graded again after --resolve, and it must not survive a failure now) and
// opens an empty race/grade.log for the reasons a new one can't be made. -1 when it can't be opened.
static int openGradeLog(NSString *name) {
    NSString *gradeDir = sandboxDir(gradeName(name));
    if (isDirectory(gradeDir.UTF8String)) removeTree(gradeDir);
    NSString *logs = [sandboxDir(name) stringByAppendingPathComponent:@"race"];
    [NSFileManager.defaultManager createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    return open([logs stringByAppendingPathComponent:@"grade.log"].UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
}

// Builds <name>.grade for the test: the snapshot the sandbox started from plus patch (none when nil), with the --protect
// paths put back. Nothing else comes along: not the sandbox's VM root, node_modules, ignored files, network or secrets.
// changes has the patch's git status letters. Returns nil, or the test's
// outcome when it can't be graded: failed when that is the patch's doing, else sandbox-error. Then the reason is in log
// and there is no grade sandbox, so merging it fails instead of finding nothing to merge.
static NSString *makeGrade(NSString *name, NSString *patch, NSDictionary<NSString *, NSString *> *changes,
                           NSArray<NSString *> *protect, int log) {
    NSString *dir = sandboxDir(name), *gradeDir = sandboxDir(gradeName(name));
    NSString *workspace = [gradeDir stringByAppendingPathComponent:@"workspace"];
    NSString *snapshot = readMeta(dir, @"snapshot"), *original = originalOf(dir);
    NSString *outcome = @"sandbox-error", *tmp = nil;
    if (!(tmp = tempRepo())) {
        dprintf(log, "couldn't make a git repository to apply the diff with\n");
    } else if (!snapshot || !original || isDirectory(gradeDir.UTF8String) || cloneSnapshot(snapshotDir(snapshot), gradeDir) != 0) {
        dprintf(log, "couldn't clone the snapshot %s into a new sandbox\n", snapshot.UTF8String);
    } else {
        mark("gradecloned");
        NSArray<NSString *> *meta = metaWithout(dir, @[ @"secrets", @"secretid", @"allow", @"memory" ]);
        writeMeta(gradeDir, [[meta componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
        removeUnignored(workspace, changes);
        int rc = patch ? applyPatch([tmp stringByAppendingPathComponent:@"repo.git"], workspace, patch, log) : 0;
        outcome = rc == 0 ? nil : rc > 0 ? @"failed" : @"sandbox-error";
        for (NSString *path in protect) {
            if (!outcome && restoreProtected(original, workspace, path) != 0) {
                dprintf(log, "couldn't restore %s\n", path.UTF8String);
                outcome = @"sandbox-error";
            }
        }
    }
    if (tmp) removeTree(tmp);
    if (outcome && isDirectory(gradeDir.UTF8String)) removeTree(gradeDir);
    mark("graded");
    return outcome;
}

// makeGrade with the agent's diff: writes it to race/agent.patch first. changed gets the protected paths it touches.
static NSString *gradeAgent(NSString *name, NSArray<NSString *> *protect, NSMutableArray<NSString *> *changed) {
    int log = openGradeLog(name);
    if (log < 0) return @"sandbox-error";
    NSString *dir = sandboxDir(name), *patch = [dir stringByAppendingPathComponent:@"race/agent.patch"];
    NSString *original = originalOf(dir);
    NSMutableDictionary<NSString *, NSString *> *changes = [NSMutableDictionary dictionary];
    FILE *out = fopen(patch.UTF8String, "w");
    int files = out && original ? writeDiff(original, [dir stringByAppendingPathComponent:@"workspace"], out, YES, NO, changes) : -1;
    if (out) {
        BOOL incomplete = ferror(out);
        if (fclose(out) != 0 || incomplete) files = -1;
    }
    mark("diffed");
    for (NSString *file in [changes.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (isProtected(file, protect)) [changed addObject:printable(file)];
    }
    NSString *outcome = nil;
    if (files == -2) {
        outcome = @"failed";
        dprintf(log, "couldn't read the workspace: a git repository without commits, a file or folder without read "
                     "permission, a FIFO or a path too long does this\n");
    } else if (files < 0) {
        outcome = @"sandbox-error";
        dprintf(log, "couldn't write the agent's diff\n");
    } else {
        // git apply refuses an empty patch
        outcome = makeGrade(name, files ? patch : nil, changes, protect, log);
    }
    close(log);
    return outcome;
}

// A throwaway copy of the grade sandbox for the test to run in: nothing ever runs in <name>.grade, so what is merged is
// what was graded. testpid= lets gc remove one that this process didn't live to delete.
static BOOL makeTestSandbox(NSString *name) {
    NSString *grade = sandboxDir(gradeName(name)), *dir = sandboxDir(testName(name));
    if (mkdir(dir.UTF8String, 0755) != 0) {
        fprintf(stderr, "forkd: creating %s: %s\n", dir.UTF8String, strerror(errno));
        return NO;
    }
    // meta first, so a sandbox left half cloned is one gc knows
    writeMeta(dir, [NSString stringWithFormat:@"%@\ntestpid=%d\n", [metaWithout(grade, @[]) componentsJoinedByString:@"\n"], getpid()]);
    if (cloneSnapshot(grade, dir) == 0) return YES;
    if (isDirectory(dir.UTF8String)) removeTree(dir);
    return NO;
}

// an outcome from race/result, for the terminal
static NSString *outcomeWords(NSString *outcome) {
    if ([outcome isEqualToString:@"timeout"]) return @"timed out";
    if ([outcome isEqualToString:@"disk-limit"]) return @"disk limit";
    if ([outcome isEqualToString:@"low-space"]) return @"low space";
    return [outcome isEqualToString:@"sandbox-error"] ? @"sandbox error" : outcome;
}

// forkd run passes the command's exit status through and exits 255 for every failure of its own (the VM stopped, the
// daemon refused); -1 is a client that never ran. Neither says anything about the command.
static BOOL sandboxFailed(int rc) {
    return rc == 255 || rc == -1;
}

// Why the disk watch stopped the sandbox's VM, as disk-limit or low-space and then in words; nil when it didn't. The guest can't reach the file, and prepareRun removes
// it once the sandbox may run again. An agent or a test that ends this way has failed: were it a sandbox error, filling
// the disk would be a way to be left out of a score.
static NSArray<NSString *> *diskStop(NSString *name) {
    NSString *text = [NSString stringWithContentsOfFile:[sandboxDir(name) stringByAppendingPathComponent:@"disk-stop"] encoding:NSUTF8StringEncoding error:nil];
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    return lines.count == 2 ? lines : nil;
}

// What a test run's own summary counts, from the last one in its log: the code under test can write anything above it.
// node's test runner prints "# pass N" (TAP) or "ℹ pass N" (spec) and then the fail line; pytest ends with a line such as
// "1 failed, 2 passed in 0.12s". Read as bytes, since a log needn't be UTF-8.
typedef struct {
    BOOL found;
    long passed, failed;
} TestSummary;

static TestSummary testSummary(NSString *log) {
    static regex_t node, pytest;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regcomp(&node, "^(#|ℹ) (pass|fail) ([0-9]+)$", REG_EXTENDED);
        regcomp(&pytest, "^(=+ )?(no tests ran|([0-9]+ (subtests )?(failed|passed|skipped|deselected|xfailed|xpassed|warnings?|errors?|rerun)(, )?)+)"
                         " in [0-9]+(\\.[0-9]+)?s( \\([^)]*\\))?( =+)?$", REG_EXTENDED | REG_NOSUB);
    });
    TestSummary summary = { NO, 0, 0 };
    FILE *f = fopen(log.UTF8String, "r");
    if (!f) return summary;
    char *line = NULL, mark = 0;
    size_t cap = 0;
    ssize_t length;
    long nodePassed = -1; // from the line before, when it was node's pass line
    while ((length = getline(&line, &cap, f)) > 0) {
        if (line[length - 1] == '\n') line[length - 1] = '\0';
        long before = nodePassed;
        nodePassed = -1;
        regmatch_t m[4];
        if (regexec(&node, line, 4, m, 0) == 0) {
            long value = strtol(line + m[3].rm_so, NULL, 10);
            if (line[m[2].rm_so] == 'p') {
                nodePassed = value;
                mark = line[0];
            } else if (before >= 0 && line[0] == mark) {
                summary = (TestSummary){ YES, before, value };
            }
        } else if (regexec(&pytest, line, 0, NULL, 0) == 0) {
            summary = (TestSummary){ YES, 0, 0 };
            for (char *p = line; (p = strpbrk(p, "0123456789"));) {
                long value = strtol(p, &p, 10);
                if (strncmp(p, " passed", 7) == 0) summary.passed = value;
                else if (strncmp(p, " failed", 7) == 0 || strncmp(p, " error", 6) == 0) summary.failed += value;
            }
        }
    }
    free(line);
    fclose(f);
    return summary;
}

// Runs test in a fresh <name>.test made from <name>.grade and deletes it after, its output in log. Returns passed,
// failed, timeout or sandbox-error, or nil when the copy can't be made. race, tree and check all grade through this. The
// log is written in the copy, so what a test prints counts toward the copy's disk limit, and moved to log at the end.
// *reason is set to low-space when the test failed because its VM was stopped for that.
static NSString *testGrade(NSString *name, NSString *test, NSString *log, int timeout, double *seconds, NSString **reason) {
    NSString *copy = testName(name);
    if (!makeTestSandbox(name)) return nil;
    mark("testcloned");
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    NSString *written = [sandboxDir(copy) stringByAppendingPathComponent:@"test.log"];
    int rc = forkdRun(@[ @"run", copy, @"--", @"sh", @"-c", test ], written, timeout);
    mark("ran");
    if (seconds) *seconds = msSince(t) / 1000;
    char reply[16];
    NSString *overDisk = rc != 0 ? diskStop(copy)[0] : nil;
    if (reason && [overDisk isEqualToString:@"low-space"]) *reason = overDisk;
    int sock = askDaemon("stop", copy.UTF8String, reply);
    if (sock >= 0) close(sock);
    mark("stopped");
    rename(written.UTF8String, log.UTF8String);
    if (removeTreeLater(sandboxDir(copy)) != 0) removeTree(sandboxDir(copy));
    mark("cleaned");
    return overDisk ? @"failed" : rc == -2 ? @"timeout" : sandboxFailed(rc) ? @"sandbox-error" : rc == 0 ? @"passed" : @"failed";
}

// One sandbox's turn, as race and tree take it: an agent command (when there is one) with env (K=V strings) set, then
// the VM is stopped and the test runs in a throwaway copy of a fresh grade sandbox (gradeAgent, testGrade). The
// outcomes go to <sandbox>/race/result, and logs to <role>.log and <testRole>.log beside it. With expectPasses, a test
// that exits 0 has passed only when its summary counts that many passes and no failure: code it imports can end it early.
static void agentThenTest(Racer *r, NSString *role, NSString *agent, NSArray<NSString *> *env, int agentTimeout,
                          NSString *testRole, NSString *test, int testTimeout, NSArray<NSString *> *protect,
                          int expectPasses, dispatch_semaphore_t agentSlots, dispatch_semaphore_t testSlots) {
    NSString *dir = sandboxDir(r.name), *logs = [dir stringByAppendingPathComponent:@"race"];
    [NSFileManager.defaultManager createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    struct timespec t;
    char reply[16];
    int rc, sock;
    // without an agent of its own here, a sandbox may still be one the disk watch stopped and that holds too much
    NSArray<NSString *> *overDisk = !agent && heldBytes(dir.UTF8String) > diskLimit(dir.UTF8String) ? diskStop(r.name) : nil;
    if (agent) {
        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:@"run", r.name, nil];
        for (NSString *e in env) [args addObjectsFromArray:@[ @"--env", e ]];
        [args addObjectsFromArray:@[ @"--", @"sh", @"-c", agent ]];
        dispatch_semaphore_wait(agentSlots, DISPATCH_TIME_FOREVER);
        setAgentVM(dir, YES);
        clock_gettime(CLOCK_MONOTONIC, &t);
        rc = forkdRun(args, [logs stringByAppendingPathComponent:[role stringByAppendingString:@".log"]], agentTimeout);
        r.agentSeconds = msSince(t) / 1000;
        overDisk = rc != 0 ? diskStop(r.name) : nil;
        r.agent = overDisk ? overDisk[0] : rc == -2 ? @"timeout" : sandboxFailed(rc) ? @"sandbox-error" : [NSString stringWithFormat:@"exit %d", rc];
        raceSay(overDisk            ? [NSString stringWithFormat:@"%@: %@ stopped after %.0f s: %@", r.name, role, r.agentSeconds, overDisk[1]]
                : rc == -2          ? [NSString stringWithFormat:@"%@: %@ timed out after %d s", r.name, role, agentTimeout]
                : sandboxFailed(rc) ? [NSString stringWithFormat:@"%@: %@ sandbox error after %.0f s (race/%@.log)", r.name, role, r.agentSeconds, role]
                                    : [NSString stringWithFormat:@"%@: %@ done in %.0f s (exit %d)", r.name, role, r.agentSeconds, rc]);
        sock = askDaemon("stop", r.name.UTF8String, reply);
        if (sock >= 0) close(sock);
        setAgentVM(dir, NO);
        dispatch_semaphore_signal(agentSlots);
    }
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    dispatch_semaphore_wait(testSlots, DISPATCH_TIME_FOREVER);
    NSString *outcome;
    if (overDisk) {
        // a diff that size isn't cloned around to be graded
        int log = openGradeLog(r.name);
        if (log >= 0) {
            dprintf(log, "%s: %s\n", role.UTF8String ?: r.name.UTF8String, overDisk[1].UTF8String);
            close(log);
        }
        outcome = @"failed";
    } else {
        outcome = gradeAgent(r.name, protect, changed);
    }
    BOOL graded = !outcome;
    r.protectedChanged = changed;
    r.passes = nil;
    r.reason = nil;
    if (graded) {
        double seconds = 0;
        NSString *reason = nil;
        NSString *log = [logs stringByAppendingPathComponent:[testRole stringByAppendingString:@".log"]];
        outcome = testGrade(r.name, test, log, testTimeout, &seconds, &reason);
        r.reason = reason;
        r.testSeconds = seconds;
        if (outcome) {
            TestSummary summary = testSummary(log);
            if (summary.found) r.passes = [NSString stringWithFormat:@"%ld", summary.passed];
            NSString *line = [outcome isEqualToString:@"timeout"] ? [NSString stringWithFormat:@"%@: %@ timed out after %d s", r.name, testRole, testTimeout]
                             : [NSString stringWithFormat:@"%@: %@ %@ in %.0f s", r.name, testRole, outcomeWords(outcome), seconds];
            if (reason) line = [line stringByAppendingFormat:@": its VM was stopped, the Mac was low on space (race/%@.log)", testRole];
            if (expectPasses && [outcome isEqualToString:@"passed"] && !(summary.found && !summary.failed && summary.passed == expectPasses)) {
                outcome = @"failed";
                NSString *why = [NSString stringWithFormat:@"%@, not %d passed",
                                 summary.found ? [NSString stringWithFormat:@"%ld passed and %ld failed", summary.passed, summary.failed]
                                               : @"no test summary", expectPasses];
                FILE *grade = fopen([logs stringByAppendingPathComponent:@"grade.log"].UTF8String, "a");
                if (grade) {
                    fprintf(grade, "%s: %s\n", testRole.UTF8String, why.UTF8String);
                    fclose(grade);
                }
                line = [NSString stringWithFormat:@"%@: %@ failed: %@ (race/grade.log)", r.name, testRole, why];
            }
            raceSay(line);
        }
    }
    if (!graded || !outcome) {
        NSString *why = graded ? [@"couldn't make " stringByAppendingString:testName(r.name)] : @"the changes couldn't be graded (race/grade.log)";
        outcome = outcome ?: @"sandbox-error";
        raceSay([NSString stringWithFormat:@"%@: %@ %@: %@", r.name, testRole, outcomeWords(outcome), why]);
    }
    r.test = outcome;
    dispatch_semaphore_signal(testSlots);
    // protected_changed holds file names the agent chose, so it is the last line
    NSString *result = [NSString stringWithFormat:@"%@test=%@\npasses=%@\n%@protected_changed=%@\n",
                        agent ? [NSString stringWithFormat:@"agent=%@\n", r.agent] : @"", r.test, r.passes ?: @"",
                        r.reason ? [NSString stringWithFormat:@"reason=%@\n", r.reason] : @"", [changed componentsJoinedByString:@","]];
    [result writeToFile:[logs stringByAppendingPathComponent:@"result"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// forkd grade: one sandbox's changes tested the way race and tree test an agent's, as often as asked. Its VM is paused
// meanwhile and goes on after. Exits 0 when the test passed, 1 when it failed or timed out, 3 when there is no outcome.
static int cmdGrade(int argc, char *argv[]) {
    const char *name = NULL, *test = NULL;
    int expect = 0;
    NSMutableArray<NSString *> *protect = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!v && a[0] == '-') return usage();
        if (strcmp(a, "--test") == 0) test = argv[++i];
        else if (strcmp(a, "--protect") == 0) [protect addObject:@(argv[++i])];
        else if (strcmp(a, "--expect-passes") == 0) {
            if (!(expect = wholeNumber(argv[++i]))) return usage();
        }
        else if (a[0] != '-' && !name) name = a;
        else return usage();
    }
    if (!name || !validName(name) || !test) return usage();
    for (NSString *path in protect) {
        if (!validProtectPath(path.UTF8String)) {
            fprintf(stderr, "forkd: --protect %s must be a path inside the repo\n", path.UTF8String);
            return 2;
        }
    }
    NSString *dir = sandboxDir(@(name)), *result = [dir stringByAppendingPathComponent:@"race/result"];
    if (!isDirectory([dir stringByAppendingPathComponent:@"workspace"].UTF8String)) {
        fprintf(stderr, "forkd: no sandbox named '%s'\n", name);
        return 2;
    }
    if (lockAndPause(name, "grade") < 0) return 3;
    mark("paused");
    unlink(result.UTF8String); // an earlier grade's, which must not stand in for this one's
    if (!canGrade(originalOf(dir), protect)) return 3;
    mark("checked");
    raceOutput = stderr;
    Racer *r = [[Racer alloc] init];
    r.name = @(name);
    dispatch_semaphore_t slot = dispatch_semaphore_create(1);
    agentThenTest(r, nil, nil, nil, 0, @"test", @(test), 600, protect, expect, slot, slot);
    printMarks();
    NSString *lines = [NSString stringWithContentsOfFile:result encoding:NSUTF8StringEncoding error:nil];
    if (!lines) {
        fprintf(stderr, "forkd: couldn't write %s\n", result.UTF8String);
        return 3;
    }
    printf("%s", lines.UTF8String);
    return [r.test isEqualToString:@"passed"] ? 0 : [r.test isEqualToString:@"sandbox-error"] ? 3 : 1;
}

// Agents and tests have separate limits. An agent mostly waits on a model, so how many fit is a matter of memory: the
// default lets every agent VM grow to its full size with 8 GB left for the Mac. Tests and builds keep the CPUs busy, so
// the default runs as many as the Mac has cores for a 2-vCPU VM each.
static int defaultAgentJobs(void) {
    long long spare = (long long)(NSProcessInfo.processInfo.physicalMemory >> 20) - 8192;
    return spare / defaultMemoryMB > 1 ? (int)(spare / defaultMemoryMB) : 1;
}

static int defaultTestJobs(void) {
    return NSProcessInfo.processInfo.activeProcessorCount / defaultCPUs > 1 ? (int)(NSProcessInfo.processInfo.activeProcessorCount / defaultCPUs) : 1;
}

// writes what was graded (the grade sandbox's diff) to race/diff.patch and counts its lines added and removed and its files
static void diffStats(Racer *r) {
    NSString *dir = sandboxDir(r.name), *grade = sandboxDir(gradeName(r.name)), *patch = [dir stringByAppendingPathComponent:@"race/diff.patch"];
    [NSFileManager.defaultManager createDirectoryAtPath:patch.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    FILE *out = fopen(patch.UTF8String, "w");
    NSString *original = originalOf(grade);
    if (out && original) writeDiff(original, [grade stringByAppendingPathComponent:@"workspace"], out, NO, NO, NULL);
    if (out) fclose(out);
    int added = 0, removed = 0;
    NSMutableArray *files = [NSMutableArray array];
    // Latin-1 gives every byte a character, so a diff that isn't UTF-8 is counted too
    NSString *text = [NSString stringWithContentsOfFile:patch encoding:NSUTF8StringEncoding error:nil]
                         ?: [NSString stringWithContentsOfFile:patch encoding:NSISOLatin1StringEncoding error:nil];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"+++ "] || [line hasPrefix:@"--- "]) continue;
        if ([line hasPrefix:@"diff --git a/"]) [files addObject:[[line substringFromIndex:13] componentsSeparatedByString:@" b/"].firstObject];
        else if ([line hasPrefix:@"+"]) added++;
        else if ([line hasPrefix:@"-"]) removed++;
    }
    r.added = added;
    r.removed = removed;
    r.files = files;
}

// 0 unless all of s is a whole number from 1 up: "2x" read as 2 would silently change what counts as a pass
static int wholeNumber(const char *s) {
    char *end;
    long n = strtol(s, &end, 10);
    return end == s || *end || n < 1 || n > INT_MAX ? 0 : (int)n;
}

// The arguments that run a setup in its sandbox. Its hosts are open for that one command: meta records them under a key
// that fork doesn't copy and no run reads.
static NSArray<NSString *> *setupRun(NSString *sandbox, NSString *setup, NSArray<NSString *> *hosts) {
    NSMutableArray<NSString *> *args = [@[ @"run", sandbox ] mutableCopy];
    for (NSString *h in hosts) [args addObjectsFromArray:@[ @"--allow-host", h ]];
    if (hosts.count) {
        NSArray<NSString *> *meta = [metaWithout(sandboxDir(sandbox), @[]) arrayByAddingObject:[@"setup_allow=" stringByAppendingString:[hosts componentsJoinedByString:@","]]];
        writeMeta(sandboxDir(sandbox), [[meta componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
    }
    return [args arrayByAddingObjectsFromArray:@[ @"--", @"sh", @"-c", setup ]];
}

static int cmdRace(int argc, char *argv[]) {
    const char *base = NULL, *agent = NULL, *test = NULL, *setup = NULL, *name = "race";
    int count = 0, jobs = defaultAgentJobs(), testJobs = defaultTestJobs(), agentTimeout = 1800, testTimeout = 600, expect = 0;
    NSMutableArray<NSString *> *allow = [NSMutableArray array], *setupAllow = [NSMutableArray array], *secrets = [NSMutableArray array], *protect = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!v && a[0] == '-') return usage();
        if (strcmp(a, "-n") == 0) count = atoi(argv[++i]);
        else if (strcmp(a, "--agent") == 0) agent = argv[++i];
        else if (strcmp(a, "--test") == 0) test = argv[++i];
        else if (strcmp(a, "--setup") == 0) setup = argv[++i];
        else if (strcmp(a, "--name") == 0) name = argv[++i];
        else if (strcmp(a, "--jobs") == 0) jobs = atoi(argv[++i]);
        else if (strcmp(a, "--test-jobs") == 0) testJobs = atoi(argv[++i]);
        else if (strcmp(a, "--agent-timeout") == 0) agentTimeout = atoi(argv[++i]);
        else if (strcmp(a, "--test-timeout") == 0) testTimeout = atoi(argv[++i]);
        else if (strcmp(a, "--expect-passes") == 0) {
            if (!(expect = wholeNumber(argv[++i]))) return usage();
        }
        else if (strcmp(a, "--allow-host") == 0) [allow addObject:@(argv[++i])];
        else if (strcmp(a, "--setup-allow-host") == 0) {
            if (addAllowHost(setupAllow, argv[++i]) != 0) return 2;
        }
        else if (strcmp(a, "--secret") == 0) [secrets addObject:@(argv[++i])];
        else if (strcmp(a, "--protect") == 0) [protect addObject:@(argv[++i])];
        else if (a[0] != '-' && !base) base = a;
        else return usage();
    }
    if (!base || !agent || !test || count < 1 || count > 64 || jobs < 1 || testJobs < 1 || agentTimeout < 1 || testTimeout < 1 || !validName(name) ||
        (setupAllow.count && !setup)) return usage();
    for (NSString *path in protect) {
        if (!validProtectPath(path.UTF8String)) {
            fprintf(stderr, "forkd: --protect %s must be a path inside the repo\n", path.UTF8String);
            return 2;
        }
    }
    NSMutableArray<Racer *> *racers = [NSMutableArray array];
    for (int k = 1; k <= count; k++) {
        Racer *r = [[Racer alloc] init];
        r.index = k;
        r.name = [NSString stringWithFormat:@"%s-%d", name, k];
        [racers addObject:r];
    }
    NSMutableArray<NSString *> *taken = [NSMutableArray array];
    NSMutableArray<NSString *> *wanted = [NSMutableArray arrayWithArray:setup ? @[ @(name) ] : @[]];
    for (Racer *r in racers) [wanted addObjectsFromArray:@[ r.name, gradeName(r.name), testName(r.name) ]];
    for (NSString *n in wanted) {
        if (isDirectory(sandboxDir(n).UTF8String)) [taken addObject:n];
    }
    if (taken.count) {
        fprintf(stderr, "forkd: %s already exist%s; pick another --name\n", [taken componentsJoinedByString:@", "].UTF8String,
                taken.count == 1 ? "s" : "");
        return 2;
    }

    NSMutableArray<NSString *> *createArgs = [NSMutableArray array];
    for (NSString *h in allow) [createArgs addObjectsFromArray:@[ @"--allow-host", h ]];
    for (NSString *sec in secrets) [createArgs addObjectsFromArray:@[ @"--secret", sec ]];
    NSString *raceLog = [forkdHome() stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp/race-%d.log", getpid()]];
    [NSFileManager.defaultManager createDirectoryAtPath:raceLog.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL (^step)(NSString *, NSArray<NSString *> *, int) = ^BOOL(NSString *what, NSArray<NSString *> *args, int timeout) {
        int rc = forkdRun(args, raceLog, timeout);
        if (rc == 0) return YES;
        fprintf(stderr, "forkd: race: %s failed (%s):\n%s", what.UTF8String, rc == -2 ? "timed out" : "exit status",
                [NSString stringWithContentsOfFile:raceLog encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "");
        return NO;
    };

    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    if (setup) {
        // the racers are forks of one sandbox that ran the setup, so it runs once; fork re-registers secrets per child
        if (!step(@"creating the setup sandbox", [@[ @"create", @(base), @"--name", @(name) ] arrayByAddingObjectsFromArray:createArgs], 900)) return 1;
        struct timespec s;
        clock_gettime(CLOCK_MONOTONIC, &s);
        if (!step(@"the setup command", setupRun(@(name), @(setup), setupAllow), agentTimeout)) return 1;
        raceSay([NSString stringWithFormat:@"setup done in %.0f s", msSince(s) / 1000]);
        NSMutableArray *forkArgs = [@[ @"fork", @(name), @"-n", [NSString stringWithFormat:@"%d", count] ] mutableCopy];
        for (NSString *sec in secrets) [forkArgs addObjectsFromArray:@[ @"--secret", sec ]];
        if (!step(@"forking the racers", forkArgs, 900)) return 1;
        // each racer merges straight into the repo, and its diff base stays the post-setup snapshot, so only the
        // agent's change is merged and the setup's own changes never reach the repo
        NSString *repo = readMeta(sandboxDir(@(name)), @"base");
        for (Racer *r in racers) {
            NSString *meta = [NSString stringWithContentsOfFile:[sandboxDir(r.name) stringByAppendingPathComponent:@"meta"]
                                                       encoding:NSUTF8StringEncoding error:nil];
            NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:[@"base=" stringByAppendingString:repo]];
            for (NSString *line in [meta componentsSeparatedByString:@"\n"]) {
                if (line.length && ![line hasPrefix:@"parent="] && ![line hasPrefix:@"base="]) [lines addObject:line];
            }
            writeMeta(sandboxDir(r.name), [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
        }
    } else {
        for (Racer *r in racers) {
            if (!step([NSString stringWithFormat:@"creating %@", r.name],
                      [@[ @"create", @(base), @"--name", r.name ] arrayByAddingObjectsFromArray:createArgs], 900)) return 1;
        }
    }
    if (!canGrade(originalOf(sandboxDir(racers.firstObject.name)), protect)) return 1;
    raceSay([NSString stringWithFormat:@"%d sandboxes ready in %.1f s; up to %d agents and %d tests at a time", count, msSince(start) / 1000, jobs, testJobs]);

    dispatch_semaphore_t agentSlots = dispatch_semaphore_create(jobs), testSlots = dispatch_semaphore_create(testJobs);
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (Racer *r in racers) {
        dispatch_group_async(group, queue, ^{
            agentThenTest(r, @"agent", @(agent), @[ [NSString stringWithFormat:@"FORKD_RACE_INDEX=%d", r.index] ], agentTimeout,
                          @"test", @(test), testTimeout, protect, expect, agentSlots, testSlots);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    unlink(raceLog.UTF8String);

    for (Racer *r in racers) diffStats(r);

    // passed before failed; then the smaller diff; then the shorter agent time
    [racers sortUsingComparator:^NSComparisonResult(Racer *a, Racer *b) {
        BOOL pa = [a.test isEqualToString:@"passed"], pb = [b.test isEqualToString:@"passed"];
        if (pa != pb) return pa ? NSOrderedAscending : NSOrderedDescending;
        int da = a.added + a.removed, db = b.added + b.removed;
        if (da != db) return da < db ? NSOrderedAscending : NSOrderedDescending;
        if (a.agentSeconds != b.agentSeconds) return a.agentSeconds < b.agentSeconds ? NSOrderedAscending : NSOrderedDescending;
        return a.index < b.index ? NSOrderedAscending : NSOrderedDescending;
    }];
    printf("\nrace finished in %.0f s; ranked (passed first, then the smaller diff, then the faster agent):\n\n", msSince(start) / 1000);
    printf("%-4s %-16s %-14s %-18s %-12s %s\n", "rank", "sandbox", "test", "agent", "diff", "files changed");
    int rank = 0;
    for (Racer *r in racers) {
        NSString *agentCol = [r.agent hasPrefix:@"exit "]     ? [NSString stringWithFormat:@"%@, %.0f s", r.agent, r.agentSeconds]
                             : [r.agent isEqualToString:@"timeout"] ? [NSString stringWithFormat:@"timed out %d s", agentTimeout]
                                                                    : outcomeWords(r.agent);
        NSString *diffCol = [NSString stringWithFormat:@"+%d -%d", r.added, r.removed];
        NSString *filesCol = r.files.count ? [r.files componentsJoinedByString:@", "] : @"(none)";
        printf("%-4d %-16s %-14s %-18s %-12s %s\n", ++rank, r.name.UTF8String, outcomeWords(r.test).UTF8String, agentCol.UTF8String,
               diffCol.UTF8String, filesCol.UTF8String);
    }
    for (Racer *r in racers) {
        if (r.protectedChanged.count) {
            printf("%s changed protected paths (put back before its test): %s\n", r.name.UTF8String,
                   [r.protectedChanged componentsJoinedByString:@", "].UTF8String);
        }
    }
    Racer *winner = racers.firstObject;
    NSMutableArray *names = [[racers valueForKey:@"name"] mutableCopy];
    if (setup) [names addObject:@(name)];
    if (![winner.test isEqualToString:@"passed"]) {
        printf("\nno sandbox passed the test. Logs are in each sandbox's race/ folder under %s. Remove them with: forkd rm %s\n",
               [forkdHome() stringByAppendingPathComponent:@"sandboxes"].UTF8String, rmList(names).UTF8String);
        return 1;
    }
    printf("\nwinner: %s. Its diff:\n\n", winner.name.UTF8String);
    NSData *patch = [NSData dataWithContentsOfFile:[sandboxDir(winner.name) stringByAppendingPathComponent:@"race/diff.patch"]];
    if (patch.length) fwrite(patch.bytes, 1, patch.length, stdout);
    else printf("(no changes)\n");
    printf("\n");
    printf("merge it with: forkd merge %s\n", gradeName(winner.name).UTF8String);
    printf("remove the rest with: forkd rm %s   (logs and diffs are in each sandbox's race/ folder)\n", rmList(names).UTF8String);
    return 0;
}

// forkd check: whether a task can score agents. Its test must fail on the base as it is, pass with a reference fix, and
// do the same every time.

// One phase: patch (none for the start) applied in the sandbox, as an agent would have made the change, so that grading
// leaves out what it would leave out of an agent's; then the test run `runs` times on the grade, each in a fresh copy. outcomes has one entry per run, or gradeAgent's alone when there is no grade, with its reason in
// *why. passes gets each run's passing test count, or "none"; *countsFailures is set when a summary reports any.
static NSArray<NSString *> *checkPhase(NSString *name, NSString *phase, NSString *patch, NSArray<NSString *> *protect, NSString *test,
                                       int runs, NSString *kept, NSMutableSet<NSString *> *passes, BOOL *countsFailures, NSString **why) {
    NSString *ungraded = nil;
    if (patch) {
        int log = openGradeLog(name);
        NSString *tmp = tempRepo();
        int rc = log >= 0 && tmp ? applyPatch([tmp stringByAppendingPathComponent:@"repo.git"], [sandboxDir(name) stringByAppendingPathComponent:@"workspace"], patch, log) : -1;
        if (tmp) removeTree(tmp);
        if (log >= 0) close(log);
        ungraded = rc == 0 ? nil : rc > 0 ? @"failed" : @"sandbox-error";
    }
    if (!ungraded) ungraded = gradeAgent(name, protect, [NSMutableArray array]);
    NSString *gradeLog = [sandboxDir(name) stringByAppendingPathComponent:@"race/grade.log"];
    [NSFileManager.defaultManager copyItemAtPath:gradeLog toPath:[kept stringByAppendingPathComponent:[phase stringByAppendingString:@"-grade.log"]] error:nil];
    if (ungraded) {
        NSString *reason = [NSString stringWithContentsOfFile:gradeLog encoding:NSUTF8StringEncoding error:nil] ?: @"";
        reason = [reason stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        *why = [reason stringByReplacingOccurrencesOfString:@"\n" withString:@"; "];
        return @[ ungraded ];
    }
    NSMutableArray<NSString *> *outcomes = [NSMutableArray array];
    for (int k = 1; k <= runs; k++) {
        NSString *out = [kept stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%d.log", phase, k]];
        NSString *outcome = testGrade(name, test, out, 600, NULL, NULL) ?: @"sandbox-error";
        [outcomes addObject:outcome];
        TestSummary summary = testSummary(out);
        [passes addObject:summary.found ? [NSString stringWithFormat:@"%ld", summary.passed] : @"none"];
        if (summary.failed) *countsFailures = YES;
    }
    return outcomes;
}

// "passed 5, failed 7": how many runs had each outcome
static NSString *tally(NSArray<NSString *> *outcomes) {
    NSCountedSet *counted = [NSCountedSet setWithArray:outcomes];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *o in @[ @"passed", @"failed", @"timeout", @"sandbox-error" ]) {
        if ([counted countForObject:o]) [parts addObject:[NSString stringWithFormat:@"%@ %lu", outcomeWords(o), (unsigned long)[counted countForObject:o]]];
    }
    return [NSString stringWithFormat:@"%@ of %lu run%s", [parts componentsJoinedByString:@", "], (unsigned long)outcomes.count,
                                      outcomes.count == 1 ? "" : "s"];
}

// prints a check's line and returns its value for the check file: verdict is ok, FAIL or can't check
static NSString *verdictLine(NSString *verdict, NSString *check, NSString *reason) {
    printf("%-11s  %s: %s\n", verdict.UTF8String, check.UTF8String, reason.UTF8String);
    return [verdict isEqualToString:@"ok"] ? @"ok" : [verdict isEqualToString:@"FAIL"] ? @"failed" : @"cant-check";
}

// source is created from base and, with a setup command, runs it with allow and setupAllow as its network; name is then its
// fork, as a racer is, so the setup runs once and is part of the start
static int checkSandbox(NSString *source, NSString *name, NSString *base, NSString *setup, NSArray<NSString *> *allow,
                        NSArray<NSString *> *setupAllow, NSString *test, NSString *fix, NSArray<NSString *> *protect, int runs) {
    NSString *createLog = [forkdHome() stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp/check-%d.log", getpid()]];
    [NSFileManager.defaultManager createDirectoryAtPath:createLog.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL (^step)(NSString *, NSArray<NSString *> *) = ^BOOL(NSString *what, NSArray<NSString *> *args) {
        int rc = forkdRun(args, createLog, 900);
        if (rc != 0) {
            fprintf(stderr, "forkd: check: %s failed (%s):\n%s", what.UTF8String, rc == -2 ? "timed out" : "exit status",
                    [NSString stringWithContentsOfFile:createLog encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "");
        }
        unlink(createLog.UTF8String);
        return rc == 0;
    };
    // gc takes a sandbox with testpid= once that process is gone; the grade and test copies inherit the line
    void (^mark)(NSString *) = ^(NSString *sandbox) {
        NSArray<NSString *> *meta = [metaWithout(sandboxDir(sandbox), @[ @"testpid" ]) arrayByAddingObject:[NSString stringWithFormat:@"testpid=%d", getpid()]];
        writeMeta(sandboxDir(sandbox), [[meta componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
    };
    NSMutableArray<NSString *> *create = [@[ @"create", base, @"--name", source ] mutableCopy];
    for (NSString *h in allow) [create addObjectsFromArray:@[ @"--allow-host", h ]];
    if (!step([@"creating " stringByAppendingString:source], create)) return 1;
    mark(source);
    if (setup) {
        if (!step(@"the setup command", setupRun(source, setup, setupAllow))) return 1;
        if (!step(@"forking the setup sandbox", @[ @"fork", source ])) return 1;
        mark(name);
    }
    NSString *dir = sandboxDir(name);
    if (!canGrade(originalOf(dir), protect)) return 1;

    char stamp[32];
    time_t now = time(NULL);
    strftime(stamp, sizeof stamp, "%Y%m%d-%H%M%S", localtime(&now));
    NSString *checks = [forkdHome() stringByAppendingPathComponent:@"checks"];
    NSString *label = readMeta(sandboxDir(source), @"base").lastPathComponent;
    if (label.length > 60) label = [label substringToIndex:60]; // with the time it has to fit in a file name
    NSString *kept = [checks stringByAppendingPathComponent:[NSString stringWithFormat:@"%s-%@", stamp, label]];
    mkdir(checks.UTF8String, 0755);
    if (mkdir(kept.UTF8String, 0755) != 0) kept = [kept stringByAppendingFormat:@"-%d", getpid()];
    if (!isDirectory(kept.UTF8String) && mkdir(kept.UTF8String, 0755) != 0) {
        fprintf(stderr, "forkd: creating %s: %s\n", kept.UTF8String, strerror(errno));
        return 1;
    }

    NSMutableSet<NSString *> *startPasses = [NSMutableSet set], *passes = [NSMutableSet set];
    BOOL startCountsFailures = NO, countsFailures = NO;
    NSString *startWhy = nil, *fixWhy = nil;
    NSArray<NSString *> *start = checkPhase(name, @"start", nil, protect, test, runs, kept, startPasses, &startCountsFailures, &startWhy);
    NSArray<NSString *> *fixed = checkPhase(name, @"fix", fix, protect, test, runs, kept, passes, &countsFailures, &fixWhy);
    NSSet *startSet = [NSSet setWithArray:start], *fixedSet = [NSSet setWithArray:fixed];
    NSString *every = [NSString stringWithFormat:@"in all %d run%s", runs, runs == 1 ? "" : "s"];

    NSString *startFails =
        startWhy ? verdictLine(@"can't check", @"start fails", startWhy)
        : [startSet containsObject:@"timeout"] || [startSet containsObject:@"sandbox-error"] ? verdictLine(@"can't check", @"start fails", tally(start))
        : [startSet containsObject:@"passed"] ? verdictLine(@"FAIL", @"start fails", tally(start))
        : verdictLine(@"ok", @"start fails", [@"failed " stringByAppendingString:every]);
    NSString *fixPasses =
        fixWhy && [fixed.firstObject isEqualToString:@"failed"] ? verdictLine(@"FAIL", @"fix passes", [@"the fix can't be applied: " stringByAppendingString:fixWhy])
        : fixWhy ? verdictLine(@"can't check", @"fix passes", fixWhy)
        : [fixedSet containsObject:@"sandbox-error"] ? verdictLine(@"can't check", @"fix passes", tally(fixed))
        : ![fixedSet isEqualToSet:[NSSet setWithObject:@"passed"]] ? verdictLine(@"FAIL", @"fix passes", tally(fixed))
        : verdictLine(@"ok", @"fix passes", [@"passed " stringByAppendingString:every]);
    NSString *counted = [[passes.allObjects sortedArrayUsingSelector:@selector(localizedStandardCompare:)] componentsJoinedByString:@", "];
    NSString *notFlaky =
        startWhy || fixWhy || [startSet containsObject:@"sandbox-error"] || [fixedSet containsObject:@"sandbox-error"]
            ? verdictLine(@"can't check", @"not flaky", @"not every run happened")
        : startSet.count > 1 ? verdictLine(@"FAIL", @"not flaky", [@"the start runs disagree: " stringByAppendingString:tally(start)])
        : fixedSet.count > 1 ? verdictLine(@"FAIL", @"not flaky", [@"the fixed runs disagree: " stringByAppendingString:tally(fixed)])
        : passes.count > 1 ? verdictLine(@"FAIL", @"not flaky", [@"the fixed runs' pass counts differ: " stringByAppendingString:counted])
        : verdictLine(@"ok", @"not flaky", @"every run agrees");

    // the count race and tree can require with --expect-passes: only one the fix's runs all reached and passed with
    BOOL fixOK = [fixPasses isEqualToString:@"ok"];
    BOOL counts = fixOK && passes.count == 1 && ![passes containsObject:@"none"] && !countsFailures;
    NSString *note = counts                              ? @""
                     : !fixOK                            ? @" (the fix doesn't pass)"
                     : passes.count > 1                  ? @" (the runs' counts differ)"
                     : [passes containsObject:@"none"]   ? @" (no test summary forkd reads was found)"
                                                         : @" (the summary counts failures, though the test exits 0)";
    printf("passes=%s%s\n", counts ? counted.UTF8String : "", note.UTF8String);
    NSString *result = [NSString stringWithFormat:@"start_fails=%@\nfix_passes=%@\nnot_flaky=%@\nruns=%d\npasses=%@\n",
                        startFails, fixPasses, notFlaky, runs, counts ? counted : @""];
    [result writeToFile:[kept stringByAppendingPathComponent:@"check"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    printf("\nkept in %s\n", kept.UTF8String);
    return [startFails isEqualToString:@"ok"] && fixOK && [notFlaky isEqualToString:@"ok"] ? 0 : 1;
}

static int cmdCheck(int argc, char *argv[]) {
    const char *base = NULL, *test = NULL, *fix = NULL, *setup = NULL;
    int runs = 3;
    NSMutableArray<NSString *> *protect = [NSMutableArray array], *allow = [NSMutableArray array], *setupAllow = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!v && a[0] == '-') return usage();
        if (strcmp(a, "--test") == 0) test = argv[++i];
        else if (strcmp(a, "--fix") == 0) fix = argv[++i];
        else if (strcmp(a, "--runs") == 0) runs = wholeNumber(argv[++i]);
        else if (strcmp(a, "--setup") == 0) setup = argv[++i];
        else if (strcmp(a, "--allow-host") == 0) [allow addObject:@(argv[++i])];
        else if (strcmp(a, "--setup-allow-host") == 0) {
            if (addAllowHost(setupAllow, argv[++i]) != 0) return 2;
        }
        else if (strcmp(a, "--protect") == 0) [protect addObject:@(argv[++i])];
        else if (a[0] != '-' && !base) base = a;
        else return usage();
    }
    // the test has no network, so without a setup there is nothing for either list of hosts to do
    if (!base || !test || !fix || runs < 1 || runs > 64 || (allow.count + setupAllow.count && !setup)) return usage();
    for (NSString *path in protect) {
        if (!validProtectPath(path.UTF8String)) {
            fprintf(stderr, "forkd: --protect %s must be a path inside the repo\n", path.UTF8String);
            return 2;
        }
    }
    // git apply runs inside the workspace, so it needs the patch's full path
    char patch[PATH_MAX];
    struct stat st;
    if (!realpath(fix, patch) || stat(patch, &st) != 0 || !S_ISREG(st.st_mode) || access(patch, R_OK) != 0) {
        fprintf(stderr, "forkd: can't read --fix %s\n", fix);
        return 2;
    }
    NSString *source = [NSString stringWithFormat:@"check-%d", getpid()];
    NSString *name = setup ? [source stringByAppendingString:@"-1"] : source; // what fork calls it
    NSMutableArray<NSString *> *sandboxes = [@[ testName(name), gradeName(name), name ] mutableCopy];
    if (setup) [sandboxes addObject:source];
    for (NSString *n in sandboxes) {
        if (isDirectory(sandboxDir(n).UTF8String)) {
            fprintf(stderr, "forkd: %s already exists; forkd gc removes what an earlier check left\n", n.UTF8String);
            return 1;
        }
    }
    int result = checkSandbox(source, name, @(base), setup ? @(setup) : nil, allow, setupAllow, @(test), @(patch), protect, runs);
    for (NSString *n in sandboxes) {
        NSString *dir = sandboxDir(n);
        if (isDirectory(dir.UTF8String) && removeTreeLater(dir) != 0) removeTree(dir);
    }
    // their snapshots too: one taken after a setup holds everything it installed
    NSString *snapshots = [forkdHome() stringByAppendingPathComponent:@"snapshots"];
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:snapshots error:nil]) {
        if (![sandboxes containsObject:n.stringByDeletingPathExtension]) continue;
        NSString *dir = snapshotDir(n);
        if (removeTreeLater(dir) != 0) removeTree(dir);
    }
    return result;
}

// forkd tree: a task split across a tree of sandboxes, merged back up with the test at every level (M13-WORKTREES.md).

@interface TreeNode : NSObject
@property NSString *text, *path; // the task line (untrusted: it reaches commands only as FORKD_TASK) and "2-1"
@property NSString *test;        // the line's own test command after "| test:", or nil for --test (untrusted too)
@property NSMutableArray<TreeNode *> *children;
@property (weak) TreeNode *parent;
@property Racer *run;            // name, agent and test results
@property int pending;           // children not finished yet
@property int depth;
@property BOOL passed, stopped;  // a group passed; a group stopped (nothing above it can pass)
@property NSString *outcome;     // a group's state in words
@end
@implementation TreeNode
@end

static TreeNode *treeNode(NSString *text, NSString *path, NSString *name, TreeNode *parent) {
    TreeNode *n = [[TreeNode alloc] init];
    n.text = text;
    n.path = path;
    n.children = [NSMutableArray array];
    n.parent = parent;
    n.depth = parent ? parent.depth + 1 : 0;
    n.run = [[Racer alloc] init];
    n.run.name = name;
    return n;
}

// The tasks file: one task per line, two spaces of indentation per level make a line a child of the one above it;
// blank lines and lines starting with # are skipped. A line may end in "| test: <command>", its own test; the last
// "| test:" in the line is the one that counts. The root (no text) holds the top-level lines. nil and a message on
// stderr when it's malformed.
static TreeNode *parseTasks(NSData *data, NSString *name) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) {
        fprintf(stderr, "forkd: the tasks aren't UTF-8 text\n");
        return nil;
    }
    TreeNode *root = treeNode(@"", @"", name, nil);
    NSMutableArray<TreeNode *> *stack = [NSMutableArray arrayWithObject:root];
    int lineNo = 0, leaves = 0;
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        lineNo++;
        NSString *line = [raw hasSuffix:@"\r"] ? [raw substringToIndex:raw.length - 1] : raw;
        NSUInteger spaces = 0;
        while (spaces < line.length && [line characterAtIndex:spaces] == ' ') spaces++;
        NSString *task = [line substringFromIndex:spaces];
        if (!task.length || [task hasPrefix:@"#"]) continue;
        if ([task hasPrefix:@"\t"]) {
            fprintf(stderr, "forkd: tasks line %d: indent with spaces, not tabs\n", lineNo);
            return nil;
        }
        if ([task rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location != NSNotFound) {
            fprintf(stderr, "forkd: tasks line %d holds a NUL byte\n", lineNo);
            return nil;
        }
        NSUInteger level = spaces / 2 + 1;
        if (spaces % 2 || level > stack.count) {
            fprintf(stderr, "forkd: tasks line %d: indentation must be two spaces per level, one level deeper than the line above at most\n", lineNo);
            return nil;
        }
        if (level > 8) {
            fprintf(stderr, "forkd: tasks line %d: more than 8 levels\n", lineNo);
            return nil;
        }
        NSString *test = nil;
        NSRange marker = [task rangeOfString:@"| test:" options:NSBackwardsSearch];
        if (marker.location != NSNotFound) {
            NSCharacterSet *blank = NSCharacterSet.whitespaceCharacterSet;
            test = [[task substringFromIndex:NSMaxRange(marker)] stringByTrimmingCharactersInSet:blank];
            task = [[task substringToIndex:marker.location] stringByTrimmingCharactersInSet:blank];
            if (!test.length || !task.length) {
                fprintf(stderr, "forkd: tasks line %d: \"| test:\" needs a task before it and a command after it\n", lineNo);
                return nil;
            }
        }
        [stack removeObjectsInRange:NSMakeRange(level, stack.count - level)];
        TreeNode *parent = stack.lastObject;
        NSString *path = [NSString stringWithFormat:@"%@%s%lu", parent.path, parent.path.length ? "-" : "", (unsigned long)parent.children.count + 1];
        TreeNode *node = treeNode(task, path, [NSString stringWithFormat:@"%@-%@", name, path], parent);
        node.test = test;
        [parent.children addObject:node];
        [stack addObject:node];
    }
    NSMutableArray<TreeNode *> *all = [NSMutableArray arrayWithObject:root];
    for (NSUInteger i = 0; i < all.count; i++) {
        [all addObjectsFromArray:all[i].children];
        if (i > 0 && !all[i].children.count) leaves++;
    }
    if (!leaves) {
        fprintf(stderr, "forkd: no tasks\n");
        return nil;
    }
    if (leaves > 64) {
        fprintf(stderr, "forkd: %d tasks; at most 64\n", leaves);
        return nil;
    }
    return root;
}

static NSArray<TreeNode *> *treeNodes(TreeNode *root) {
    NSMutableArray<TreeNode *> *all = [NSMutableArray arrayWithObject:root];
    for (NSUInteger i = 0; i < all.count; i++) [all addObjectsFromArray:all[i].children];
    return all;
}

// task text for the terminal: control characters shown as ?, cut to fit
static NSString *taskForDisplay(NSString *text) {
    return text.length > 60 ? [printable([text substringToIndex:60]) stringByAppendingString:@"..."] : printable(text);
}

@interface TreeRun : NSObject
@property NSString *agent, *test, *resolve;
@property NSArray<NSString *> *protect;
@property int agentTimeout, testTimeout, expectPasses; // expectPasses is --test's count, not a node's own test's
@property dispatch_semaphore_t agentSlots, testSlots;
@end
@implementation TreeRun
@end

// whether a conflicted file still holds git's markers
static BOOL hasMarkers(NSString *file) {
    NSString *text = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"<<<<<<< "] || [line hasPrefix:@">>>>>>> "] || [line isEqualToString:@"======="]) return YES;
    }
    return NO;
}

static BOOL nodeOK(TreeNode *n) {
    return n.children.count ? n.passed : [n.run.test isEqualToString:@"passed"];
}

// A group whose children are all finished: merge them in, in file order, then test, with the group's own test when its
// line has one, else --test. A conflict stops it, and so does its own test failing. With --test, a failure stops it
// only when every child passed its own test (the merge broke something); when a child was already failing, the
// failure isn't new and the group goes on upward, so the levels above, and finally the root, decide. --resolve gets
// one attempt at a conflict, at a failure that stops the group, and at a failing root.
static void runGroup(TreeNode *g, TreeRun *t) {
    NSString *name = g.run.name, *logs = [sandboxDir(name) stringByAppendingPathComponent:@"race"];
    [NSFileManager.defaultManager createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    for (TreeNode *c in g.children) {
        if (c.children.count && c.stopped) {
            g.stopped = YES;
            g.outcome = [NSString stringWithFormat:@"not merged: %@ stopped", c.run.name];
            raceSay([NSString stringWithFormat:@"%@: %@", name, g.outcome]);
            return;
        }
    }
    NSMutableArray<NSString *> *conflicted = [NSMutableArray array];
    BOOL conflict = NO;
    for (TreeNode *c in g.children) {
        NSString *log = [logs stringByAppendingPathComponent:[NSString stringWithFormat:@"merge-%@.log", c.run.name]];
        int rc = forkdRun(@[ @"merge", gradeName(c.run.name) ], log, 600);
        NSString *out = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil] ?: @"";
        if (rc == 0) continue;
        if (rc != 1 || ![out containsString:@"CONFLICT ("]) {
            g.stopped = YES;
            g.outcome = [NSString stringWithFormat:@"merging %@ failed (race/merge-%@.log)", c.run.name, c.run.name];
            raceSay([NSString stringWithFormat:@"%@: %@", name, g.outcome]);
            return;
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
            NSString *l = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([l hasPrefix:@"CONFLICT ("]) [lines addObject:l];
        }
        if (!t.resolve) {
            g.stopped = YES;
            g.outcome = [NSString stringWithFormat:@"conflict merging %@: %@", c.run.name, [lines componentsJoinedByString:@"; "]];
            raceSay([NSString stringWithFormat:@"%@: %@", name, g.outcome]);
            return;
        }
        conflict = YES;
        raceSay([NSString stringWithFormat:@"%@: conflict merging %@, merged with markers for --resolve: %@", name, c.run.name, [lines componentsJoinedByString:@"; "]]);
        forkdRun(@[ @"merge", gradeName(c.run.name), @"--markers" ], [logs stringByAppendingPathComponent:[NSString stringWithFormat:@"merge-%@-markers.log", c.run.name]], 600);
        for (NSString *l in lines) {
            NSRange in = [l rangeOfString:@"Merge conflict in "];
            if (in.location != NSNotFound) [conflicted addObject:[l substringFromIndex:NSMaxRange(in)]];
        }
    }
    raceSay([NSString stringWithFormat:@"%@: merged %lu", name, (unsigned long)g.children.count]);
    BOOL ownTest = g.test != nil;
    NSString *test = g.test ?: t.test;
    int expect = ownTest ? 0 : t.expectPasses;
    BOOL childrenOK = YES;
    for (TreeNode *c in g.children) childrenOK = childrenOK && nodeOK(c);
    if (!conflict) {
        agentThenTest(g.run, nil, nil, nil, 0, @"test", test, t.testTimeout, t.protect, expect, t.agentSlots, t.testSlots);
        if ([g.run.test isEqualToString:@"passed"]) {
            g.passed = YES;
            g.outcome = @"merged, test passed";
            return;
        }
        if (!ownTest && !childrenOK && g.parent) {
            g.outcome = [NSString stringWithFormat:@"merged, %@ (a child was already failing; going on up)", [@"test " stringByAppendingString:outcomeWords(g.run.test)]];
            return;
        }
    }
    NSString *why = conflict ? @"conflict" : @"test";
    if (!t.resolve) {
        g.stopped = YES;
        g.outcome = ownTest     ? [NSString stringWithFormat:@"stopped: its own %@ after merging", [@"test " stringByAppendingString:outcomeWords(g.run.test)]]
                  : g.parent    ? [NSString stringWithFormat:@"stopped: its children passed, the %@ after merging them", [@"test " stringByAppendingString:outcomeWords(g.run.test)]]
                                : [@"merged, " stringByAppendingString:[@"test " stringByAppendingString:outcomeWords(g.run.test)]];
        raceSay([NSString stringWithFormat:@"%@: %@", name, g.outcome]);
        return;
    }
    agentThenTest(g.run, @"resolve", t.resolve, @[ [@"FORKD_RESOLVE=" stringByAppendingString:why], [@"FORKD_TASK=" stringByAppendingString:g.text],
                                                   [@"FORKD_TASK_PATH=" stringByAppendingString:g.path] ],
                  t.agentTimeout, @"test-after-resolve", test, t.testTimeout, t.protect, expect, t.agentSlots, t.testSlots);
    NSString *workspace = [sandboxDir(gradeName(name)) stringByAppendingPathComponent:@"workspace"];
    NSMutableArray<NSString *> *marked = [NSMutableArray array];
    for (NSString *file in conflicted) {
        if (hasMarkers([workspace stringByAppendingPathComponent:file])) [marked addObject:file];
    }
    // after resolving, the test is judged as it would have been without a conflict: with --test, a failure only stops
    // the group when every child passed, or at the root
    g.passed = [g.run.test isEqualToString:@"passed"] && !marked.count;
    BOOL goesOn = !g.passed && !marked.count && !ownTest && !childrenOK && g.parent;
    g.stopped = !g.passed && !goesOn;
    g.outcome = g.passed ? [NSString stringWithFormat:@"resolved (%@), test passed", why]
              : marked.count ? [NSString stringWithFormat:@"stopped: conflict markers left in %@ after --resolve", [marked componentsJoinedByString:@", "]]
              : goesOn ? [NSString stringWithFormat:@"resolved (%@), %@ (a child was already failing; going on up)", why, [@"test " stringByAppendingString:outcomeWords(g.run.test)]]
                       : [NSString stringWithFormat:@"stopped: %@ after --resolve (%@)", [@"test " stringByAppendingString:outcomeWords(g.run.test)], why];
    raceSay([NSString stringWithFormat:@"%@: %@", name, g.outcome]);
}

// a node is finished: when it was its group's last, the group runs, and so on upward
static void treeFinished(TreeNode *n, TreeRun *t) {
    TreeNode *g = n.parent;
    if (!g) return;
    BOOL last;
    @synchronized(g) {
        last = --g.pending == 0;
    }
    if (!last) return;
    runGroup(g, t);
    treeFinished(g, t);
}

static void printTree(TreeNode *n) {
    NSString *label = [[@"" stringByPaddingToLength:n.depth * 2 withString:@" " startingAtIndex:0] stringByAppendingString:n.run.name];
    NSString *state;
    if (n.children.count) {
        state = n.outcome ?: @"not run";
    } else {
        Racer *r = n.run;
        NSString *agent = [r.agent hasPrefix:@"exit "] ? [NSString stringWithFormat:@"%@, %.0f s", r.agent, r.agentSeconds] : outcomeWords(r.agent);
        state = [NSString stringWithFormat:@"agent %@, test %@, +%d -%d", agent, outcomeWords(r.test), r.added, r.removed];
    }
    NSString *task = n.text.length ? [NSString stringWithFormat:@"   \"%@\"", taskForDisplay(n.text)] : @"";
    if (n.test) task = [task stringByAppendingFormat:@" (test: \"%@\")", taskForDisplay(n.test)];
    printf("%-22s %s%s\n", label.UTF8String, state.UTF8String, task.UTF8String);
    for (TreeNode *c in n.children) printTree(c);
}

static int cmdTree(int argc, char *argv[]) {
    const char *base = NULL, *tasks = NULL, *agent = NULL, *test = NULL, *resolve = NULL, *setup = NULL, *name = "tree";
    int jobs = defaultAgentJobs(), testJobs = defaultTestJobs(), agentTimeout = 1800, testTimeout = 600, expect = 0;
    NSMutableArray<NSString *> *allow = [NSMutableArray array], *secrets = [NSMutableArray array], *protect = [NSMutableArray array];
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!v && a[0] == '-') return usage();
        if (strcmp(a, "--tasks") == 0) tasks = argv[++i];
        else if (strcmp(a, "--agent") == 0) agent = argv[++i];
        else if (strcmp(a, "--test") == 0) test = argv[++i];
        else if (strcmp(a, "--resolve") == 0) resolve = argv[++i];
        else if (strcmp(a, "--setup") == 0) setup = argv[++i];
        else if (strcmp(a, "--name") == 0) name = argv[++i];
        else if (strcmp(a, "--jobs") == 0) jobs = atoi(argv[++i]);
        else if (strcmp(a, "--test-jobs") == 0) testJobs = atoi(argv[++i]);
        else if (strcmp(a, "--agent-timeout") == 0) agentTimeout = atoi(argv[++i]);
        else if (strcmp(a, "--test-timeout") == 0) testTimeout = atoi(argv[++i]);
        else if (strcmp(a, "--expect-passes") == 0) {
            if (!(expect = wholeNumber(argv[++i]))) return usage();
        }
        else if (strcmp(a, "--allow-host") == 0) [allow addObject:@(argv[++i])];
        else if (strcmp(a, "--secret") == 0) [secrets addObject:@(argv[++i])];
        else if (strcmp(a, "--protect") == 0) [protect addObject:@(argv[++i])];
        else if (a[0] != '-' && !base) base = a;
        else return usage();
    }
    if (!base || !tasks || !agent || !test || jobs < 1 || testJobs < 1 || agentTimeout < 1 || testTimeout < 1 || !validName(name)) return usage();
    for (NSString *path in protect) {
        if (!validProtectPath(path.UTF8String)) {
            fprintf(stderr, "forkd: --protect %s must be a path inside the repo\n", path.UTF8String);
            return 2;
        }
    }
    NSData *data = strcmp(tasks, "-") == 0 ? [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFile] : [NSData dataWithContentsOfFile:@(tasks)];
    if (!data) {
        fprintf(stderr, "forkd: can't read %s\n", tasks);
        return 2;
    }
    TreeNode *root = parseTasks(data, @(name));
    if (!root) return 2;
    NSArray<TreeNode *> *all = treeNodes(root);
    NSString *setupCheckpoint = [NSString stringWithFormat:@"%s-setup", name];
    NSMutableArray<NSString *> *taken = [NSMutableArray array];
    for (TreeNode *n in all) {
        for (NSString *wanted in @[ n.run.name, gradeName(n.run.name), testName(n.run.name) ]) {
            if (isDirectory(sandboxDir(wanted).UTF8String) || isDirectory(snapshotDir(wanted).UTF8String)) [taken addObject:wanted];
        }
    }
    if (setup && (isDirectory(sandboxDir(setupCheckpoint).UTF8String) || isDirectory(snapshotDir(setupCheckpoint).UTF8String))) [taken addObject:setupCheckpoint];
    if (taken.count) {
        fprintf(stderr, "forkd: %s already exist%s; pick another --name\n", [taken componentsJoinedByString:@", "].UTF8String, taken.count == 1 ? "s" : "");
        return 2;
    }

    NSString *treeLog = [forkdHome() stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp/tree-%d.log", getpid()]];
    [NSFileManager.defaultManager createDirectoryAtPath:treeLog.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL (^step)(NSString *, NSArray<NSString *> *, int) = ^BOOL(NSString *what, NSArray<NSString *> *args, int timeout) {
        int rc = forkdRun(args, treeLog, timeout);
        if (rc == 0) return YES;
        fprintf(stderr, "forkd: tree: %s failed (%s):\n%s", what.UTF8String, rc == -2 ? "timed out" : "exit status",
                [NSString stringWithContentsOfFile:treeLog encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "");
        return NO;
    };
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    NSMutableArray<NSString *> *createArgs = [NSMutableArray arrayWithObjects:@"create", @(base), @"--name", @(name), nil];
    for (NSString *h in allow) [createArgs addObjectsFromArray:@[ @"--allow-host", h ]];
    for (NSString *sec in secrets) [createArgs addObjectsFromArray:@[ @"--secret", sec ]];
    if (!step(@"creating the root sandbox", createArgs, 900)) return 1;
    if (setup) {
        struct timespec s;
        clock_gettime(CLOCK_MONOTONIC, &s);
        if (!step(@"the setup command", @[ @"run", @(name), @"--", @"sh", @"-c", @(setup) ], agentTimeout)) return 1;
        // the root's diff, and so `merge <root>`, then starts after the setup, so what setup changed never reaches the repo
        if (!step(@"checkpointing the setup", @[ @"checkpoint", @(name), @"--name", setupCheckpoint ], 900)) return 1;
        NSString *meta = [NSString stringWithContentsOfFile:[sandboxDir(@(name)) stringByAppendingPathComponent:@"meta"] encoding:NSUTF8StringEncoding error:nil];
        NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:[@"snapshot=" stringByAppendingString:setupCheckpoint]];
        for (NSString *line in [meta componentsSeparatedByString:@"\n"]) {
            if (line.length && ![line hasPrefix:@"snapshot="]) [lines addObject:line];
        }
        writeMeta(sandboxDir(@(name)), [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"]);
        raceSay([NSString stringWithFormat:@"setup done in %.0f s", msSince(s) / 1000]);
    }
    if (!canGrade(originalOf(sandboxDir(@(name))), protect)) return 1;
    for (TreeNode *g in all) {
        if (!g.children.count) continue;
        NSMutableArray *forkArgs = [@[ @"fork", g.run.name, @"-n", [NSString stringWithFormat:@"%lu", (unsigned long)g.children.count] ] mutableCopy];
        for (NSString *sec in secrets) [forkArgs addObjectsFromArray:@[ @"--secret", sec ]];
        if (!step([NSString stringWithFormat:@"forking %@", g.run.name], forkArgs, 900)) return 1;
        g.pending = (int)g.children.count;
    }
    NSArray<TreeNode *> *leaves = [all filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"children.@count == 0"]];
    raceSay([NSString stringWithFormat:@"%lu sandboxes ready in %.1f s; %lu tasks, up to %d agents and %d tests at a time", (unsigned long)all.count,
                                       msSince(start) / 1000, (unsigned long)leaves.count, jobs, testJobs]);

    TreeRun *t = [[TreeRun alloc] init];
    t.agent = @(agent);
    t.test = @(test);
    t.resolve = resolve ? @(resolve) : nil;
    t.protect = protect;
    t.agentTimeout = agentTimeout;
    t.testTimeout = testTimeout;
    t.expectPasses = expect;
    t.agentSlots = dispatch_semaphore_create(jobs);
    t.testSlots = dispatch_semaphore_create(testJobs);
    dispatch_group_t group = dispatch_group_create();
    for (TreeNode *leaf in leaves) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            agentThenTest(leaf.run, @"agent", t.agent, @[ [@"FORKD_TASK=" stringByAppendingString:leaf.text], [@"FORKD_TASK_PATH=" stringByAppendingString:leaf.path] ],
                          t.agentTimeout, @"test", leaf.test ?: t.test, t.testTimeout, t.protect, leaf.test ? 0 : t.expectPasses,
                          t.agentSlots, t.testSlots);
            treeFinished(leaf, t);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    unlink(treeLog.UTF8String);

    for (TreeNode *n in all) diffStats(n.run);
    printf("\ntree finished in %.0f s:\n\n", msSince(start) / 1000);
    printTree(root);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (TreeNode *n in all.reverseObjectEnumerator) [names addObject:n.run.name];
    if (setup) [names addObject:setupCheckpoint];
    if (root.passed) {
        printf("\n%s passed. Its diff: forkd diff %s.grade\nmerge it with: forkd merge %s.grade\n", name, name, name);
    } else {
        printf("\n%s didn't pass. Logs are in each sandbox's race/ folder under %s\n", name, [forkdHome() stringByAppendingPathComponent:@"sandboxes"].UTF8String);
    }
    printf("remove them all with: forkd rm %s\n", rmList(names).UTF8String);
    return root.passed ? 0 : 1;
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
        if (isSandbox && lockSandbox(name, "rm") < 0) {
            failed++;
            continue;
        }
        char reply[16];
        int sock = isSandbox ? askDaemon("stop", name, reply) : -1;
        if (sock >= 0) close(sock);
        mark("stopped");
        if (isSandbox && readMeta(sandbox, @"secrets")) {
            // no daemon means nothing in memory to drop; any other answer than ok means the secrets may still be held
            NSString *dropped = daemonLine([NSString stringWithFormat:@"secretdrop %s\t", name]);
            if (dropped && ![dropped isEqualToString:@"ok"]) {
                fprintf(stderr, "forkd: the daemon did not drop %s's secrets (%s); they stay in its memory until it restarts\n", name, dropped.UTF8String);
                failed++;
            }
        }
        NSString *doomed = isSandbox ? sandbox : snapshot;
        if (removeTreeLater(doomed) != 0 && removeTree(doomed) != 0) {
            failed++;
            continue;
        }
        mark("removed");
        printf("removed %s %s\n", isSandbox ? "sandbox" : "checkpoint", name);
    }
    printMarks();
    if (named == 0) return usage();
    return failed ? 1 : 0;
}

static int cmdGc(int argc, char *argv[]) {
    BOOL dryRun = argc == 2 && strcmp(argv[1], "--dry-run") == 0;
    if (argc > 2 || (argc == 2 && !dryRun)) return usage();

    int removed = 0;
    // test sandboxes whose race or tree died before deleting them; first, so what only they used goes too
    NSMutableSet *leftovers = [NSMutableSet set];
    for (NSString *name in listNames(@"sandboxes")) {
        pid_t pid = readMeta(sandboxDir(name), @"testpid").intValue;
        if (pid <= 0 || kill(pid, 0) == 0 || errno == EPERM) continue;
        if (!dryRun) {
            char reply[16];
            int sock = askDaemon("stop", name.UTF8String, reply);
            if (sock >= 0) close(sock);
            // with its VM stopped, a client the dead process left behind is on its way out; any other holder keeps it
            if ((sock < 0 || strcmp(reply, "ok") != 0) && lockSandbox(name.UTF8String, "gc") < 0) continue;
            if (removeTree(sandboxDir(name)) != 0) continue;
        }
        [leftovers addObject:name];
        printf("%s test sandbox %s\n", dryRun ? "would remove" : "removed", name.UTF8String);
        removed++;
    }

    NSMutableSet *inUse = [NSMutableSet set];
    for (NSString *name in listNames(@"sandboxes")) {
        if ([leftovers containsObject:name]) continue;
        NSString *snapshot = readMeta(sandboxDir(name), @"snapshot");
        if (snapshot) [inUse addObject:snapshot];
    }

    for (NSString *name in listNames(@"snapshots")) {
        if ([inUse containsObject:name] || [readMeta(snapshotDir(name), @"checkpoint") isEqualToString:@"1"]) continue;
        if (!dryRun && removeTree(snapshotDir(name)) != 0) continue;
        printf("%s snapshot %s\n", dryRun ? "would remove" : "removed", name.UTF8String);
        removed++;
    }

    NSMutableSet *depsInUse = [NSMutableSet set];
    for (NSString *name in listNames(@"sandboxes")) {
        if ([leftovers containsObject:name]) continue;
        NSString *key = readMeta(sandboxDir(name), @"deps");
        if (key) [depsInUse addObject:key];
    }
    for (NSString *name in listNames(@"snapshots")) {
        NSString *key = readMeta(snapshotDir(name), @"deps");
        if (key) [depsInUse addObject:key];
    }
    for (NSString *key in listNames(@"deps")) {
        if ([depsInUse containsObject:key] || !isDirectory(depsDir(key).UTF8String)) continue;
        if (!dryRun && removeTree(depsDir(key)) != 0) continue;
        printf("%s dependency image %s\n", dryRun ? "would remove" : "removed", key.UTF8String);
        removed++;
    }

    BOOL diffing = NO; // a running diff borrows the store's objects
    for (NSString *entry in listNames(@"tmp")) {
        if ([entry hasPrefix:@"diff-"] && kill([entry substringFromIndex:5].intValue, 0) == 0) diffing = YES;
    }
    NSString *gitStore = [forkdHome() stringByAppendingPathComponent:@"git"];
    if (!diffing && isDirectory(gitStore.UTF8String) && (dryRun || removeTree(gitStore) == 0)) {
        printf("%s create's git objects\n", dryRun ? "would remove" : "removed");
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

// ---- secrets: the CA, per-host leaf certificates, and the daemon's in-memory registry ----

static NSString *caDir(void) {
    return [forkdHome() stringByAppendingPathComponent:@"ca"];
}

static int opensslIn(NSString *dir, NSArray<NSString *> *args) {
    char *argv[args.count + 2];
    argv[0] = "/usr/bin/openssl";
    for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = (char *)args[i].UTF8String;
    argv[args.count + 1] = NULL;
    return runIn(dir, argv, NULL, YES);
}

// The CA is made once, in a scratch directory that is renamed into place, so two forkd processes racing to make it
// end up with one. The key is 0600 inside a 0700 directory under FORKD_HOME; no sandbox or workspace path reaches it.
static BOOL ensureCA(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = caDir();
    if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"ca.key"]] && [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"ca.pem"]]) return YES;
    NSString *scratch = [NSString stringWithFormat:@"%@.new.%d", dir, getpid()];
    [fm removeItemAtPath:scratch error:nil];
    [fm createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions : @0700 } error:nil];
    [@"[req]\ndistinguished_name=dn\nx509_extensions=v3_ca\nprompt=no\n[dn]\nCN=forkd local CA\n[v3_ca]\n"
      "basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n"
        writeToFile:[scratch stringByAppendingPathComponent:@"ca.cnf"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    // RSA and SHA-256 explicitly: LibreSSL's EC keys carry explicit curve parameters that guest OpenSSL rejects, and its
    // default digest is SHA-1
    int rc = opensslIn(scratch, @[ @"req", @"-x509", @"-newkey", @"rsa:3072", @"-sha256", @"-nodes",
                                   @"-keyout", @"ca.key", @"-out", @"ca.pem", @"-days", @"3650", @"-config", @"ca.cnf" ]);
    chmod([scratch stringByAppendingPathComponent:@"ca.key"].UTF8String, 0600);
    chmod([scratch stringByAppendingPathComponent:@"ca.pem"].UTF8String, 0644);
    if (rc != 0) {
        fprintf(stderr, "forkd: couldn't create the CA with /usr/bin/openssl\n");
        [fm removeItemAtPath:scratch error:nil];
        return NO;
    }
    if (rename(scratch.UTF8String, dir.UTF8String) != 0) [fm removeItemAtPath:scratch error:nil];
    return [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"ca.key"]];
}

// The leaf for `host` (a PKCS#12 with its key), made on demand and cached on disk. Only called with a host that
// passed validHostPattern, so it can't hold a slash or a quote.
static NSString *ensureLeafFile(NSString *host) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
    @synchronized (lock) {
        if (!ensureCA()) return nil;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dir = caDir(), *p12 = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"leaf-%@.p12", host]];
        NSDictionary *attrs = [fm attributesOfItemAtPath:p12 error:nil];
        if (attrs && -[attrs.fileModificationDate timeIntervalSinceNow] < 700 * 86400.0) return p12;
        NSString *scratch = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"tmp-%d", getpid()]];
        [fm removeItemAtPath:scratch error:nil];
        [fm createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions : @0700 } error:nil];
        [[NSString stringWithFormat:@"[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=%@\n[v3_leaf]\nbasicConstraints=CA:FALSE\n"
          "keyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%@\nauthorityKeyIdentifier=keyid\n", host, host]
            writeToFile:[scratch stringByAppendingPathComponent:@"leaf.cnf"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
        // RSA, not EC: Security.framework can't import an EC key from a LibreSSL-made PKCS#12 (it aborts)
        int rc = opensslIn(scratch, @[ @"req", @"-new", @"-newkey", @"rsa:2048", @"-nodes",
                                       @"-keyout", @"leaf.key", @"-out", @"leaf.csr", @"-config", @"leaf.cnf" ]);
        if (rc == 0) {
            rc = opensslIn(scratch, @[ @"x509", @"-req", @"-in", @"leaf.csr", @"-CA", [dir stringByAppendingPathComponent:@"ca.pem"],
                                       @"-CAkey", [dir stringByAppendingPathComponent:@"ca.key"], @"-CAserial", [dir stringByAppendingPathComponent:@"ca.srl"],
                                       @"-CAcreateserial", @"-sha256", @"-days", @"825", @"-extfile", @"leaf.cnf", @"-extensions", @"v3_leaf", @"-out", @"leaf.pem" ]);
        }
        if (rc == 0) {
            rc = opensslIn(scratch, @[ @"pkcs12", @"-export", @"-inkey", @"leaf.key", @"-in", @"leaf.pem", @"-out", @"leaf.p12", @"-passout", @"pass:forkd" ]);
        }
        // explicit modes instead of a process-wide umask: the daemon has other threads creating files meanwhile
        if (rc == 0) chmod([scratch stringByAppendingPathComponent:@"leaf.p12"].UTF8String, 0600);
        BOOL moved = rc == 0 && rename([scratch stringByAppendingPathComponent:@"leaf.p12"].UTF8String, p12.UTF8String) == 0;
        [fm removeItemAtPath:scratch error:nil];
        if (!moved) fprintf(stderr, "forkd: couldn't make a certificate for %s\n", host.UTF8String);
        return moved ? p12 : nil;
    }
}

@interface Secret : NSObject
@property(nonatomic, copy) NSString *name, *host, *placeholder, *sandboxId;
@property(nonatomic, copy) NSData *value;
@end

@implementation Secret
@end

// sandbox name -> its secrets. Written on the daemon's main queue, read by proxy threads; nothing else holds a value.
static NSMutableDictionary<NSString *, NSArray<Secret *> *> *secretRegistry;

// Every sandbox that has secrets has a random id in its meta, and its registry entry carries the same id. A sandbox
// created later under the same name has a different id (or none), so it can't inherit a removed sandbox's secrets even
// if the drop at `forkd rm` never arrived.
static NSString *newSecretId(void) {
    unsigned char random[16];
    arc4random_buf(random, sizeof random);
    char *hex = hexEncode(random, sizeof random);
    NSString *id = @(hex);
    free(hex);
    return id;
}

static NSArray<Secret *> *secretsFor(NSString *sandbox) {
    NSArray<Secret *> *secrets;
    @synchronized (secretRegistry) {
        secrets = secretRegistry[sandbox];
    }
    NSString *id = readMeta(sandboxDir(sandbox), @"secretid");
    return id && [id isEqualToString:secrets.firstObject.sandboxId] ? secrets : nil;
}

#define SECRET_MIN_LENGTH 32

// forkd-ph-<random hex>, as long as the value, so swapping one for the other never changes a length (HTTP framing
// stays intact when a response echoes the value back).
static NSString *makePlaceholder(NSUInteger length) {
    NSUInteger digits = length - 9;
    unsigned char random[(digits + 1) / 2];
    arc4random_buf(random, sizeof random);
    char *hex = hexEncode(random, sizeof random);
    NSString *placeholder = [NSString stringWithFormat:@"forkd-ph-%.*s", (int)digits, hex];
    free(hex);
    return placeholder;
}

static BOOL validSecretValue(NSData *value) {
    if (value.length < SECRET_MIN_LENGTH || value.length > 4096) return NO;
    const unsigned char *b = value.bytes;
    for (NSUInteger i = 0; i < value.length; i++) {
        if (b[i] < 0x21 || b[i] > 0x7e) return NO;
    }
    return YES;
}

static BOOL validEnvName(NSString *name) {
    if (name.length == 0 || name.length > 128) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (!(c == '_' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (i > 0 && c >= '0' && c <= '9'))) return NO;
    }
    return YES;
}

static BOOL validSecretHost(NSString *host) {
    return validHostPattern(host.UTF8String) && ![host containsString:@"*"];
}

static NSString *defaultSecretHost(NSString *name) {
    return @{ @"ANTHROPIC_API_KEY" : @"api.anthropic.com", @"OPENAI_API_KEY" : @"api.openai.com" }[name];
}

// Replaces every occurrence of `from` in `data` with `to` (same length, so offsets never move).
static NSData *replaceAll(NSData *data, NSData *from, NSData *to) {
    NSMutableData *out = [data mutableCopy];
    if (from.length == 0 || from.length != to.length) return out;
    unsigned char *base = out.mutableBytes;
    size_t offset = 0;
    while (offset + from.length <= out.length) {
        unsigned char *at = memmem(base + offset, out.length - offset, from.bytes, from.length);
        if (!at) break;
        memcpy(at, to.bytes, to.length);
        offset = (size_t)(at - base) + to.length;
    }
    return out;
}

// One line to the daemon, one line back; nil when no daemon answers.
static NSString *daemonLine(NSString *request) {
    int sock = daemonConnect();
    if (sock < 0) return nil;
    NSString *line = [request stringByAppendingString:@"\n"];
    NSMutableData *reply = [NSMutableData data];
    if (write_all(sock, line.UTF8String, strlen(line.UTF8String)) == 0) {
        char buf[1024];
        ssize_t n;
        while ((n = read(sock, buf, sizeof buf)) > 0) {
            [reply appendBytes:buf length:(NSUInteger)n];
            if (buf[n - 1] == '\n') break;
        }
    }
    close(sock);
    NSString *text = [[NSString alloc] initWithData:reply encoding:NSUTF8StringEncoding] ?: @"";
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

static void replyLine(int client, NSString *text) {
    NSString *line = [text stringByAppendingString:@"\n"];
    write_all(client, line.UTF8String, strlen(line.UTF8String));
    close(client);
}

// Daemon side of the secret verbs. All of them answer on `client` and close it.
static void serveSecret(int client, NSString *verb, NSString *sandbox, NSString *rest) {
    if (!validName(sandbox.UTF8String)) return replyLine(client, @"error\tbad sandbox name");
    if ([verb isEqualToString:@"secretdrop"]) {
        @synchronized (secretRegistry) {
            [secretRegistry removeObjectForKey:sandbox];
        }
        return replyLine(client, @"ok");
    }
    BOOL exists = isDirectory([sandboxDir(sandbox) stringByAppendingPathComponent:@"workspace"].UTF8String);
    if ([verb isEqualToString:@"secret"]) {
        if (!exists) return replyLine(client, @"error\tno such sandbox");
        NSRange tab = [rest rangeOfString:@"\t"];
        NSString *id = tab.location == NSNotFound ? nil : [rest substringToIndex:tab.location];
        if (id.length != 32 || ![id isEqualToString:readMeta(sandboxDir(sandbox), @"secretid")]) return replyLine(client, @"error\tmalformed secret");
        NSMutableArray<Secret *> *made = [NSMutableArray array];
        for (NSString *entry in [[rest substringFromIndex:tab.location + 1] componentsSeparatedByString:@","]) {
            if (entry.length == 0) continue;
            NSArray<NSString *> *parts = [entry componentsSeparatedByString:@":"];
            size_t valueLength = 0;
            unsigned char *raw = parts.count == 3 ? hexDecode(parts[2].UTF8String, parts[2].length, &valueLength) : NULL;
            NSData *value = raw ? [NSData dataWithBytes:raw length:valueLength] : nil;
            if (raw) {
                memset(raw, 0, valueLength);
                free(raw);
            }
            if (!value || !validEnvName(parts[0]) || !validSecretHost(parts[1])) return replyLine(client, @"error\tmalformed secret");
            if (!validSecretValue(value)) {
                return replyLine(client, [NSString stringWithFormat:@"error\t%@ must be %d to 4096 printable characters without spaces", parts[0], SECRET_MIN_LENGTH]);
            }
            if (!ensureLeafFile(parts[1])) return replyLine(client, @"error\tcouldn't make a certificate for the secret's host");
            Secret *secret = [[Secret alloc] init];
            secret.name = parts[0];
            secret.host = parts[1];
            secret.value = value;
            secret.placeholder = makePlaceholder(value.length);
            secret.sandboxId = id;
            [made addObject:secret];
        }
        // Replacement is one value at a time, so a value that contains another would be swapped only in part and
        // leave a fragment of the real key in the guest; refuse the pair instead of picking an order.
        for (Secret *x in made) {
            for (Secret *y in made) {
                if (x != y && memmem(x.value.bytes, x.value.length, y.value.bytes, y.value.length)) {
                    return replyLine(client, [NSString stringWithFormat:@"error\t%@ contains %@: one secret's value must not contain another's", x.name, y.name]);
                }
            }
        }
        @synchronized (secretRegistry) {
            secretRegistry[sandbox] = made;
        }
        return replyLine(client, @"ok");
    }
    if ([verb isEqualToString:@"secretfork"]) {
        NSArray<Secret *> *parents = secretsFor(sandbox);
        NSArray<NSString *> *child = [rest componentsSeparatedByString:@"\t"];
        if (child.count != 3 || !validName(child[0].UTF8String) || !isDirectory([sandboxDir(child[0]) stringByAppendingPathComponent:@"workspace"].UTF8String) ||
            child[1].length != 32 || ![child[1] isEqualToString:readMeta(sandboxDir(child[0]), @"secretid")] || !parents.count ||
            ![parents[0].sandboxId isEqualToString:child[2]]) {
            return replyLine(client, @"none");
        }
        NSMutableArray<Secret *> *made = [NSMutableArray array];
        for (Secret *parent in parents) {
            Secret *secret = [[Secret alloc] init];
            secret.name = parent.name;
            secret.host = parent.host;
            secret.value = parent.value;
            secret.placeholder = makePlaceholder(parent.value.length);
            secret.sandboxId = child[1];
            [made addObject:secret];
        }
        @synchronized (secretRegistry) {
            secretRegistry[child[0]] = made;
        }
        return replyLine(client, @"ok");
    }
    if (![verb isEqualToString:@"swap"]) return replyLine(client, @"error\tbad request");
    // swap: replace every registered value in each hex-encoded string with its placeholder
    NSArray<Secret *> *secrets = secretsFor(sandbox);
    if (!secrets.count) {
        return replyLine(client, @"error\tthis sandbox's secrets aren't registered with the running daemon (did it restart?); create the sandbox again with --secret");
    }
    NSMutableString *out = [NSMutableString stringWithString:@"ok\t"];
    NSArray<NSString *> *items = [rest componentsSeparatedByString:@","];
    for (NSUInteger i = 0; i < items.count; i++) {
        size_t length = 0;
        unsigned char *raw = hexDecode(items[i].UTF8String, items[i].length, &length);
        if (!raw) return replyLine(client, @"error\tmalformed swap request");
        NSData *data = [NSData dataWithBytes:raw length:length];
        free(raw);
        for (Secret *secret in secrets) data = replaceAll(data, secret.value, [secret.placeholder dataUsingEncoding:NSASCIIStringEncoding]);
        char *hex = hexEncode(data.bytes, data.length);
        [out appendFormat:@"%s%s", i ? "," : "", hex];
        free(hex);
    }
    [out appendString:@"\t"];
    for (NSUInteger i = 0; i < secrets.count; i++) [out appendFormat:@"%s%@=%@", i ? "," : "", secrets[i].name, secrets[i].placeholder];
    replyLine(client, out);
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
        if ([pattern isEqualToString:@"*"]) {
            return YES;
        } else if ([pattern hasPrefix:@"*."]) {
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

@interface ProxyListener : NSObject <VZVirtioSocketListenerDelegate>
@property(nonatomic, copy) NSArray<NSString *> *allow;
@property(nonatomic, copy) NSString *logPath;
@property(nonatomic, strong) VZVirtioSocketListener *listener;
@property(nonatomic, strong) NSMutableArray<NSArray *> *tunnels;
@end

static void setProxyAllow(ProxyListener *proxy, NSArray<NSString *> *allow) {
    @synchronized (proxy) {
        proxy.allow = allow;
        for (NSArray *tunnel in proxy.tunnels) {
            if (hostAllowed(tunnel[0], allow)) continue;
            shutdown([tunnel[1] intValue], SHUT_RDWR);
            shutdown([tunnel[2] intValue], SHUT_RDWR);
            appendNetworkLog(proxy.logPath, [NSString stringWithFormat:@"closed %@:%@ (no longer in allowlist)", tunnel[0], tunnel[3]]);
        }
    }
}

#define HTTP_HEAD_MAX 65536

// FORKD_HTTP_CACHE=host:port, read once in main(); NULL when unset.
static const char *httpCacheHost, *httpCachePort;

// Turns "METHOD http://host[:port]/path HTTP/1.x" plus its headers into origin-form for the upstream. Host is
// rewritten to the checked host so a forged Host header can't pick a different site on the same address.
// *bodyLength gets the Content-Length (0 if absent), or -1 when the proxy and the server could disagree on where the
// request ends: the upstream connection is reused for the next request, so a body the server reads differently
// would let a second, unchecked request ride inside it.
static BOOL parsePlainHTTP(char *request, char *end, char *host, size_t hostCap, unsigned *port, char *out, size_t cap,
                           size_t *outLength, long long *bodyLength, BOOL absoluteForm) {
    char method[16], url[8192], minor[2];
    if (sscanf(request, "%15[A-Z] %8191s HTTP/1.%1[01]", method, url, minor) != 3 || strncasecmp(url, "http://", 7) != 0) return NO;
    char *authority = url + 7;
    size_t authorityLength = strcspn(authority, "/?");
    char *rest = authority + authorityLength;
    if (authorityLength == 0 || authorityLength >= 300 || memchr(authority, '@', authorityLength)) return NO;
    char hostPort[300];
    memcpy(hostPort, authority, authorityLength);
    hostPort[authorityLength] = '\0';
    char *colon = strchr(hostPort, ':');
    *port = 80;
    if (colon) {
        *colon = '\0';
        char *tail;
        long value = strtol(colon + 1, &tail, 10);
        if (colon[1] == '\0' || *tail || value < 1 || value > 65535) return NO;
        *port = (unsigned)value;
    }
    if (strlen(hostPort) >= hostCap) return NO;
    strcpy(host, hostPort);

    *bodyLength = 0;
    BOOL sawLength = NO, closeAfter = NO;
    // A cache serves a request only in absolute form, since it has no other way to know the origin.
    int n = absoluteForm ? snprintf(out, cap, "%s http://%s%s%s HTTP/1.%s\r\n", method, host, rest[0] == '/' ? "" : "/", rest, minor)
                         : snprintf(out, cap, "%s %s%s HTTP/1.%s\r\n", method, rest[0] == '/' ? "" : "/", rest, minor);
    char *line = strstr(request, "\r\n") + 2;
    while (n > 0 && (size_t)n < cap && line < end + 2) {
        char *eol = strstr(line, "\r\n");
        if (*line == ' ' || *line == '\t') return NO;
        // Servers differ on a bare CR or LF and on "Name :", so a header one would read and another skip is refused.
        size_t nameLength = strcspn(line, ": \t\r\n");
        if (nameLength == 0 || line[nameLength] != ':' || memchr(line, '\n', eol - line) || memchr(line, '\r', eol - line) ||
            strncasecmp(line, "transfer-encoding:", 18) == 0) {
            *bodyLength = -1;
        } else if (strncasecmp(line, "content-length:", 15) == 0) {
            char *digits = line + 15 + strspn(line + 15, " \t");
            char *digitsEnd = digits + strspn(digits, "0123456789");
            if (sawLength || digitsEnd == digits || digitsEnd - digits > 15 || digitsEnd + strspn(digitsEnd, " \t") != eol) {
                *bodyLength = -1;
            } else if (*bodyLength == 0) {
                *bodyLength = strtoll(digits, NULL, 10);
            }
            sawLength = YES;
        } else if (strncasecmp(line, "connection:", 11) == 0) {
            // A client that asks for close may read the response until EOF, so the server has to close.
            for (char *p = line + 11; p + 5 <= eol; p++) closeAfter |= strncasecmp(p, "close", 5) == 0;
        }
        if (strncasecmp(line, "host:", 5) != 0 && strncasecmp(line, "connection:", 11) != 0 &&
            strncasecmp(line, "proxy-connection:", 17) != 0 && strncasecmp(line, "proxy-authorization:", 20) != 0) {
            n += snprintf(out + n, cap - n, "%.*s\r\n", (int)(eol - line), line);
        }
        line = eol + 2;
    }
    if (n > 0 && (size_t)n < cap) n += snprintf(out + n, cap - n, "Host: %s\r\n%s\r\n", host, closeAfter ? "Connection: close\r\n" : "");
    if (n <= 0 || (size_t)n >= cap) return NO;
    *outLength = (size_t)n;
    return YES;
}

// Reads from the client until buf (NUL-terminated at *length) holds a whole request head, keeping any bytes after it.
// Returns the head's "\r\n\r\n", or NULL on EOF or when the head would pass HTTP_HEAD_MAX.
static char *readHead(int fd, char *buf, size_t *length) {
    char *end = strstr(buf, "\r\n\r\n");
    while (!end && *length < HTTP_HEAD_MAX - 1) {
        ssize_t n = read(fd, buf + *length, HTTP_HEAD_MAX - 1 - *length);
        if (n <= 0) return NULL;
        *length += (size_t)n;
        buf[*length] = '\0';
        end = strstr(buf, "\r\n\r\n");
    }
    return end;
}

// Plain HTTP on one client connection keeps one upstream connection while the requests stay on `host`, so apt
// doesn't pay a TCP handshake and slow start per file. Each request is parsed and forwarded with exactly its
// Content-Length of body; responses are copied back unparsed. A request for another host, or one that doesn't parse,
// ends the connection once the server has answered the earlier ones, and the client retries it on a new connection
// that goes through every check again.
static void relayHTTP(int fd, int upstream, const char *host, char *request, size_t length, NSString *logPath, BOOL viaCache) {
    dispatch_semaphore_t responsesDone = dispatch_semaphore_create(0);
    [[[NSThread alloc] initWithBlock:^{
        char buf[16384];
        ssize_t n;
        while ((n = read(upstream, buf, sizeof buf)) > 0 && write_all(fd, buf, (size_t)n) == 0) {}
        // Wakes the request loop below, which may be blocked reading the client.
        shutdown(fd, SHUT_RDWR);
        dispatch_semaphore_signal(responsesDone);
    }] start];

    char rewritten[HTTP_HEAD_MAX + 512];
    BOOL refused = NO;
    for (;;) {
        char *end = readHead(fd, request, &length);
        char next[256] = "";
        unsigned port = 0;
        size_t rewrittenLength = 0;
        long long bodyLength = 0;
        if (!end) {
            refused = length >= HTTP_HEAD_MAX - 1;
            if (refused) appendNetworkLog(logPath, @"blocked (request) (oversized request on a kept-alive connection)");
            break;
        }
        if (!parsePlainHTTP(request, end, next, sizeof next, &port, rewritten, sizeof rewritten, &rewrittenLength, &bodyLength, viaCache) ||
            bodyLength < 0 || port != 80 || strcasecmp(next, host) != 0) {
            refused = YES;
            appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@:%u (not %s:80, or malformed, on a kept-alive connection; the client must reconnect)",
                                       @(next).lowercaseString, port, host]);
            break;
        }
        char *body = end + 4;
        size_t buffered = (size_t)(request + length - body);
        size_t fromBuffer = (long long)buffered < bodyLength ? buffered : (size_t)bodyLength;
        if (write_all(upstream, rewritten, rewrittenLength) != 0 || write_all(upstream, body, fromBuffer) != 0) break;
        bodyLength -= (long long)fromBuffer;
        length = buffered - fromBuffer;
        memmove(request, body + fromBuffer, length);
        request[length] = '\0';
        while (bodyLength > 0) {
            ssize_t n = read(fd, rewritten, bodyLength < (long long)sizeof rewritten ? (size_t)bodyLength : sizeof rewritten);
            if (n <= 0 || write_all(upstream, rewritten, (size_t)n) != 0) break;
            bodyLength -= n;
        }
        if (bodyLength > 0) break;
    }
    // Half-close so the server finishes the responses already asked for and then closes. After a refused request the
    // client is waiting to retry, so don't wait long on a server that keeps the connection open anyway.
    shutdown(upstream, SHUT_WR);
    dispatch_time_t limit = refused ? dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC) : DISPATCH_TIME_FOREVER;
    if (dispatch_semaphore_wait(responsesDone, limit) != 0) {
        shutdown(upstream, SHUT_RDWR);
        dispatch_semaphore_wait(responsesDone, DISPATCH_TIME_FOREVER);
    }
}

// ---- TLS termination for hosts that have a secret ----
//
// Network.framework, not SecureTransport: SecureTransport is deprecated and Network.framework can both serve TLS
// (from a listener) and verify an upstream server with the system trust store. Network.framework can't serve TLS on
// an fd we already hold, so each terminated CONNECT gets a one-shot listener on 127.0.0.1: the guest's bytes are
// relayed to it, and it hands back decrypted bytes through blocking wrappers (below), so the HTTP code reads like
// relayHTTP's.

static dispatch_queue_t nwQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("forkd.tls", DISPATCH_QUEUE_CONCURRENT); });
    return queue;
}

#ifdef FORKD_TESTING
// Test builds only (the shipped binary has none of this): FORKD_TEST_UPSTREAM=port sends every terminated host to
// 127.0.0.1:port, and FORKD_TEST_CA=file is the only CA trusted for it.
static SecCertificateRef testAnchor(void) {
    static SecCertificateRef anchor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *path = getenv("FORKD_TEST_CA");
        NSString *pem = path ? [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:nil] : nil;
        NSArray *lines = [pem componentsSeparatedByString:@"\n"];
        NSMutableString *b64 = [NSMutableString string];
        for (NSString *line in lines) {
            if (![line hasPrefix:@"-----"]) [b64 appendString:line];
        }
        NSData *der = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        if (der) anchor = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    });
    return anchor;
}
#endif

static sec_identity_t leafIdentity(NSString *host) {
    static NSMutableDictionary<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    @synchronized (cache) {
        id cached = cache[host];
        if (cached) return cached;
        NSString *p12 = ensureLeafFile(host);
        NSData *data = p12 ? [NSData dataWithContentsOfFile:p12] : nil;
        if (!data) return nil;
        CFArrayRef items = NULL;
        NSDictionary *options = @{ (__bridge id)kSecImportExportPassphrase : @"forkd", (__bridge id)kSecImportToMemoryOnly : @YES };
        if (SecPKCS12Import((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options, &items) != errSecSuccess || !items || CFArrayGetCount(items) < 1) {
            if (items) CFRelease(items);
            return nil;
        }
        NSDictionary *item = (__bridge NSDictionary *)CFArrayGetValueAtIndex(items, 0);
        sec_identity_t identity = sec_identity_create((__bridge SecIdentityRef)item[(__bridge id)kSecImportItemIdentity]);
        CFRelease(items);
        if (identity) cache[host] = identity;
        return identity;
    }
}

// Blocking receive: the next bytes, or nil at end of stream or on error.
static NSData *nwRead(nw_connection_t c) {
    __block NSData *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    nw_connection_receive(c, 1, 65536, ^(dispatch_data_t content, nw_content_context_t context, bool complete, nw_error_t error) {
        if (content && dispatch_data_get_size(content) > 0) {
            const void *bytes;
            size_t size;
            dispatch_data_t mapped = dispatch_data_create_map(content, &bytes, &size);
            result = [NSData dataWithBytes:bytes length:size];
            (void)mapped;
        }
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return result;
}

// Like nwRead, but when nothing arrives within `nanoseconds` (0 = never) it runs `onTimeout` once and keeps waiting.
static NSData *nwReadOrElse(nw_connection_t c, uint64_t nanoseconds, void (^onTimeout)(void)) {
    __block NSData *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    nw_connection_receive(c, 1, 65536, ^(dispatch_data_t content, nw_content_context_t context, bool complete, nw_error_t error) {
        if (content && dispatch_data_get_size(content) > 0) {
            const void *bytes;
            size_t size;
            dispatch_data_t mapped = dispatch_data_create_map(content, &bytes, &size);
            result = [NSData dataWithBytes:bytes length:size];
            (void)mapped;
        }
        dispatch_semaphore_signal(done);
    });
    if (nanoseconds && dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, nanoseconds)) != 0) onTimeout();
    else if (nanoseconds) return result;
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return result;
}

static BOOL nwWrite(nw_connection_t c, const void *bytes, size_t length) {
    if (length == 0) return YES;
    __block BOOL ok = YES;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_data_t data = dispatch_data_create(bytes, length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(c, data, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t error) {
        ok = error == NULL;
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return ok;
}

// Waits for `c` to be ready; NO if it fails, is cancelled, or `seconds` pass.
static BOOL nwStart(nw_connection_t c, int seconds) {
    __block BOOL ready = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    nw_connection_set_queue(c, nwQueue());
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t state, nw_error_t error) {
        if (state == nw_connection_state_ready) ready = YES;
        // "waiting" with an error is Network.framework retrying a connection that can't succeed (a certificate that
        // doesn't verify, say); fail now instead of waiting out the timeout
        if (state == nw_connection_state_ready || state == nw_connection_state_failed || state == nw_connection_state_cancelled ||
            (state == nw_connection_state_waiting && error)) {
            dispatch_semaphore_signal(done);
        }
    });
    nw_connection_start(c);
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC)) != 0) return NO;
    return ready;
}

static nw_parameters_t tlsParameters(BOOL server, sec_identity_t identity, NSString *serverName) {
    return nw_parameters_create_secure_tcp(^(nw_protocol_options_t tls) {
        sec_protocol_options_t options = nw_tls_copy_sec_protocol_options(tls);
        // HTTP/1.1 only, so a request stays one parseable head plus a Content-Length body
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1");
        sec_protocol_options_set_min_tls_protocol_version(options, tls_protocol_version_TLSv12);
        if (server) {
            sec_protocol_options_set_local_identity(options, identity);
        } else {
            sec_protocol_options_set_tls_server_name(options, serverName.UTF8String);
#ifdef FORKD_TESTING
            if (testAnchor()) {
                sec_protocol_options_set_verify_block(options, ^(sec_protocol_metadata_t metadata, sec_trust_t trust, sec_protocol_verify_complete_t complete) {
                    SecTrustRef ref = sec_trust_copy_ref(trust);
                    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)serverName);
                    SecTrustSetPolicies(ref, policy);
                    CFRelease(policy);
                    SecTrustSetAnchorCertificates(ref, (__bridge CFArrayRef) @[ (__bridge id)testAnchor() ]);
                    SecTrustSetAnchorCertificatesOnly(ref, true);
                    CFErrorRef failure = NULL;
                    bool trusted = SecTrustEvaluateWithError(ref, &failure);
                    if (failure) {
                        CFRelease(failure);
                    }
                    CFRelease(ref);
                    complete(trusted);
                }, nwQueue());
            }
#endif
        }
    }, NW_PARAMETERS_DEFAULT_CONFIGURATION);
}

static void substituteInPlace(char *buf, size_t length, Secret *secret) {
    NSData *from = [secret.placeholder dataUsingEncoding:NSASCIIStringEncoding];
    size_t offset = 0;
    while (offset + from.length <= length) {
        char *at = memmem(buf + offset, length - offset, from.bytes, from.length);
        if (!at) break;
        memcpy(at, secret.value.bytes, secret.value.length);
        offset = (size_t)(at - buf) + secret.value.length;
    }
}

// Turns an origin-form HTTP/1.1 request head from inside the TLS tunnel into the head to send upstream, under the
// same rules as parsePlainHTTP (no Transfer-Encoding, one clear Content-Length, no folded or odd header lines),
// plus: no Upgrade (the connection would stop being HTTP), Host rewritten to the checked host, Accept-Encoding forced
// to identity (a compressed response can't be scrubbed), and the placeholder replaced by the value in the x-api-key
// and authorization headers and nowhere else.
static BOOL parseTunnelRequest(char *request, char *end, const char *host, char *out, size_t cap, size_t *outLength,
                               long long *bodyLength, NSArray<Secret *> *secrets, int *substitutions) {
    char method[16], target[8192], minor[2];
    if (sscanf(request, "%15[A-Z] %8191s HTTP/1.%1[1]", method, target, minor) != 3 || target[0] != '/') return NO;
    *bodyLength = 0;
    BOOL sawLength = NO, closeAfter = NO;
    int n = snprintf(out, cap, "%s %s HTTP/1.1\r\n", method, target);
    char *line = strstr(request, "\r\n") + 2;
    while (n > 0 && (size_t)n < cap && line < end + 2) {
        char *eol = strstr(line, "\r\n");
        if (*line == ' ' || *line == '\t') return NO;
        size_t nameLength = strcspn(line, ": \t\r\n");
        if (nameLength == 0 || line[nameLength] != ':' || memchr(line, '\n', eol - line) || memchr(line, '\r', eol - line) ||
            strncasecmp(line, "transfer-encoding:", 18) == 0 || strncasecmp(line, "upgrade:", 8) == 0) {
            *bodyLength = -1;
        } else if (strncasecmp(line, "content-length:", 15) == 0) {
            char *digits = line + 15 + strspn(line + 15, " \t");
            char *digitsEnd = digits + strspn(digits, "0123456789");
            if (sawLength || digitsEnd == digits || digitsEnd - digits > 15 || digitsEnd + strspn(digitsEnd, " \t") != eol) {
                *bodyLength = -1;
            } else if (*bodyLength == 0) {
                *bodyLength = strtoll(digits, NULL, 10);
            }
            sawLength = YES;
        } else if (strncasecmp(line, "connection:", 11) == 0) {
            for (char *p = line + 11; p + 5 <= eol; p++) closeAfter |= strncasecmp(p, "close", 5) == 0;
        }
        if (strncasecmp(line, "host:", 5) != 0 && strncasecmp(line, "connection:", 11) != 0 &&
            strncasecmp(line, "proxy-connection:", 17) != 0 && strncasecmp(line, "proxy-authorization:", 20) != 0 &&
            strncasecmp(line, "accept-encoding:", 16) != 0) {
            size_t start = (size_t)n;
            n += snprintf(out + n, cap - n, "%.*s\r\n", (int)(eol - line), line);
            if (n > 0 && (size_t)n < cap && (strncasecmp(line, "x-api-key:", 10) == 0 || strncasecmp(line, "authorization:", 14) == 0)) {
                for (Secret *secret in secrets) {
                    char *value = out + start + nameLength + 1;
                    size_t before = (size_t)(eol - line) - nameLength - 1;
                    NSData *marker = [secret.placeholder dataUsingEncoding:NSASCIIStringEncoding];
                    if (memmem(value, before, marker.bytes, marker.length)) (*substitutions)++;
                    substituteInPlace(value, before, secret);
                }
            }
        }
        line = eol + 2;
    }
    if (n > 0 && (size_t)n < cap) n += snprintf(out + n, cap - n, "Host: %s\r\nAccept-Encoding: identity\r\n%s\r\n", host, closeAfter ? "Connection: close\r\n" : "");
    if (n <= 0 || (size_t)n >= cap) return NO;
    *outLength = (size_t)n;
    return YES;
}

#define SCRUB_HOLD_MS 200

// Responses go back with any copy of a value replaced by its placeholder (same length, so framing is intact), in case
// the server echoes a header or body. A tail that could be the start of a value (one byte or more) is held for the next
// read, for at most SCRUB_HOLD_MS. This is a best-effort backstop: a server that re-encodes the value (base64, chunk framing inside it) defeats it.
static NSData *scrubResponse(NSMutableData *pending, NSArray<Secret *> *secrets, BOOL final) {
    for (Secret *secret in secrets) {
        NSData *swapped = replaceAll(pending, secret.value, [secret.placeholder dataUsingEncoding:NSASCIIStringEncoding]);
        [pending setData:swapped];
    }
    NSUInteger hold = 0;
    if (!final) {
        const unsigned char *b = pending.bytes;
        for (Secret *secret in secrets) {
            const unsigned char *v = secret.value.bytes;
            for (NSUInteger k = MIN(secret.value.length - 1, pending.length); k >= 1 && k > hold; k--) {
                if (memcmp(b + pending.length - k, v, k) == 0) {
                    hold = k;
                    break;
                }
            }
        }
    }
    NSData *emit = [pending subdataWithRange:NSMakeRange(0, pending.length - hold)];
    [pending replaceBytesInRange:NSMakeRange(0, pending.length - hold) withBytes:NULL length:0];
    return emit;
}

static char *readHeadNW(nw_connection_t c, char *buf, size_t *length) {
    char *end = strstr(buf, "\r\n\r\n");
    while (!end && *length < HTTP_HEAD_MAX - 1) {
        NSData *chunk = nwRead(c);
        if (!chunk) return NULL;
        size_t take = MIN(chunk.length, HTTP_HEAD_MAX - 1 - *length);
        memcpy(buf + *length, chunk.bytes, take);
        *length += take;
        buf[*length] = '\0';
        end = strstr(buf, "\r\n\r\n");
    }
    return end;
}

// Called after every proxy check passed for `name`:443 and the guest got "200 Connection established" is NOT yet sent.
// `dest` is the already-validated public address. Terminates the guest's TLS, verifies the real server's, and relays
// requests one at a time.
static void terminateTLS(int fd, ProxyListener *proxy, NSString *name, const struct sockaddr *dest, NSArray<Secret *> *secrets,
                         char *early, size_t earlyLength) {
    NSString *logPath = proxy.logPath;
    sec_identity_t identity = leafIdentity(name);
    if (!identity) {
        refuse(fd, logPath, [name stringByAppendingString:@":443"], @"couldn't load the certificate for this secret host", "502 Bad Gateway");
        return;
    }
    // The socket the guest's bytes go through. It connects to the listener with a port the kernel picks at connect
    // time, so no local process can know it beforehand; the accept handler keeps only a connection from exactly that
    // port and cancels everything else. Two sockets can't share a 4-tuple, so a squatter can't be the same peer.
    int loop = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in local = { .sin_family = AF_INET, .sin_len = sizeof local };
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (loop < 0) {
        refuse(fd, logPath, [name stringByAppendingString:@":443"], @"TLS listener did not start", "502 Bad Gateway");
        return;
    }
    __block uint16_t loopPort = 0;
    dispatch_group_t connectedGroup = dispatch_group_create();
    dispatch_group_enter(connectedGroup);
    dispatch_queue_t checks = dispatch_queue_create("forkd.tls.check", DISPATCH_QUEUE_SERIAL);
    // one-shot listener on loopback, bound to this host's certificate
    nw_listener_t listener = nw_listener_create(({
        nw_parameters_t p = tlsParameters(YES, identity, nil);
        nw_parameters_set_local_endpoint(p, nw_endpoint_create_host("127.0.0.1", "0"));
        p;
    }));
    __block nw_connection_t guest = nil;
    dispatch_semaphore_t listening = dispatch_semaphore_create(0), accepted = dispatch_semaphore_create(0), handshaken = dispatch_semaphore_create(0);
    __block BOOL guestReady = NO;
    nw_listener_set_queue(listener, nwQueue());
    nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
        if (state == nw_listener_state_ready || state == nw_listener_state_failed) dispatch_semaphore_signal(listening);
    });
    nw_listener_set_new_connection_handler(listener, ^(nw_connection_t c) {
        dispatch_async(checks, ^{
            dispatch_group_wait(connectedGroup, DISPATCH_TIME_FOREVER);
            nw_endpoint_t remote = nw_connection_copy_endpoint(c);
            const struct sockaddr_in *from = remote ? (const struct sockaddr_in *)nw_endpoint_get_address(remote) : NULL;
            BOOL mine = loopPort && from && from->sin_family == AF_INET && from->sin_port == htons(loopPort) &&
                        from->sin_addr.s_addr == htonl(INADDR_LOOPBACK);
            if (guest || !mine) {
                nw_connection_cancel(c);
                return;
            }
            guest = c;
            nw_connection_set_queue(c, nwQueue());
            nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t state, nw_error_t error) {
                if (state == nw_connection_state_ready) guestReady = YES;
                if (state == nw_connection_state_ready || state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
                    dispatch_semaphore_signal(handshaken);
                }
            });
            nw_connection_start(c);
            dispatch_semaphore_signal(accepted);
            nw_listener_cancel(listener);
        });
    });
    nw_listener_start(listener);
    uint16_t port = 0;
    if (dispatch_semaphore_wait(listening, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0) port = nw_listener_get_port(listener);
    if (port == 0) {
        nw_listener_cancel(listener);
        close(loop);
        dispatch_group_leave(connectedGroup);
        refuse(fd, logPath, [name stringByAppendingString:@":443"], @"TLS listener did not start", "502 Bad Gateway");
        return;
    }
#ifdef FORKD_TESTING
    // tests/escape/secrets.sh: while this file exists, publish the listener's port and wait, so a test client can race it
    NSString *hold = [forkdHome() stringByAppendingPathComponent:@"test-hold"];
    if (access(hold.UTF8String, F_OK) == 0) {
        [[NSString stringWithFormat:@"%u", port] writeToFile:[forkdHome() stringByAppendingPathComponent:@"test-port"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        usleep(1500000);
    }
#endif
    local.sin_port = htons(port);
    struct sockaddr_in self;
    socklen_t selfLength = sizeof self;
    if (connect(loop, (struct sockaddr *)&local, sizeof local) != 0 || getsockname(loop, (struct sockaddr *)&self, &selfLength) != 0) {
        close(loop);
        nw_listener_cancel(listener);
        dispatch_group_leave(connectedGroup);
        dispatch_sync(checks, ^{ });
        if (guest) nw_connection_cancel(guest);
        refuse(fd, logPath, [name stringByAppendingString:@":443"], @"TLS listener did not accept", "502 Bad Gateway");
        return;
    }
    loopPort = ntohs(self.sin_port);
    dispatch_group_leave(connectedGroup);
    const char *ok = "HTTP/1.1 200 Connection established\r\n\r\n";
    write_all(fd, ok, strlen(ok));
    if (earlyLength) write_all(loop, early, earlyLength);
    dispatch_semaphore_t relayDone = dispatch_semaphore_create(0);
    [[[NSThread alloc] initWithBlock:^{
        relayBytes(fd, loop);
        dispatch_semaphore_signal(relayDone);
    }] start];

    NSString *target = [name stringByAppendingString:@":443"];
    nw_connection_t upstream = nil;
    BOOL ready = dispatch_semaphore_wait(accepted, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0 &&
                 dispatch_semaphore_wait(handshaken, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) == 0 && guestReady;
    if (!ready) {
        appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (the guest did not complete TLS with forkd's certificate: it doesn't trust the CA, pins certificates, or offers only HTTP/2)", target]);
    } else {
        nw_endpoint_t endpoint = nw_endpoint_create_address(dest);
        upstream = nw_connection_create(endpoint, tlsParameters(NO, nil, name));
        if (!nwStart(upstream, 20)) {
            appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (the real server's TLS did not verify, or it doesn't speak HTTP/1.1)", target]);
            nw_connection_cancel(upstream);
            upstream = nil;
        }
    }
    __block int requests = 0, substitutions = 0;
    if (upstream) {
        dispatch_semaphore_t responsesDone = dispatch_semaphore_create(0);
        nw_connection_t up = upstream, down = guest;
        [[[NSThread alloc] initWithBlock:^{
            NSMutableData *pending = [NSMutableData data];
            NSData *chunk;
            // bytes held back for a possible value are let go if the rest doesn't come within SCRUB_HOLD_MS, so a
            // response that ends in a byte that starts the value isn't cut short on a keep-alive connection
            while ((chunk = nwReadOrElse(up, pending.length ? SCRUB_HOLD_MS * NSEC_PER_MSEC : 0, ^{
                NSData *held = scrubResponse(pending, secrets, YES);
                nwWrite(down, held.bytes, held.length);
            })) != nil) {
                [pending appendData:chunk];
                NSData *emit = scrubResponse(pending, secrets, NO);
                if (!nwWrite(down, emit.bytes, emit.length)) break;
            }
            NSData *rest = scrubResponse(pending, secrets, YES);
            nwWrite(down, rest.bytes, rest.length);
            nw_connection_cancel(down);
            dispatch_semaphore_signal(responsesDone);
        }] start];

        char *request = malloc(HTTP_HEAD_MAX), *rewritten = malloc(HTTP_HEAD_MAX + 512);
        size_t length = 0;
        request[0] = '\0';
        for (;;) {
            char *end = readHeadNW(guest, request, &length);
            size_t rewrittenLength = 0;
            long long bodyLength = 0;
            if (!end) {
                if (length >= HTTP_HEAD_MAX - 1) appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (oversized request)", target]);
                break;
            }
            if (!parseTunnelRequest(request, end, name.UTF8String, rewritten, HTTP_HEAD_MAX + 512, &rewrittenLength, &bodyLength, secrets, &substitutions) || bodyLength < 0) {
                appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (malformed request, Transfer-Encoding, Upgrade, or an unclear Content-Length inside the TLS tunnel)", target]);
                break;
            }
            requests++;
            char *body = end + 4;
            size_t buffered = (size_t)(request + length - body);
            size_t fromBuffer = (long long)buffered < bodyLength ? buffered : (size_t)bodyLength;
            if (!nwWrite(upstream, rewritten, rewrittenLength) || !nwWrite(upstream, body, fromBuffer)) break;
            bodyLength -= (long long)fromBuffer;
            length = buffered - fromBuffer;
            memmove(request, body + fromBuffer, length);
            request[length] = '\0';
            BOOL failed = NO;
            while (bodyLength > 0 && !failed) {
                NSData *chunk = nwRead(guest);
                if (!chunk) {
                    failed = YES;
                    break;
                }
                size_t take = MIN((long long)chunk.length, bodyLength);
                failed = !nwWrite(upstream, chunk.bytes, take);
                bodyLength -= (long long)take;
                // bytes past the body are the start of the next request (pipelined); length is 0 here, since the whole
                // buffer went into this body
                if (!failed && chunk.length > take) {
                    if (chunk.length - take >= HTTP_HEAD_MAX) {
                        appendNetworkLog(logPath, [NSString stringWithFormat:@"blocked %@ (oversized request)", target]);
                        failed = YES;
                    } else {
                        length = chunk.length - take;
                        memcpy(request, (const char *)chunk.bytes + take, length);
                        request[length] = '\0';
                    }
                }
            }
            if (failed) break;
        }
        memset(rewritten, 0, HTTP_HEAD_MAX + 512);
        free(request);
        free(rewritten);
        // the guest is gone or refused: nothing is left to deliver responses to
        nw_connection_cancel(upstream);
        dispatch_semaphore_wait(responsesDone, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    }
    if (guest) nw_connection_cancel(guest);
    nw_listener_cancel(listener);
    shutdown(fd, SHUT_RDWR);
    dispatch_semaphore_wait(relayDone, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    close(loop);
    appendNetworkLog(logPath, [NSString stringWithFormat:@"closed %@ (TLS terminated: %d request%s, %d header substitution%s)", target,
                               requests, requests == 1 ? "" : "s", substitutions, substitutions == 1 ? "" : "s"]);
}

static void proxyConnection(int fd, ProxyListener *proxy) {
    NSString *logPath = proxy.logPath;
    NSArray<NSString *> *allow;
    @synchronized (proxy) {
        allow = proxy.allow;
    }
    char request[HTTP_HEAD_MAX];
    size_t length = 0;
    request[0] = '\0';
    char *end = readHead(fd, request, &length);
    char host[256];
    char rewritten[HTTP_HEAD_MAX + 512];
    size_t rewrittenLength = 0;
    long long bodyLength = 0;
    unsigned port = 0;
    BOOL plainHTTP = NO;
    if (!end) {
        if (length >= HTTP_HEAD_MAX - 1) refuse(fd, logPath, @"(request)", @"malformed or oversized request", "400 Bad Request");
        return;
    }
    if (sscanf(request, "CONNECT %255[^: \r\n]:%u HTTP/1.", host, &port) != 2) {
        if (!parsePlainHTTP(request, end, host, sizeof host, &port, rewritten, sizeof rewritten, &rewrittenLength, &bodyLength, NO)) {
            char *lineEnd = strpbrk(request, "\r\n");
            if (lineEnd) *lineEnd = '\0';
            refuse(fd, logPath, @(request).length ? @(request) : @"(empty)", @"only CONNECT and absolute-form http:// requests are supported", "405 Method Not Allowed");
            return;
        }
        plainHTTP = YES;
    }
    NSString *name = @(host).lowercaseString;
    NSString *target = [NSString stringWithFormat:@"%@:%u", name, port];
    // name is nil when the host isn't valid UTF-8 (a guest can send any bytes here)
    if (!name || !validHostPattern(name.UTF8String) || [name isEqualToString:@"*"]) {
        refuse(fd, logPath, target, @"malformed host", "400 Bad Request");
        return;
    }
    if (bodyLength < 0) {
        refuse(fd, logPath, target, @"Transfer-Encoding, a malformed header, or an unclear Content-Length", "400 Bad Request");
        return;
    }
    if (port != (plainHTTP ? 80 : 443)) {
        refuse(fd, logPath, target, plainHTTP ? @"only port 80 is allowed for HTTP" : @"only port 443 is allowed", "403 Forbidden");
        return;
    }
    if (!hostAllowed(name, allow)) {
        refuse(fd, logPath, target, @"not in allowlist", "403 Forbidden");
        return;
    }

    // A CONNECT to a host this sandbox has a secret for is not tunneled: forkd ends the TLS itself (terminateTLS), so it
    // can swap the placeholder in. Everything above has already applied to it; the address check below still does too.
    NSMutableArray<Secret *> *hostSecrets = [NSMutableArray array];
    if (!plainHTTP) {
        for (Secret *secret in secretsFor(logPath.stringByDeletingLastPathComponent.lastPathComponent)) {
            if ([secret.host isEqualToString:name]) [hostSecrets addObject:secret];
        }
    }
    BOOL terminate = hostSecrets.count > 0;
    struct sockaddr_storage dest;
    BOOL haveDest = NO;
#ifdef FORKD_TESTING
    const char *testPort = terminate ? getenv("FORKD_TEST_UPSTREAM") : NULL;
    if (testPort) {
        struct sockaddr_in local = { .sin_family = AF_INET, .sin_len = sizeof local, .sin_port = htons((uint16_t)atoi(testPort)) };
        local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        memcpy(&dest, &local, sizeof local);
        haveDest = YES;
    }
#endif
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM };
    struct addrinfo *results = NULL;
    if (!haveDest && getaddrinfo(host, plainHTTP ? "80" : "443", &hints, &results) != 0) {
        refuse(fd, logPath, target, @"name did not resolve", "502 Bad Gateway");
        return;
    }
    // With FORKD_HTTP_CACHE set, a plain-HTTP request that passed every check above, and whose host resolves to a
    // public address, goes to the cache instead of that address. The cache is the one private destination allowed.
    struct addrinfo *cache = NULL;
    if (plainHTTP && httpCacheHost && (getaddrinfo(httpCacheHost, httpCachePort, &hints, &cache) != 0 || !cache)) {
        freeaddrinfo(results);
        refuse(fd, logPath, target, @"FORKD_HTTP_CACHE did not resolve", "502 Bad Gateway");
        return;
    }
    int upstream = -1;
    BOOL sawPrivate = NO;
    for (struct addrinfo *r = results; r && upstream < 0 && !haveDest; r = r->ai_next) {
        if (!isPublicAddress(r->ai_addr)) {
            sawPrivate = YES;
            continue;
        }
        if (terminate) {
            // the TLS client connects to this exact checked address, so a second DNS answer can't redirect it
            memcpy(&dest, r->ai_addr, r->ai_addrlen);
            haveDest = YES;
            continue;
        }
        struct addrinfo *to = cache ?: r;
        int s = socket(to->ai_family, SOCK_STREAM, 0);
        if (s >= 0 && connect(s, to->ai_addr, to->ai_addrlen) == 0) {
            upstream = s;
        } else if (s >= 0) {
            close(s);
        }
    }
    if (results) freeaddrinfo(results);
    BOOL viaCache = cache != NULL;
    if (cache) freeaddrinfo(cache);
    if (upstream < 0 && !haveDest) {
        refuse(fd, logPath, target, sawPrivate ? @"resolves to a private or local address" : @"could not connect",
               sawPrivate ? "403 Forbidden" : "502 Bad Gateway");
        return;
    }
    NSArray *tunnel = @[ name, @(fd), @(upstream), @(port) ];
    BOOL stillAllowed;
    @synchronized (proxy) {
        stillAllowed = hostAllowed(name, proxy.allow);
        if (stillAllowed) [proxy.tunnels addObject:tunnel];
    }
    if (!stillAllowed) {
        if (upstream >= 0) close(upstream);
        refuse(fd, logPath, target, @"not in allowlist", "403 Forbidden");
        return;
    }
    appendNetworkLog(logPath, [NSString stringWithFormat:@"allowed %@%@", target,
                               terminate ? [NSString stringWithFormat:@" (TLS terminated for secret %@)", hostSecrets.firstObject.name]
                                         : viaCache ? @" (via FORKD_HTTP_CACHE)" : @""]);
    if (plainHTTP) {
        relayHTTP(fd, upstream, host, request, length, logPath, viaCache);
    } else if (terminate) {
        char *extra = end + 4;
        terminateTLS(fd, proxy, name, (struct sockaddr *)&dest, hostSecrets, extra, extra < request + length ? (size_t)(request + length - extra) : 0);
    } else {
        const char *ok = "HTTP/1.1 200 Connection established\r\n\r\n";
        write_all(fd, ok, strlen(ok));
        char *extra = end + 4;
        if (extra < request + length) write_all(upstream, extra, (size_t)(request + length - extra));
        relayBytes(fd, upstream);
    }
    @synchronized (proxy) {
        [proxy.tunnels removeObjectIdenticalTo:tunnel];
    }
    if (upstream >= 0) close(upstream);
}

@implementation ProxyListener
- (BOOL)listener:(VZVirtioSocketListener *)listener
    shouldAcceptNewConnection:(VZVirtioSocketConnection *)connection
             fromSocketDevice:(VZVirtioSocketDevice *)socketDevice {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        proxyConnection(connection.fileDescriptor, self);
        [connection close];
    });
    return YES;
}
@end

static ProxyListener *attachProxy(VZVirtualMachine *vm, NSArray<NSString *> *allow, NSString *logPath) {
    ProxyListener *proxy = [[ProxyListener alloc] init];
    proxy.allow = allow;
    proxy.logPath = logPath;
    proxy.tunnels = [NSMutableArray array];
    proxy.listener = [[VZVirtioSocketListener alloc] init];
    proxy.listener.delegate = proxy;
    VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
    [device setSocketListener:proxy.listener forPort:PROXY_PORT];
    return proxy;
}

// The disk watch (DISK-LIMIT.md): while a sandbox's VM runs, the process that runs it, the daemon or a forkd run without
// one, checks the Mac's free space 4 times a second. Each time it has dropped by DISK_DROP since the last count, what
// every sandbox with a VM holds is counted, and the VMs of those over their limit are stopped.
#define DISK_CHECK_MS 250
#define DISK_DROP (256ll << 20)
// with less than this free, the sandbox that grew most since the last count is stopped too
#ifndef DISK_FLOOR_GB
#define DISK_FLOOR_GB 5
#endif

@interface DiskWatch : NSObject
@property(nonatomic, copy) NSString *dir;
@property(nonatomic, copy) NSString *console; // the VM's console log, which root in it can write to
@property(nonatomic) long long held, grew; // held is -1 until the first count
@property(nonatomic, copy) void (^stop)(NSString *rule, NSString *why);
@end
@implementation DiskWatch
@end

static dispatch_queue_t diskQueue; // the three below are only touched on it
static NSMutableArray<DiskWatch *> *diskWatches;
static BOOL diskTicking;
static long long freeAtCount; // the most free space seen since the last count

// What each VM process holds in files that were deleted while open, which no folder lists: an agent's anonymous temporary
// file in /workspace is one, open in the VM's process on the Mac, whose virtio-fs server serves it. Keyed by the inode of
// every folder that process has open, its sandbox's workspace among them.
static NSDictionary<NSNumber *, NSNumber *> *deletedOpenBytes(void) {
    NSMutableDictionary<NSNumber *, NSNumber *> *byFolder = [NSMutableDictionary dictionary];
    int cap = proc_listallpids(NULL, 0) + 64;
    pid_t *pids = calloc((size_t)cap, sizeof *pids);
    if (!pids) abort();
    int count = proc_listallpids(pids, cap * (int)sizeof *pids);
    for (int i = 0; i < count; i++) {
        char name[64] = "";
        proc_name(pids[i], name, sizeof name);
        if (strncmp(name, "com.apple.Virtualization.", 25) != 0) continue;
        int size = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
        struct proc_fdinfo *fds = size > 0 ? malloc((size_t)size) : NULL;
        size = fds ? proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, size) : 0;
        NSMutableArray<NSNumber *> *folders = [NSMutableArray array];
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set]; // the server opens a file more than once
        long long bytes = 0;
        for (int k = 0; k < size / (int)sizeof *fds; k++) {
            struct vnode_fdinfo info;
            if (fds[k].proc_fdtype != PROX_FDTYPE_VNODE ||
                proc_pidfdinfo(pids[i], fds[k].proc_fd, PROC_PIDFDVNODEINFO, &info, sizeof info) != sizeof info) continue;
            struct vinfo_stat *st = &info.pvi.vi_stat;
            if (S_ISDIR(st->vst_mode)) [folders addObject:@(st->vst_ino)];
            if (!S_ISREG(st->vst_mode) || st->vst_nlink > 0 || [seen containsObject:@(st->vst_ino)]) continue;
            [seen addObject:@(st->vst_ino)];
            bytes += st->vst_blocks * 512;
        }
        free(fds);
        for (NSNumber *folder in folders) byFolder[folder] = @(bytes);
    }
    free(pids);
    return byFolder;
}

static double inGB(long long bytes) {
    return bytes / (double)(1 << 30);
}

static void checkDisk(void) {
    struct statfs fs;
    if (statfs(forkdHome().UTF8String, &fs) != 0) return;
    long long left = (long long)fs.f_bavail * fs.f_bsize;
    if (left > freeAtCount) freeAtCount = left;
    BOOL dropped = freeAtCount - left >= DISK_DROP;
    // a VM that just started gets a first count, for its growth to be measured from
    NSArray<DiskWatch *> *due = dropped ? [diskWatches copy] : [diskWatches filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"held < 0"]];
    if (!due.count) return;
    if (dropped) freeAtCount = left;
    NSDictionary<NSNumber *, NSNumber *> *deleted = deletedOpenBytes();
    dispatch_apply(due.count, DISPATCH_APPLY_AUTO, ^(size_t i) {
        DiskWatch *w = due[i];
        struct stat st;
        BOOL there = stat([w.dir stringByAppendingPathComponent:@"workspace"].UTF8String, &st) == 0;
        long long held = heldBytes(w.dir.UTF8String) + (there ? deleted[@(st.st_ino)].longLongValue : 0), limit = diskLimit(w.dir.UTF8String);
        // a pool VM logs outside the sandbox's folder
        if (w.console && ![w.console hasPrefix:[w.dir stringByAppendingString:@"/"]] && stat(w.console.UTF8String, &st) == 0) held += st.st_blocks * 512;
        w.grew = w.held < 0 ? 0 : held - w.held;
        w.held = held;
        if (held > limit) {
            w.stop(@"disk-limit", [NSString stringWithFormat:@"the sandbox's VM was stopped: it holds %.2f GB on the Mac's disk and its limit is %lld GB", inGB(held), limit >> 30]);
        }
    });
    if (!dropped || left >= (long long)DISK_FLOOR_GB << 30) return;
    DiskWatch *most = nil;
    for (DiskWatch *w in due) {
        if (w.grew > most.grew) most = w;
    }
    if (most && most.held <= diskLimit(most.dir.UTF8String)) {
        most.stop(@"low-space", [NSString stringWithFormat:@"the sandbox's VM was stopped: the Mac has %.2f GB free, less than the %d GB forkd keeps, and this "
                                              "sandbox grew most, by %.2f GB to %.2f GB", inGB(left), DISK_FLOOR_GB, inGB(most.grew), inGB(most.held)]);
    }
}

static void diskTick(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, DISK_CHECK_MS * NSEC_PER_MSEC), diskQueue, ^{
        checkDisk();
        diskTicking = diskWatches.count > 0;
        if (diskTicking) diskTick();
    });
}

// stop runs on the watch's queue, or a thread it waits for: it hands the work to the queue its VM is on
static void watchDisk(NSString *dir, NSString *console, void (^stop)(NSString *rule, NSString *why)) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        diskQueue = dispatch_queue_create("forkd.disk", DISPATCH_QUEUE_SERIAL);
        diskWatches = [NSMutableArray array];
    });
    DiskWatch *w = [[DiskWatch alloc] init];
    w.dir = dir;
    w.console = console;
    w.held = -1;
    w.stop = stop;
    dispatch_async(diskQueue, ^{
        [diskWatches addObject:w];
        if (!diskTicking) {
            diskTicking = YES;
            diskTick();
        }
    });
}

static void unwatchDisk(NSString *dir) {
    dispatch_async(diskQueue, ^{
        [diskWatches filterUsingPredicate:[NSPredicate predicateWithFormat:@"dir != %@", dir]];
    });
}

static void writeDiskStop(NSString *dir, NSString *rule, NSString *why) {
    [[NSString stringWithFormat:@"%@\n%@", rule, why] writeToFile:[dir stringByAppendingPathComponent:@"disk-stop"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static dispatch_queue_t vmQueue;
static ProxyListener *coldProxy;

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
            int32_t exitCode = sandboxRun.shell ? streamShell(fd, &sandboxRun) : streamCommand(fd, &sandboxRun);

            // reports the result and shuts things down
            if (sandboxRun.shell) restoreTerminal();
            if (exitCode < 0) {
                reportLost(&sandboxRun);
                exitCode = 255;
            }
            reportBlocked(&sandboxRun);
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

// own: the sandbox's deps folder, which holds its uppers (the root's, and node_modules' with a dependency image); a
// dependency build's sandbox has none. base: the dependency image's folder, read-only, when there is one. The key
// comes from the sandbox's meta, which the guest can't reach, and must be a plain name.
static VZMultipleDirectoryShare *depsShare(NSString *workspace) {
    NSString *dir = workspace.stringByDeletingLastPathComponent;
    NSString *key = readMeta(dir, @"deps");
    NSString *own = [dir stringByAppendingPathComponent:@"deps"];
    if (!isDirectory(own.UTF8String)) return nil;
    NSMutableDictionary<NSString *, VZSharedDirectory *> *shares = [NSMutableDictionary dictionaryWithObject:
        [[VZSharedDirectory alloc] initWithURL:[NSURL fileURLWithPath:own] readOnly:NO] forKey:@"own"];
    if (key && validName(key.UTF8String)) shares[@"base"] = [[VZSharedDirectory alloc] initWithURL:[NSURL fileURLWithPath:depsDir(key)] readOnly:YES];
    return [[VZMultipleDirectoryShare alloc] initWithDirectories:shares];
}

static VZVirtioFileSystemDevice *depsDevice(VZVirtualMachine *vm) {
    for (VZVirtioFileSystemDevice *device in vm.directorySharingDevices) {
        if ([device.tag isEqualToString:@"deps"]) return device;
    }
    return nil;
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
    NSString *sandboxPath = workspace.stringByDeletingLastPathComponent;
    config.CPUCount = sandboxPath ? metaInt(sandboxPath, @"cpus", defaultCPUs) : defaultCPUs;
    config.memorySize = (sandboxPath ? metaInt(sandboxPath, @"memory", defaultMemoryMB) : defaultMemoryMB) * 1024ull * 1024;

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

    NSString *taskImage = workspace ? [workspace.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"root.img"] : nil;
    BOOL ownRoot = taskImage && [NSFileManager.defaultManager fileExistsAtPath:taskImage];
    NSURL *rootURL = ownRoot ? [NSURL fileURLWithPath:taskImage]
                             : [NSURL fileURLWithPath:[guest stringByAppendingPathComponent:@"rootfs.img"]];
    if ([NSFileManager.defaultManager fileExistsAtPath:rootURL.path]) {
        NSError *diskError = nil;
        VZDiskImageStorageDeviceAttachment *disk =
            // The default (full) sync mode makes each guest flush a full flush to the SSD, ~8 ms, and dpkg flushes after
            // every package; fsync is ~50x cheaper. A power loss can drop the last writes to this sandbox's own disk.
            [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:rootURL
                                                           readOnly:!ownRoot
                                                        cachingMode:VZDiskImageCachingModeAutomatic
                                                synchronizationMode:VZDiskImageSynchronizationModeFsync
                                                              error:&diskError];
        if (!disk) {
            fprintf(stderr, "forkd: %s: %s\n", rootURL.path.UTF8String, diskError.localizedDescription.UTF8String);
            return nil;
        }
        config.storageDevices = @[ [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:disk] ];
    }

    VZVirtioFileSystemDeviceConfiguration *fs =
        [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"workspace"];
    if (workspace) fs.share = workspaceShare(workspace);
    VZVirtioFileSystemDeviceConfiguration *deps = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"deps"];
    if (workspace) deps.share = depsShare(workspace);
    config.directorySharingDevices = @[ fs, deps ];

    // checks the whole configuration before anything runs like whether memory is within limits and the files exist
    NSError *error = nil;
    if (![config validateWithError:&error]) {
        fprintf(stderr, "forkd: invalid config: %s\n", error.localizedDescription.UTF8String);
        return nil;
    }
    return config;
}

static int runInVM(void) {
    VZVirtualMachineConfiguration *config = makeVMConfig(@(sandboxRun.workspace), consoleLogPath);
    if (!config) return 255;

    // actually creates the VM, on its own queue so it can serve network connections while the main thread streams output
    vmQueue = dispatch_queue_create("forkd.vm", DISPATCH_QUEUE_SERIAL);
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config queue:vmQueue];

    delegate = [[VMDelegate alloc] init];
    dispatch_async(vmQueue, ^{
        vm.delegate = delegate;
        NSMutableArray<NSString *> *allow = [NSMutableArray array];
        for (int i = 0; i < sandboxRun.allowCount; i++) [allow addObject:@(sandboxRun.allow[i])];
        coldProxy = attachProxy(vm, allow, @(sandboxRun.networkLog));

        // this actually starts the VM by beginning booting and returning immediately
        [vm startWithCompletionHandler:^(NSError *startError) {
            if (startError) {
                fprintf(stderr, "forkd: start failed: %s\n", startError.localizedDescription.UTF8String);
                exit(255);
            }
            NSString *dir = @(sandboxRun.workspace).stringByDeletingLastPathComponent;
            watchDisk(dir, consoleLogPath, ^(NSString *rule, NSString *why) {
                dispatch_async(vmQueue, ^{
                    writeDiskStop(dir, rule, why);
                    [vm stopWithCompletionHandler:^(NSError *error) {}];
                });
            });
            talkToGuest(vm, 50);
        }];
    });

    // stops main returning and exiting the program before the VM starts up
    // hands the main thread to the system's event loop and never returns
    dispatch_main();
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

#ifndef VM_IDLE_SECONDS
#define VM_IDLE_SECONDS 300
#endif
// how long a VM is kept once its last command left nothing running in it
#ifndef QUIET_IDLE_SECONDS
#define QUIET_IDLE_SECONDS 3
#endif

@interface WarmVM : NSObject <VZVirtioSocketListenerDelegate>
@property(nonatomic, strong) VZVirtualMachine *vm;
@property(nonatomic, strong) VZVirtioSocketConnection *connection;
@property(nonatomic, strong) ProxyListener *proxy;
@property(nonatomic, copy) NSString *workspace;
@property(nonatomic, copy) NSString *console;
@property(nonatomic) int vmId;
@property(nonatomic) int clients;
@property(nonatomic) int idleGeneration;
@property(nonatomic) uint64_t idleSince;
@property(nonatomic) BOOL paused;
@property(nonatomic) BOOL quiet;
@property(nonatomic, strong) VZVirtioSocketListener *idleListener;
@end

static NSMutableArray<WarmVM *> *readyVMs;
static NSMutableDictionary<NSString *, WarmVM *> *sandboxVMs;
static NSMutableSet<VZVirtualMachine *> *bootingVMs;
static NSMutableArray<NSArray *> *waitingClients;
static id<VZVirtualMachineDelegate> poolDelegate;
static int poolSize = 2;
static int vmCounter = 0;
static int lastVMId = 0;
static void refillPool(void);
// FORKD_TRACE in the daemon: each change of the pool, for bench/env_throughput.py
static void tracePool(const char *event, uint64_t since) {
    if (tracing) printf("daemon trace: %s=%llu since=%llu ready=%lu booting=%lu waiting=%lu\n", event, now(), since,
                        (unsigned long)readyVMs.count, (unsigned long)bootingVMs.count, (unsigned long)waitingClients.count);
}
static void startIdleTimer(WarmVM *w);

// The guest's report after each command (init/init.c, report_running): 'q' when nothing a command started still runs,
// 'r' when something does. Its last report picks the VM's idle timeout. A quiet report that comes while the VM is
// idle (its background process ended) restarts the timer with the shorter one.
@implementation WarmVM
- (BOOL)listener:(VZVirtioSocketListener *)listener
    shouldAcceptNewConnection:(VZVirtioSocketConnection *)connection
             fromSocketDevice:(VZVirtioSocketDevice *)socketDevice {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char byte = 0;
        ssize_t n = read(connection.fileDescriptor, &byte, 1);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (n != 1) return;
            BOOL wasQuiet = self.quiet;
            self.quiet = byte == 'q';
            if (self.quiet && !wasQuiet && self.clients == 0 && !self.paused && sandboxVMs[self.workspace] == self) startIdleTimer(self);
        });
        // closed after the state change is queued, so the command's exit (which the guest sends once this closes)
        // can't be handled before it
        [connection close];
    });
    return YES;
}
@end

static void attachIdleListener(WarmVM *w) {
    w.idleListener = [[VZVirtioSocketListener alloc] init];
    w.idleListener.delegate = w;
    [(VZVirtioSocketDevice *)w.vm.socketDevices.firstObject setSocketListener:w.idleListener forPort:IDLE_PORT];
}

static void stopSandboxVM(WarmVM *w, void (^stopped)(void)) {
    w.idleGeneration++;
    if (sandboxVMs[w.workspace] == w) {
        [sandboxVMs removeObjectForKey:w.workspace];
        unwatchDisk(w.workspace.stringByDeletingLastPathComponent);
    }
    [w.vm stopWithCompletionHandler:^(NSError *error) {
        if (stopped) stopped();
    }];
}

static void giveVM(NSString *workspace, WarmVM *w) {
    sandboxVMs[workspace] = w;
    NSString *dir = workspace.stringByDeletingLastPathComponent;
    NSString *console = w.console;
    watchDisk(dir, console, ^(NSString *rule, NSString *why) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sandboxVMs[workspace] != w) return;
            writeDiskStop(dir, rule, why);
            printf("daemon: %s: %s\n", dir.lastPathComponent.UTF8String, why.UTF8String);
            // no sandbox owns a pool log, so nobody would delete one that a guest filled
            stopSandboxVM(w, ^{
                if (console) truncate(console.UTF8String, 0);
            });
        });
    });
}

#ifndef PRESSURE_CHECK_SECONDS
#define PRESSURE_CHECK_SECONDS 10
#endif

static BOOL pressurePolling = NO;

// A sandbox created with --keep-vm (a benchmark trial, say) keeps its VM while idle: stopping it would kill
// processes the next command relies on, like an agent's tmux session.
static BOOL keepsVM(WarmVM *w) {
    return [readMeta(w.workspace.stringByDeletingLastPathComponent, @"keep") isEqualToString:@"1"];
}

static NSArray<WarmVM *> *idleSandboxVMs(void) {
    NSMutableArray<WarmVM *> *idle = [NSMutableArray array];
    for (WarmVM *w in sandboxVMs.allValues) {
        if (w.clients == 0 && !w.paused && !keepsVM(w)) [idle addObject:w];
    }
    [idle sortUsingComparator:^NSComparisonResult(WarmVM *a, WarmVM *b) {
        return a.idleSince < b.idleSince ? NSOrderedAscending : a.idleSince > b.idleSince ? NSOrderedDescending : NSOrderedSame;
    }];
    return idle;
}

static void stopForPressure(WarmVM *w, const char *level) {
    printf("daemon: memory pressure %s, stopping the VM for %s (idle %.0f s)\n", level, w.workspace.UTF8String,
           (now() - w.idleSince) / 1e9);
    stopSandboxVM(w, nil);
}

static unsigned long pressureNow(void) {
    int level = DISPATCH_MEMORYPRESSURE_NORMAL;
    size_t size = sizeof level;
    sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, NULL, 0);
    return (unsigned long)level;
}

static void relievePressure(unsigned long level) {
    if (level & DISPATCH_MEMORYPRESSURE_CRITICAL) {
        for (WarmVM *w in idleSandboxVMs()) stopForPressure(w, "critical");
    } else if (level & DISPATCH_MEMORYPRESSURE_WARN) {
        WarmVM *w = idleSandboxVMs().firstObject;
        if (w) stopForPressure(w, "warning");
    }
}

static void pollPressure(void) {
    relievePressure(pressureNow());
    pressurePolling = idleSandboxVMs().count > 0;
    if (!pressurePolling) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, PRESSURE_CHECK_SECONDS * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        pollPressure();
    });
}

static void startIdleTimer(WarmVM *w) {
    int generation = ++w.idleGeneration;
    w.idleSince = now();
    if (!pressurePolling) {
        pressurePolling = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, PRESSURE_CHECK_SECONDS * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            pollPressure();
        });
    }
    int seconds = w.quiet ? QUIET_IDLE_SECONDS : VM_IDLE_SECONDS;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (w.idleGeneration != generation || keepsVM(w)) return;
        printf("daemon: stopping the VM for %s after %d s idle%s\n", w.workspace.UTF8String, seconds, w.quiet ? " with nothing running" : "");
        stopSandboxVM(w, nil);
    });
}

static void whenClosed(int fd, void (^closed)(void)) {
    dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(watch, ^{
        char byte;
        if (read(fd, &byte, 1) <= 0) dispatch_source_cancel(watch);
    });
    dispatch_source_set_cancel_handler(watch, ^{
        close(fd);
        closed();
    });
    dispatch_resume(watch);
}

static void clientDone(WarmVM *w) {
    w.clients--;
    if (w.clients == 0 && !w.paused && sandboxVMs[w.workspace] == w) startIdleTimer(w);
}

static void sendConnection(WarmVM *w, int client, VZVirtioSocketConnection *connection, NSString *trace) {
    NSString *reply = trace.length ? [NSString stringWithFormat:@"ok vm=%d %@ connected=%llu", w.vmId, trace, now()]
                                   : [NSString stringWithFormat:@"ok vm=%d", w.vmId];
    int sent = sendWithFd(client, reply.UTF8String, connection.fileDescriptor);
    if (sent != 0) {
        [connection close];
        close(client);
        clientDone(w);
        return;
    }
    // Closing the connection object can end the guest's side even though the client holds a duplicate of its
    // file descriptor, which lost the replies of short commands under load; keep it open until the client is done.
    whenClosed(client, ^{
        [connection close];
        clientDone(w);
    });
}

static NSMutableDictionary<NSString *, NSMutableArray<NSArray *> *> *bootingSandboxes;

static void serveRun(int client, NSString *workspace, NSArray<NSString *> *allow, NSString *trace);
static void connectWithRetry(VZVirtualMachine *vm, int attemptsLeft,
                             void (^done)(VZVirtioSocketConnection *connection, NSError *error));

static void bootSandboxVM(int client, NSString *workspace, NSArray<NSString *> *allow, NSString *trace) {
    NSMutableArray<NSArray *> *queued = bootingSandboxes[workspace];
    if (queued) {
        [queued addObject:@[ @(client), workspace, allow, trace ]];
        return;
    }
    NSString *dir = workspace.stringByDeletingLastPathComponent;
    VZVirtualMachineConfiguration *config = makeVMConfig(workspace, [dir stringByAppendingPathComponent:@"console.log"]);
    if (!config) {
        sendWithFd(client, "couldn't configure the sandbox's VM", -1);
        close(client);
        return;
    }
    bootingSandboxes[workspace] = [NSMutableArray arrayWithObject:@[ @(client), workspace, allow, trace ]];
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
    vm.delegate = poolDelegate;
    void (^finish)(WarmVM *) = ^(WarmVM *w) {
        NSArray<NSArray *> *waiting = bootingSandboxes[workspace];
        [bootingSandboxes removeObjectForKey:workspace];
        for (NSArray *request in waiting) {
            if (w) {
                serveRun([request[0] intValue], request[1], request[2], request[3]);
            } else {
                sendWithFd([request[0] intValue], "the sandbox's VM didn't start", -1);
                close([request[0] intValue]);
            }
        }
    };
    [vm startWithCompletionHandler:^(NSError *startError) {
        if (startError) {
            fprintf(stderr, "daemon: VM for %s failed to start: %s\n", workspace.UTF8String, startError.localizedDescription.UTF8String);
            finish(nil);
            return;
        }
        connectWithRetry(vm, 100, ^(VZVirtioSocketConnection *connection, NSError *error) {
            if (error) {
                fprintf(stderr, "daemon: the VM for %s never answered: %s\n", workspace.UTF8String, error.localizedDescription.UTF8String);
                [vm stopWithCompletionHandler:^(NSError *e) {}];
                finish(nil);
                return;
            }
            WarmVM *w = [[WarmVM alloc] init];
            w.vm = vm;
            w.connection = connection;
            w.workspace = workspace;
            w.console = [dir stringByAppendingPathComponent:@"console.log"];
            w.vmId = ++lastVMId;
            w.proxy = attachProxy(vm, allow, [dir stringByAppendingPathComponent:@"network.log"]);
            attachIdleListener(w);
            giveVM(workspace, w);
            printf("daemon: booted a VM for %s\n", workspace.UTF8String);
            finish(w);
        });
    }];
}

static void serveRun(int client, NSString *workspace, NSArray<NSString *> *allow, NSString *trace) {
    uint64_t handover = now();
    WarmVM *w = sandboxVMs[workspace];
    uint64_t shared = handover;
    if (w) {
        setProxyAllow(w.proxy, allow);
    } else if (hasOwnVM(workspace.stringByDeletingLastPathComponent)) {
        bootSandboxVM(client, workspace, allow, trace);
        return;
    } else {
        if (readyVMs.count == 0) {
            [waitingClients addObject:@[ @(client), workspace, allow, trace ]];
            tracePool("wait", handover);
            refillPool();
            return;
        }
        w = readyVMs.firstObject;
        [readyVMs removeObjectAtIndex:0];
        tracePool("gave", handover);
        VZVirtioFileSystemDevice *fs = (VZVirtioFileSystemDevice *)w.vm.directorySharingDevices.firstObject;
#ifdef LATE_SHARE_MS
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LATE_SHARE_MS * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            fs.share = workspaceShare(workspace);
        });
#else
        fs.share = workspaceShare(workspace);
#endif
        depsDevice(w.vm).share = depsShare(workspace);
        shared = now();
        w.workspace = workspace;
        w.vmId = ++lastVMId;
        giveVM(workspace, w);
        w.proxy = attachProxy(w.vm, allow, [workspace.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"network.log"]);
        attachIdleListener(w);
        printf("daemon: gave a warm VM to %s\n", workspace.UTF8String);
    }
    uint64_t proxied = now();
    w.clients++;
    w.idleGeneration++;
    NSString *marks = trace.length ? [NSString stringWithFormat:@"%@ handover=%llu share=%llu proxy=%llu", trace, handover, shared, proxied] : @"";
    if (w.connection) {
        VZVirtioSocketConnection *connection = w.connection;
        w.connection = nil;
        sendConnection(w, client, connection, marks);
        refillPool();
        return;
    }
    VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)w.vm.socketDevices.firstObject;
    [device connectToPort:GUEST_PORT completionHandler:^(VZVirtioSocketConnection *connection, NSError *error) {
        if (error) {
            fprintf(stderr, "daemon: the VM for %s stopped answering: %s\n", workspace.UTF8String, error.localizedDescription.UTF8String);
            sendWithFd(client, "the sandbox's VM stopped answering; run again for a fresh one", -1);
            close(client);
            w.clients--;
            stopSandboxVM(w, nil);
            return;
        }
        sendConnection(w, client, connection, marks);
    }];
}

static void serveBegin(int client, NSString *workspace, NSArray<NSString *> *allow, int vmId) {
    WarmVM *w = sandboxVMs[workspace];
    if (!w || w.vmId != vmId) {
        sendWithFd(client, "none", -1);
        close(client);
        return;
    }
    setProxyAllow(w.proxy, allow);
    w.clients++;
    w.idleGeneration++;
    sendWithFd(client, "ok", -1);
    whenClosed(client, ^{
        clientDone(w);
    });
}

static void serveStop(int client, NSString *workspace) {
    WarmVM *w = sandboxVMs[workspace];
    if (!w) {
        sendWithFd(client, "none", -1);
        close(client);
        return;
    }
    stopSandboxVM(w, ^{
        printf("daemon: stopped the VM for %s\n", workspace.UTF8String);
        sendWithFd(client, "ok", -1);
        close(client);
    });
}

static void servePause(int client, NSString *workspace) {
    WarmVM *w = sandboxVMs[workspace];
    if (!w || w.vm.state != VZVirtualMachineStateRunning) {
        sendWithFd(client, "none", -1);
        close(client);
        return;
    }
    w.paused = YES;
    w.idleGeneration++;
    [w.vm pauseWithCompletionHandler:^(NSError *error) {
        if (error) {
            w.paused = NO;
            if (w.clients == 0) startIdleTimer(w);
            sendWithFd(client, "error", -1);
            close(client);
            return;
        }
        sendWithFd(client, "ok", -1);
        whenClosed(client, ^{
            if (w.vm.state != VZVirtualMachineStatePaused) {
                w.paused = NO;
                return;
            }
            [w.vm resumeWithCompletionHandler:^(NSError *resumeError) {
                w.paused = NO;
                if (w.clients == 0 && sandboxVMs[w.workspace] == w) startIdleTimer(w);
            }];
        });
    }];
}

static void connectWithRetry(VZVirtualMachine *vm, int attemptsLeft,
                             void (^done)(VZVirtioSocketConnection *connection, NSError *error)) {
    VZVirtioSocketDevice *device = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
    [device connectToPort:GUEST_PORT completionHandler:^(VZVirtioSocketConnection *connection, NSError *error) {
        if (error && attemptsLeft > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                connectWithRetry(vm, attemptsLeft - 1, done);
            });
            return;
        }
        done(connection, error);
    }];
}

static void connectWarm(VZVirtualMachine *vm, NSString *console, uint64_t began) {
    connectWithRetry(vm, 100, ^(VZVirtioSocketConnection *connection, NSError *error) {
        if (error) {
            fprintf(stderr, "daemon: a VM booted but never answered: %s\n", error.localizedDescription.UTF8String);
            [bootingVMs removeObject:vm];
            [vm stopWithCompletionHandler:^(NSError *e) {}];
            return;
        }
        [bootingVMs removeObject:vm];
        WarmVM *w = [[WarmVM alloc] init];
        w.vm = vm;
        w.connection = connection;
        w.console = console;
        [readyVMs addObject:w];
        tracePool("booted", began);
        printf("daemon: %lu warm VM%s ready\n", (unsigned long)readyVMs.count, readyVMs.count == 1 ? "" : "s");
        while (waitingClients.count > 0 && readyVMs.count > 0) {
            NSArray *waiting = waitingClients.firstObject;
            [waitingClients removeObjectAtIndex:0];
            serveRun([waiting[0] intValue], waiting[1], waiting[2], waiting[3]);
        }
    });
}

static BOOL bootWarm(void) {
    NSString *log = [forkdHome() stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"pool/vm-%d.log", vmCounter++ % (poolSize * 4)]];
    VZVirtualMachineConfiguration *config = makeVMConfig(nil, log);
    if (!config) return NO;
    VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
    vm.delegate = poolDelegate;
    [bootingVMs addObject:vm];
    uint64_t began = now();
    [vm startWithCompletionHandler:^(NSError *error) {
        if (error) {
            fprintf(stderr, "daemon: VM failed to start: %s\n", error.localizedDescription.UTF8String);
            [bootingVMs removeObject:vm];
            return;
        }
        connectWarm(vm, log, began);
    }];
    return YES;
}

// Keeps poolSize VMs ready, plus one booting for each client already waiting, so a burst of N first runs boots its
// VMs all at once instead of poolSize at a time.
static void refillPool(void) {
    while ((int)(readyVMs.count + bootingVMs.count) < poolSize + (int)waitingClients.count) {
        if (!bootWarm()) break;
    }
}

static void retireVM(VZVirtualMachine *vm) {
    for (WarmVM *w in [readyVMs copy]) {
        if (w.vm == vm) [readyVMs removeObject:w];
    }
    for (WarmVM *w in sandboxVMs.allValues) {
        if (w.vm == vm) {
            w.idleGeneration++;
            [sandboxVMs removeObjectForKey:w.workspace];
            unwatchDisk(w.workspace.stringByDeletingLastPathComponent);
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
    // A swap request carries every argument of a command in hex, so it can be large; read to the newline, but not
    // forever: a client that stalls mid-line must not hang the daemon.
    struct timeval limit = { .tv_sec = 5 };
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    size_t cap = 1 << 20, n = 0;
    char *line = malloc(cap);
    if (!line) abort();
    while (n < cap - 1) {
        ssize_t got = read(client, line + n, cap - 1 - n);
        if (got <= 0) break;
        n += (size_t)got;
        if (line[n - 1] == '\n') break;
    }
    limit.tv_sec = 0;
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    uint64_t received = now();
    line[n] = '\0';
    char *newline = strchr(line, '\n');
    if (newline) *newline = '\0';
    // @(...) is nil for bytes that aren't UTF-8, and every verb below builds strings from the line: refuse such a line
    // here, before any of them can hand a nil to code that expects a string
    if (![NSString stringWithUTF8String:line]) {
        memset(line, 0, n);
        free(line);
        sendWithFd(client, "bad request", -1);
        close(client);
        return;
    }
    if (strncmp(line, "secret", 6) == 0 || strncmp(line, "swap ", 5) == 0) {
        char *verb = line, *space = strchr(line, ' '), *rest = space ? strchr(space + 1, '\t') : NULL;
        if (space && rest) {
            *space = '\0';
            *rest++ = '\0';
            serveSecret(client, @(verb), @(space + 1), @(rest));
        } else {
            replyLine(client, @"error\tbad request");
        }
        memset(line, 0, n);
        free(line);
        return;
    }
    char request[PATH_MAX + 16];
    snprintf(request, sizeof request, "%s", line);
    free(line);
    char *tab = strchr(request, '\t');
    if (tab) *tab = '\0';
    char *extra = tab ? strchr(tab + 1, '\t') : NULL;
    if (extra) *extra++ = '\0';
    char *space = strchr(request, ' ');
    if (space) *space = '\0';
    NSString *workspace = space ? @(space + 1) : nil;
    BOOL run = strcmp(request, "run") == 0, begin = strcmp(request, "begin") == 0;
    NSMutableArray<NSString *> *allow = [NSMutableArray array];
    BOOL validAllow = YES;
    for (NSString *host in [(tab ? @(tab + 1) : @"") componentsSeparatedByString:@","]) {
        if (host.length == 0) continue;
        if (validHostPattern(host.UTF8String)) {
            [allow addObject:host];
        } else {
            validAllow = NO;
        }
    }
    BOOL validExtra = run ? (!extra || strcmp(extra, "trace") == 0)
                    : begin ? (extra && extra[0] && strspn(extra, "0123456789") == strlen(extra) && strlen(extra) < 9)
                            : !tab;
    BOOL validVerb = run || begin || strcmp(request, "stop") == 0 || strcmp(request, "pause") == 0;
    if (!validVerb || !validExtra || !workspace || !validWorkspaceRequest(workspace) || !validAllow) {
        sendWithFd(client, "bad request", -1);
        close(client);
        return;
    }
    if (strcmp(request, "stop") == 0) {
        serveStop(client, workspace);
    } else if (strcmp(request, "pause") == 0) {
        servePause(client, workspace);
    } else if (begin) {
        serveBegin(client, workspace, allow, atoi(extra));
    } else {
        serveRun(client, workspace, allow, extra ? [NSString stringWithFormat:@"received=%llu parsed=%llu", received, now()] : @"");
    }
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
    if (bound != 0 || listen(listener, SOMAXCONN) != 0) {
        fprintf(stderr, "forkd: %s: %s\n", addr.sun_path, strerror(errno));
        return 1;
    }

    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    readyVMs = [NSMutableArray array];
    sandboxVMs = [NSMutableDictionary dictionary];
    bootingVMs = [NSMutableSet set];
    waitingClients = [NSMutableArray array];
    bootingSandboxes = [NSMutableDictionary dictionary];
    poolDelegate = [[PoolDelegate alloc] init];

    dispatch_source_t acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listener, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(acceptSource, ^{
        acceptClient(listener);
    });
    dispatch_resume(acceptSource);

    dispatch_source_t pressureSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
    dispatch_source_set_event_handler(pressureSource, ^{
        relievePressure(dispatch_source_get_data(pressureSource));
    });
    dispatch_resume(pressureSource);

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
    int rc = prepareRun(argc, argv, shell, &sandboxRun);
    if (rc != 0) return rc;
    consoleLogPath = @(sandboxRun.consoleLog);
    int sock = daemonConnect();
    if (sock >= 0) return runOnDaemon(sock, &sandboxRun);
    return runInVM();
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
    if ([args.firstObject isEqualToString:@"run"]) strcpy(strrchr(exe, '/') + 1, "forkd");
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

static NSDictionary *runOverHeldConnection(NSArray<NSString *> *cli, int timeoutSeconds) {
    char **argv = calloc(cli.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < cli.count; i++) argv[i] = (char *)cli[i].UTF8String;
    struct capturedRun c = { .limit = MCP_OUTPUT_LIMIT };
    int handled = runHeld((int)cli.count, argv, timeoutSeconds, &c);
    free(argv);
    NSDictionary *result = handled < 0 ? nil : @{
        @"exit" : @(c.exitCode),
        @"stdout" : decodeText([NSData dataWithBytes:c.output[0] length:c.length[0]]),
        @"stderr" : decodeText([NSData dataWithBytes:c.output[1] length:c.length[1]]),
        @"timedOut" : @(c.timedOut),
        @"truncated" : @(c.truncated),
    };
    free(c.output[0]);
    free(c.output[1]);
    return result;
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
        tool(@"forkd_run", @"Run a shell command inside a sandbox's VM, in /workspace (the sandbox's copy of the repo). The sandbox keeps one VM between runs (stopped after 5 minutes without commands), so background processes, /tmp and installed packages persist; /workspace always persists. Returns output and exit code.",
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
        NSDictionary *r = runOverHeldConnection(cli, timeout) ?: runSelf(cli, timeout);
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
        hostMarks[T_MAIN] = now();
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
    const char *cacheSetting = getenv("FORKD_HTTP_CACHE");
    if (cacheSetting && *cacheSetting) {
        static char cacheBuf[256];
        char *colon = strlen(cacheSetting) < sizeof cacheBuf ? strcpy(cacheBuf, cacheSetting) : NULL;
        colon = colon ? strrchr(cacheBuf, ':') : NULL;
        char *tail;
        long value = colon ? strtol(colon + 1, &tail, 10) : 0;
        if (!colon || colon == cacheBuf || colon[1] == '\0' || *tail || value < 1 || value > 65535) {
            fprintf(stderr, "forkd: FORKD_HTTP_CACHE must be host:port, got '%s'\n", cacheSetting);
            return 1;
        }
        *colon = '\0';
        httpCacheHost = cacheBuf;
        httpCachePort = colon + 1;
    }
    @autoreleasepool {
        secretRegistry = [NSMutableDictionary dictionary];
        if (argc < 2) return usage();
        const char *command = argv[1];
        const char *changesStore[] = { "create", "fork", "checkpoint", "rm", "gc" };
        if (tracing) traceMarks = [NSMutableString string];
        for (size_t i = 0; i < sizeof changesStore / sizeof changesStore[0]; i++) {
            if (strcmp(command, changesStore[i]) == 0) lockStore();
        }
        mark("locked");
        if (strcmp(command, "init") == 0) return cmdInit(argc - 1, argv + 1);
        if (strcmp(command, "create") == 0) return cmdCreate(argc - 1, argv + 1);
        if (strcmp(command, "checkpoint") == 0) return cmdCheckpoint(argc - 1, argv + 1);
        if (strcmp(command, "fork") == 0) return cmdFork(argc - 1, argv + 1);
        if (strcmp(command, "disk") == 0) return cmdDisk(argc - 1, argv + 1);
        if (strcmp(command, "diff") == 0) return cmdDiff(argc - 1, argv + 1);
        if (strcmp(command, "merge") == 0) return cmdMerge(argc - 1, argv + 1);
        if (strcmp(command, "rm") == 0) return cmdRm(argc - 1, argv + 1);
        if (strcmp(command, "gc") == 0) return cmdGc(argc - 1, argv + 1);
        if (strcmp(command, "race") == 0) return cmdRace(argc - 1, argv + 1);
        if (strcmp(command, "grade") == 0) return cmdGrade(argc - 1, argv + 1);
        if (strcmp(command, "check") == 0) return cmdCheck(argc - 1, argv + 1);
        if (strcmp(command, "tree") == 0) return cmdTree(argc - 1, argv + 1);
        if (strcmp(command, "list") == 0) return cmdList();
        if (strcmp(command, "daemon") == 0) return cmdDaemon(argc - 1, argv + 1);
        if (strcmp(command, "mcp") == 0) return cmdMcp();
        if (strcmp(command, "run") == 0) return startSandbox(argc - 1, argv + 1, NO);
        if (strcmp(command, "shell") == 0) return startSandbox(argc - 1, argv + 1, YES);
        return usage();
    }
}
