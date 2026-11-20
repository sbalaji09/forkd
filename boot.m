#import <Foundation/Foundation.h> // gives the basics: strings, URLs, arrays, and NSLog
#import <Virtualization/Virtualization.h> // Apple's VM framework where every VZ... class lives
#include <fcntl.h>
#include <signal.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>
#include "proto.h"

#define GUEST_PORT 1024

// new class that inherits from NSObject
@interface VMDelegate : NSObject <VZVirtualMachineDelegate>
@end

// two methods
@implementation VMDelegate
// called when Linux shuts itself down before the command finished, which means something went wrong in the guest
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
    fprintf(stderr, "boot: guest shut down unexpectedly (see guest/console.log)\n");
    exit(255);
}

// if VM crashes, we print why and exit with 1
- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
    fprintf(stderr, "boot: vm stopped with error: %s\n", error.localizedDescription.UTF8String);
    exit(255);
}
@end

static VMDelegate *delegate;
static char guestPayload[MAX_PAYLOAD];
static char commandPayload[MAX_PAYLOAD];
static uint32_t commandLength;
static const char *workspacePath;
static const char *sourcePath;

static int parseArgs(int argc, char *argv[]) {
    int i = 1;
    while (i < argc && argv[i][0] == '-' && strcmp(argv[i], "--") != 0) {
        if (strcmp(argv[i], "-w") == 0 && i + 1 < argc) {
            workspacePath = argv[i + 1];
            i += 2;
        } else if (strcmp(argv[i], "--from") == 0 && i + 1 < argc) {
            sourcePath = argv[i + 1];
            i += 2;
        } else {
            return -1;
        }
    }
    if (i < argc && strcmp(argv[i], "--") == 0) i++;
    if (i >= argc || (sourcePath && !workspacePath)) return -1;
    commandLength = 0;
    for (; i < argc; i++) {
        size_t n = strlen(argv[i]) + 1;
        if (commandLength + n > MAX_PAYLOAD) return -1;
        memcpy(commandPayload + commandLength, argv[i], n);
        commandLength += (uint32_t)n;
    }
    return 0;
}

// function initialization for talking to the VM also known as the guest
static void talkToGuest(VZVirtualMachine *vm, int attemptsLeft) {
    // creates this vsock for the host (the user) to be able to talk to
    VZVirtioSocketDevice *socketDevice = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;

    // we then connect to the vsock through ports
    [socketDevice connectToPort:GUEST_PORT completionHandler:^(VZVirtioSocketConnection *connection, NSError *connectError) {
        if (connectError) {
            if (attemptsLeft == 0) {
                fprintf(stderr, "boot: could not reach guest: %s\n", connectError.localizedDescription.UTF8String);
                exit(255);
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                talkToGuest(vm, attemptsLeft - 1);
            });
            return;
        }

        // getting access to the connection
        int fd = connection.fileDescriptor;
        send_frame(fd, MSG_EXEC, commandPayload, commandLength);

        // waits for the command's results and then displays the guest's output
        uint32_t type, length;
        int32_t exitCode = -1;
        while (recv_frame(fd, &type, guestPayload, &length) == 0) {
            if (type == MSG_STDOUT) {
                fwrite(guestPayload, 1, length, stdout);
                fflush(stdout);
            } else if (type == MSG_STDERR) {
                fwrite(guestPayload, 1, length, stderr);
            // detects when the command has finished
            } else if (type == MSG_EXIT && length == sizeof exitCode) {
                memcpy(&exitCode, guestPayload, sizeof exitCode);
                break;
            }
        }

        // reports the result and shuts things down
        if (exitCode < 0) {
            fprintf(stderr, "boot: lost connection to guest before the command finished\n");
            exitCode = 255;
        }
        [connection close];

        [vm stopWithCompletionHandler:^(NSError *stopError) {
            exit(exitCode);
        }];
    }];
}

int main(int argc, char *argv[]) {
    if (parseArgs(argc, argv) != 0) {
        fprintf(stderr, "usage: %s [-w <workspace-dir> [--from <repo>]] -- <command> [args...]\n", argv[0]);
        return 2;
    }
    if (sourcePath && clonefile(sourcePath, workspacePath, 0) != 0) {
        fprintf(stderr, "boot: cloning %s to %s: %s\n", sourcePath, workspacePath, strerror(errno));
        return 2;
    }
    struct stat st;
    if (workspacePath && (stat(workspacePath, &st) != 0 || !S_ISDIR(st.st_mode))) {
        fprintf(stderr, "boot: %s is not a directory\n", workspacePath);
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);

    // block that releases temporary objects when it ends
    // compiler automatically adds cleanup for memory in heap
    @autoreleasepool {
        // framework takes file locations as NSURL objects (represents the location of a resource in Objective-C)
        NSURL *kernelURL = [NSURL fileURLWithPath:@"guest/Image"];
        // two-step Objective-C way to make an object where alloc reserves the memory and initWithKernelURL: fills it in
        VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:kernelURL];
        // points at the initrd and without it, the kernel boots and panics because there is no first program to run
        loader.initialRamdiskURL = [NSURL fileURLWithPath:@"guest/initrd"];
        // text the kernel receives at startup which tells ito print its log 
        loader.commandLine = @"console=hvc0";

        // makes an empty configuration and fills in all its fields with the variables from above
        VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
        config.bootLoader = loader; // previous loader
        config.CPUCount = 1; // VM gets one virtual CPU core
        config.memorySize = 512ull * 1024 * 1024; // how much memory = 1024 x 1024 x 1024

        int logFd = open("guest/console.log", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (logFd < 0) {
            perror("boot: guest/console.log");
            return 255;
        }
        NSFileHandle *out = [[NSFileHandle alloc] initWithFileDescriptor:logFd closeOnDealloc:YES];

        // host's end of the cable (guest gets no input, and its console output goes to guest/console.log)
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

        if (workspacePath) {
            NSURL *workspaceURL = [NSURL fileURLWithPath:@(workspacePath)];
            VZSharedDirectory *sharedDir = [[VZSharedDirectory alloc] initWithURL:workspaceURL readOnly:NO];
            VZVirtioFileSystemDeviceConfiguration *fs =
                [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:@"workspace"];
            fs.share = [[VZSingleDirectoryShare alloc] initWithDirectory:sharedDir];
            config.directorySharingDevices = @[ fs ];
        }

        // checks the whole configuration before anything runs like whether memory is within limits and the files exist
        NSError *error = nil;
        if (![config validateWithError:&error]) {
            fprintf(stderr, "boot: invalid config: %s\n", error.localizedDescription.UTF8String);
            return 255;
        }

        // actually creates the VM
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];

        delegate = [[VMDelegate alloc] init];
        vm.delegate = delegate;

        // this actually starts the VM by beginning booting and returning immediately
        [vm startWithCompletionHandler:^(NSError *startError) {
            if (startError) {
                fprintf(stderr, "boot: start failed: %s\n", startError.localizedDescription.UTF8String);
                exit(255);
            }
            talkToGuest(vm, 50);
        }];

        // stops main returning and exiting the program before the VM starts up
        // hands the main thread to the system's event loop and never returns
        dispatch_main();
    }
    return 0;
}
