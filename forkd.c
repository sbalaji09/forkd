#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "run.h"

static int execCore(char *argv[]) {
    char self[PATH_MAX], real[PATH_MAX], core[PATH_MAX];
    uint32_t size = sizeof self;
    if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, real)) {
        fprintf(stderr, "forkd: can't find my own executable\n");
        return 255;
    }
    snprintf(core, sizeof core, "%.*s/forkd-core", (int)(strrchr(real, '/') - real), real);
    argv[0] = core;
    execv(core, argv);
    fprintf(stderr, "forkd: %s: %s\n", core, strerror(errno));
    return 255;
}

int main(int argc, char *argv[]) {
    hostMarks[T_MAIN] = now();
    tracing = getenv("FORKD_TRACE") != NULL;
    int shell = argc >= 2 && strcmp(argv[1], "shell") == 0;
    if (shell || (argc >= 2 && strcmp(argv[1], "run") == 0)) {
        static struct runRequest run;
        int rc = prepareRun(argc - 1, argv + 1, shell, &run);
        if (rc != 0) return rc;
        int sock = daemonConnect();
        if (sock >= 0) return runOnDaemon(sock, &run);
        close(run.lockFd);
    }
    return execCore(argv);
}
