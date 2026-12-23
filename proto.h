#ifndef FORKD_PROTO_H
#define FORKD_PROTO_H

#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <unistd.h>

// user-defined data type that consists of a fixed set of named integer constants
enum {
    MSG_EXEC = 1,
    MSG_STDOUT = 2,
    MSG_STDERR = 3,
    MSG_EXIT = 4,
    MSG_STDIN = 5,
    MSG_RESIZE = 6,
    MSG_EXEC_PTY = 7,
    MSG_TRACE = 8,
};

#define MAX_PAYLOAD (64 * 1024)

// the guest connects to the host on this vsock port after each command to say whether anything it started still runs
#define IDLE_PORT 1026

struct frame_header {
    uint32_t type;
    uint32_t length;
};

// write only 40 bytes and return 40
// continues until all the bytes are done
static inline int write_all(int fd, const void *buf, size_t len) {
    const char *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1; // returns -1 on a real error
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

// reads 40 bytes and returns 40
// continues until all the bytes are done
static inline int read_all(int fd, void *buf, size_t len) {
    char *p = buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1; // returns -1 on a real error
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

// fills in a struct frame_header and writes to it, then writes the payload
// refuses to send a payload over MAX_PAYLOAD
static inline int send_frame(int fd, uint32_t type, const void *payload, uint32_t length) {
    if (length > MAX_PAYLOAD) return -1;
    struct frame_header header = { .type = type, .length = length };
    if (write_all(fd, &header, sizeof header) != 0) return -1;
    return write_all(fd, payload, length);
}

// reads the header and checks it before trusting it
// header must be one of the known types and length must be at most 64 KB -> then it reads the payload into the buffer provided
static inline int recv_frame(int fd, uint32_t *type, char payload[MAX_PAYLOAD], uint32_t *length) {
    struct frame_header header;
    if (read_all(fd, &header, sizeof header) != 0) return -1;
    if (header.type < MSG_EXEC || header.type > MSG_TRACE) return -1;
    if (header.length > MAX_PAYLOAD) return -1;
    if (read_all(fd, payload, header.length) != 0) return -1;
    *type = header.type;
    *length = header.length;
    return 0;
}

#endif
