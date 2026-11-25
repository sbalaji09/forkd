#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include "proto.h"

static char payload[MAX_PAYLOAD];

// creates two connected sockets inside one process so the test can send on one end and receive
// on the other without a VM
// checks whether the data and header arrive properly
int main(void) {
    int fds[2];
    uint32_t type, length;

    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    const char argv[] = "ls\0-la\0/";
    assert(send_frame(fds[0], MSG_EXEC, argv, sizeof argv) == 0);
    assert(recv_frame(fds[1], &type, payload, &length) == 0);
    assert(type == MSG_EXEC && length == sizeof argv && memcmp(payload, argv, length) == 0);

    int32_t code = 3;
    assert(send_frame(fds[0], MSG_EXIT, &code, sizeof code) == 0);
    assert(recv_frame(fds[1], &type, payload, &length) == 0);
    assert(type == MSG_EXIT && length == 4 && *(int32_t *)payload == 3);

    assert(send_frame(fds[0], MSG_TRACE, "", 0) == 0);
    assert(recv_frame(fds[1], &type, payload, &length) == 0);
    assert(type == MSG_TRACE && length == 0);

    assert(send_frame(fds[0], MSG_STDOUT, payload, MAX_PAYLOAD + 1) == -1);

    struct frame_header huge = { MSG_STDOUT, MAX_PAYLOAD + 1 };
    write_all(fds[0], &huge, sizeof huge);
    assert(recv_frame(fds[1], &type, payload, &length) == -1);

    struct frame_header bogus = { 99, 0 };
    write_all(fds[0], &bogus, sizeof bogus);
    assert(recv_frame(fds[1], &type, payload, &length) == -1);

    struct frame_header cut = { MSG_STDOUT, 10 };
    write_all(fds[0], &cut, sizeof cut);
    write_all(fds[0], "abc", 3);
    close(fds[0]);
    assert(recv_frame(fds[1], &type, payload, &length) == -1);

    puts("proto_test: all passed");
    return 0;
}
