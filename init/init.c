#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <linux/vm_sockets.h>

#define PORT 1024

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

int main(void) {
    // starts by making device files available
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);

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

    // loads the vsock drivers
    load_module("/modules/vsock.ko");
    load_module("/modules/vmw_vsock_virtio_transport_common.ko");
    load_module("/modules/vmw_vsock_virtio_transport.ko");

    // creates the server socket
    int server = socket(AF_VSOCK, SOCK_STREAM, 0);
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
    
    // waits for connections forever
    for (;;) {
        int client = accept(server, NULL, NULL);
        if (client < 0) continue;
        // reads incoming data and prints it
        char buf[256];
        ssize_t n = read(client, buf, sizeof buf - 1);
        if (n > 0) {
            buf[n] = '\0';
            printf("init: host said \"%s\"\n", buf);
            dprintf(client, "hello from guest, you said: %s", buf);
        }
        close(client);
    }
}
