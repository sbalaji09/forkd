#ifndef FORKD_RUN_H
#define FORKD_RUN_H

#include <limits.h>
#include <stdio.h>
#include <stdint.h>
#include <sys/types.h>
#include <sys/un.h>
#include "proto.h"

enum { T_MAIN, T_READY, T_FD, T_SENT, T_EXIT, T_DONE, T_STEPS };
extern uint64_t hostMarks[T_STEPS];
extern int tracing;
extern FILE *runErrors;

struct runRequest {
    int shell;
    int lockFd;
    char **allow;
    int allowCount;
    char payload[MAX_PAYLOAD];
    uint32_t length;
    char workspace[PATH_MAX];
    char consoleLog[PATH_MAX];
    char networkLog[PATH_MAX];
    char diskStop[PATH_MAX];
    off_t networkLogStart;
};

uint64_t now(void);
int usage(void);
const char *forkdHomePath(void);
int validName(const char *s);
int validHostPattern(const char *pattern);
int isDirectory(const char *path);
long long heldBytes(const char *dir);
long long diskLimit(const char *dir);
int lockSandbox(const char *name, const char *command);
int daemonAddress(struct sockaddr_un *addr);
char *hexEncode(const void *data, size_t length);
unsigned char *hexDecode(const char *hex, size_t hexLength, size_t *length);

int prepareRun(int argc, char *argv[], int shell, struct runRequest *r);
int daemonConnect(void);
int runOnDaemon(int sock, struct runRequest *r);
int32_t streamCommand(int fd, const struct runRequest *r);
int32_t streamShell(int fd, const struct runRequest *r);
void restoreTerminal(void);
void reportLost(const struct runRequest *r);
void reportBlocked(const struct runRequest *r);
void releaseRun(struct runRequest *r);

struct capturedRun {
    char *output[2];
    size_t length[2];
    size_t limit;
    int truncated;
    int timedOut;
    int exitCode;
};

int runHeld(int argc, char *argv[], int timeoutSeconds, struct capturedRun *c);

#endif
