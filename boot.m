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
    }
    return 0;
}
