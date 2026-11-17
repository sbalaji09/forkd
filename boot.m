#import <Foundation/Foundation.h> // gives the basics: strings, URLs, arrays, and NSLog
#import <Virtualization/Virtualization.h> // Apple's VM framework where every VZ... class lives
#include <termios.h>
#include <unistd.h>

static struct termios originalTerminal;

// sets parameters associated with terminal
static void restoreTerminal(void) {
    tcsetattr(STDIN_FILENO, TCSANOW, &originalTerminal);
}

// we put terminal into raw mode so that we can type into the VM's shell directly
static void enterRawMode(void) {
    if (!isatty(STDIN_FILENO)) return;
    tcgetattr(STDIN_FILENO, &originalTerminal);
    atexit(restoreTerminal);
    struct termios raw = originalTerminal;
    cfmakeraw(&raw);
    raw.c_oflag |= OPOST;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
}

// new class that inherits from NSObject
@interface VMDelegate : NSObject <VZVirtualMachineDelegate>
@end

// two methods
@implementation VMDelegate
// called when Linux shuts itself down and in that case, we exit with 0
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
    NSLog(@"guest shut down");
    exit(0);
}

// if VM crashes, we print why and exit with 1
- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
    NSLog(@"vm stopped with error: %@", error.localizedDescription);
    exit(1);
}
@end

static VMDelegate *delegate;

int main(void) {
    // block that releases temporary objects when it ends
    // compiler automatically adds cleanup for memory in heap
    @autoreleasepool {
        // framework takes file locations as NSURL objects (represents the location of a resource in Objective-C)
        NSURL *kernelURL = [NSURL fileURLWithPath:@"guest/Image"];
        // two-step Objective-C way to make an object where alloc reserves the memory and initWithKernelURL: fills it in
        VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:kernelURL];
        // points at the initrd and without it, the kernel boots and panics because there is no first program to run
        loader.initialRamdiskURL = [NSURL fileURLWithPath:@"guest/initramfs-virt"];
        // text the kernel receives at startup which tells ito print its log 
        loader.commandLine = @"console=hvc0";

        // read the settings set back so you can see the object holds what you gave it
        NSLog(@"kernel:  %@", loader.kernelURL.path);
        NSLog(@"initrd:  %@", loader.initialRamdiskURL.path);
        NSLog(@"cmdline: %@", loader.commandLine);

        // makes an empty configuration and fills in all its fields with the variables from above
        VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
        config.bootLoader = loader; // previous loader
        config.CPUCount = 1; // VM gets one virtual CPU core
        config.memorySize = 512ull * 1024 * 1024; // how much memory = 1024 x 1024 x 1024

        // wraps the program's stdin and stdout
        NSFileHandle *in = [NSFileHandle fileHandleWithStandardInput];
        NSFileHandle *out = [NSFileHandle fileHandleWithStandardOutput];

        // host's end of the cable (guest reads what you type from stdin and writes its output to stdout)
        VZFileHandleSerialPortAttachment *attachment =
            [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:in
                                                              fileHandleForWriting:out];
        // virtual console device inside the VM
        VZVirtioConsoleDeviceSerialPortConfiguration *console =
            [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
        // configuration accepts a list of ports so the one console goes inside an array
        console.attachment = attachment;
        config.serialPorts = @[ console ];

        // checks the whole configuration before anything runs like whether memory is within limits and the files exist
        NSError *error = nil;
        if (![config validateWithError:&error]) {
            NSLog(@"invalid config: %@", error.localizedDescription);
            return 1;
        }
        NSLog(@"config is valid");

        // actually creates the VM
        VZVirtualMachine *vm = [[VZVirtualMachine alloc] initWithConfiguration:config];
        NSLog(@"vm created, state = %ld", (long)vm.state);

        delegate = [[VMDelegate alloc] init];
        vm.delegate = delegate;

        enterRawMode();

        // this actually starts the VM by beginning booting and returning immediately
        [vm startWithCompletionHandler:^(NSError *startError) {
            if (startError) {
                NSLog(@"start failed: %@", startError.localizedDescription);
                exit(1);
            }
            NSLog(@"vm started");
        }];

        // stops main returning and exiting the program before the VM starts up
        // hands the main thread to the system's event loop and never returns
        dispatch_main();
    }
    return 0;
}
