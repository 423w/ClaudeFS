// test_host_cocoa.mm: test_host_platform.h for macOS. Compiled with ARC.
//
// The argument is the bundle folder CFS.clap. The process is an NSApplication that is never shown in the Dock
// and never activated, and its host window is never ordered on screen, so running the test does not disturb
// whatever the user is doing. Mouse events are built by hand and handed to the view's own methods: nothing is
// posted to the system's event queue (that would move the real pointer's clicks, and need permissions).
#include "test_host_platform.h"

#import <Cocoa/Cocoa.h>

#include <dlfcn.h>

#include <cstdio>

namespace hostplat {

const char* const kLoadCallName = "dlopen";
const char* const kWindowName = "Cocoa";
const char* const kGpuName = "Metal";
const bool kHostSetsScale = false;

namespace {

/// The host windows that are open (ARC releases a window when it leaves this array).
NSMutableArray<NSWindow*>* windows()
{
    static NSMutableArray<NSWindow*>* list = [NSMutableArray array];
    return list;
}

} // namespace

void* loadLibrary(const char* path)
{
    @autoreleasepool {
        // Read the bundle's Info.plist to find the executable, as a DAW does, then load that file.
        NSBundle* bundle = [NSBundle bundleWithPath:@(path)];
        NSString* executable = bundle.executablePath;
        if (!executable) {
            std::printf("    (not a bundle with an executable: %s)\n", path);
            return nullptr;
        }
        void* library = dlopen(executable.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (!library)
            std::printf("    (%s)\n", dlerror());
        return library;
    }
}

void* findSymbol(void* library, const char* name) { return dlsym(library, name); }

// (macOS never really unloads a library that contains Objective-C classes; dlclose just drops our reference.)
void unloadLibrary(void* library) { dlclose(library); }

void* createHostWindow()
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited]; // no Dock icon, no focus stealing
        NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1400, 900)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        w.releasedWhenClosed = NO; // ARC owns it
        [windows() addObject:w];
        return (__bridge void*)w.contentView;
    }
}

void destroyHostWindow(void* host)
{
    @autoreleasepool {
        NSWindow* w = ((__bridge NSView*)host).window;
        [w close];
        [windows() removeObject:w];
    }
}

void* findEditorView(void* host)
{
    @autoreleasepool {
        for (NSView* child in ((__bridge NSView*)host).subviews)
            if ([NSStringFromClass(child.class) hasPrefix:@"CFS_EditorView"])
                return (__bridge void*)child;
        return nullptr;
    }
}

void sendMouse(void* viewPointer, Mouse what, int x, int y)
{
    @autoreleasepool {
        NSView* view = (__bridge NSView*)viewPointer;
        const NSEventType type = what == Mouse::Move   ? NSEventTypeMouseMoved
                                 : what == Mouse::Down ? NSEventTypeLeftMouseDown
                                 : what == Mouse::Drag ? NSEventTypeLeftMouseDragged
                                                       : NSEventTypeLeftMouseUp;
        // Events carry WINDOW coordinates (origin bottom left); the conversion undoes the view's flip.
        NSEvent* e = [NSEvent mouseEventWithType:type
                                        location:[view convertPoint:NSMakePoint(x, y) toView:nil]
                                   modifierFlags:0
                                       timestamp:NSProcessInfo.processInfo.systemUptime
                                    windowNumber:view.window.windowNumber
                                         context:nil
                                     eventNumber:0
                                      clickCount:what == Mouse::Move || what == Mouse::Drag ? 0 : 1
                                        pressure:what == Mouse::Down || what == Mouse::Drag ? 1.0f : 0.0f];
        switch (what) {
        case Mouse::Move: [view mouseMoved:e]; break;
        case Mouse::Down: [view mouseDown:e]; break;
        case Mouse::Drag: [view mouseDragged:e]; break;
        case Mouse::Up: [view mouseUp:e]; break;
        }
    }
}

// ImGui's Metal backend returns its vertex buffers to its cache through the main queue. Without this, a test
// that never runs a run loop would allocate new buffers for every frame (and time those allocations).
void idle()
{
    @autoreleasepool {
        while (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, true) == kCFRunLoopRunHandledSource) {
        }
    }
}

} // namespace hostplat
