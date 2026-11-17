#import <Foundation/Foundation.h> // gives the basics: strings, URLs, arrays, and NSLog
#import <Virtualization/Virtualization.h> // Apple's VM framework where every VZ... class lives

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
    }
    return 0;
}
