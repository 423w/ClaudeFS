// dev_ui_cocoa.mm: the macOS DevUi: a Cocoa window + Metal + Dear ImGui. Compare with dev_ui.cpp (Win32 + D3D11):
// same class, same frame loop, different plumbing. Compiled with ARC, so Objective-C objects held in C++ members
// are released automatically.
//
// We use ImGui's stock Cocoa input backend (imgui_impl_osx). It installs an event monitor for the whole
// process, which is fine here because the process is ours. (The CLAP editor lives in a DAW's process and has
// its own NSView instead.)
//
// There is no app bundle and no nib: a command-line program becomes a GUI app with a few NSApplication calls.
//
// One difference from a game-style loop worth knowing: while the user drags the window's edge or title bar,
// AppKit runs its own modal loop inside sendEvent:, so beginFrame() does not return until the drag ends and
// the picture stretches or freezes. Audio is unaffected (it runs on CoreAudio's own thread). Windows does the
// same with its modal size/move loop.
#include "dev_ui.h"

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <imgui.h>
#include <imgui_impl_metal.h>
#include <imgui_impl_osx.h>

#include <unistd.h>

#include <algorithm>
#include <cstdio>

// Flags the AppKit callbacks raise and beginFrame() reads. A plain struct, so the Objective-C object does not
// need to know about DevUi's private Impl.
namespace {
struct WindowFlags {
    bool closeRequested = false;
    bool windowWasDragged = false; // a title-bar drag or live resize just ended
};
} // namespace

// Objective-C class names are global to the whole process, hence the CFS prefix.
@interface CFSDevUiController : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, assign) WindowFlags* flags;
@end

@implementation CFSDevUiController
// The red button. NO: we do not let AppKit tear the window down; beginFrame() returns false and the caller
// leaves its loop normally.
- (BOOL)windowShouldClose:(NSWindow*)sender
{
    (void)sender;
    self.flags->closeRequested = true;
    return NO;
}
// Cmd+Q from our menu.
- (void)quit:(id)sender
{
    (void)sender;
    self.flags->closeRequested = true;
}
// Quit from the Dock or at logout. The default ends in exit(), which would skip every C++ destructor,
// including the one that closes the audio device. So refuse, and close the same way as the red button.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender
{
    (void)sender;
    self.flags->closeRequested = true;
    return NSTerminateCancel;
}
- (void)windowDidMove:(NSNotification*)notification
{
    (void)notification;
    self.flags->windowWasDragged = true;
}
- (void)windowDidEndLiveResize:(NSNotification*)notification
{
    (void)notification;
    self.flags->windowWasDragged = true;
}
@end

// The view ImGui is drawn into: its backing layer is a CAMetalLayer.
@interface CFSDevUiView : NSView
@end

@implementation CFSDevUiView
- (CALayer*)makeBackingLayer
{
    return [CAMetalLayer layer];
}
// ImGui's backend has a hidden subview that receives key events and passes the unused ones up to us. An
// unhandled keyDown ends in the system beep, so every QWERTY note would beep. Swallowing them here stops that;
// ImGui has already seen the event by then. (Menu shortcuts like Cmd+Q are matched before keyDown.)
- (void)keyDown:(NSEvent*)event
{
    (void)event;
}
- (void)keyUp:(NSEvent*)event
{
    (void)event;
}
@end

namespace fss::devui {

namespace {

constexpr float kFontPoints = 16.0f;
constexpr useconds_t kHiddenSleepUs = 15000; // ~60 frames/s at most while nothing is on screen

// Loads the UI font, rasterized for a display with `scale` pixels per point.
//
// Cocoa works in points, and on a Retina screen one point is 2x2 pixels. RasterizerDensity (ImGui 1.91) bakes
// the glyphs at `scale` times the resolution while every metric stays in points. The alternative (load at
// 16*scale and shrink with io.FontGlobalScale) would change Fonts[0]->FontSize, which callers use as their
// layout unit.
void loadFont(float scale)
{
    ImGuiIO& io = ImGui::GetIO();
    io.Fonts->Clear();
    ImFontConfig cfg;
    cfg.RasterizerDensity = scale;
    // SF, the system font, is a variable font; ImGui's stb_truetype reads its default instance (Regular).
    constexpr const char* kSystemFont = "/System/Library/Fonts/SFNS.ttf";
    if (access(kSystemFont, R_OK) != 0 || !io.Fonts->AddFontFromFileTTF(kSystemFont, kFontPoints, &cfg)) {
        cfg.SizePixels = kFontPoints;
        io.Fonts->AddFontDefault(&cfg);
    }
}

// A minimal menu bar. Without one there is no Cmd+Q.
void createMenu(CFSDevUiController* controller)
{
    NSMenu* bar = [[NSMenu alloc] init];
    NSMenuItem* appItem = [[NSMenuItem alloc] init];
    [bar addItem:appItem];
    NSMenu* appMenu = [[NSMenu alloc] init];
    NSMenuItem* quit = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(quit:) keyEquivalent:@"q"];
    quit.target = controller;
    [appMenu addItem:quit];
    appItem.submenu = appMenu;
    NSApp.mainMenu = bar;
}

} // namespace

struct DevUi::Impl {
    WindowFlags flags;
    NSWindow* window = nil;
    CFSDevUiView* view = nil;
    CAMetalLayer* layer = nil; // the view's backing layer
    CFSDevUiController* controller = nil; // NSApp and the window hold their delegates weakly; we own it
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<CAMetalDrawable> drawable = nil; // this frame's screen image; nil = nothing visible, do not render
    float fontScale = 0.0f;             // backing scale the font was rasterized for
    bool contextReady = false;
    bool osxReady = false;
    bool metalReady = false;

    // Handles everything AppKit has queued, without blocking (distantPast = "do not wait").
    void pumpEvents()
    {
        for (;;) {
            NSEvent* event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                untilDate:[NSDate distantPast]
                                                   inMode:NSDefaultRunLoopMode
                                                  dequeue:YES];
            if (event == nil)
                break;
            [NSApp sendEvent:event]; // ImGui's event monitor sees it on the way through
        }
    }

    void destroy()
    {
        if (metalReady) {
            ImGui_ImplMetal_Shutdown();
            metalReady = false;
        }
        if (osxReady) {
            ImGui_ImplOSX_Shutdown(); // also removes the event monitor
            osxReady = false;
        }
        if (contextReady) {
            ImGui::DestroyContext();
            contextReady = false;
        }
        drawable = nil;
        if (window) {
            window.delegate = nil;
            [window close]; // releasedWhenClosed is NO, so ARC alone frees it
            window = nil;
        }
        if (controller) {
            NSApp.delegate = nil;
            NSApp.mainMenu = nil;
            controller = nil;
        }
        view = nil;
        layer = nil;
        queue = nil;
        device = nil;
    }
};

DevUi::DevUi() : impl_(std::make_unique<Impl>()) {}

DevUi::~DevUi()
{
    @autoreleasepool {
        impl_->destroy();
    }
}

bool DevUi::open(const char* title, int width, int height)
{
    @autoreleasepool {
        Impl& s = *impl_;

        s.device = MTLCreateSystemDefaultDevice();
        if (!s.device) {
            std::fprintf(stderr, "devui: no Metal device\n");
            return false;
        }
        s.queue = [s.device newCommandQueue];
        if (!s.queue) {
            std::fprintf(stderr, "devui: could not create a Metal command queue\n");
            return false;
        }

        // Holding a letter key on macOS normally opens the accent picker (e, e-acute, ...) in text views, and
        // our notes are held letter keys. registerDefaults only affects this process and writes nothing.
        // It must happen before the text input system starts.
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"ApplePressAndHoldEnabled" : @NO}];

        [NSApplication sharedApplication];
        // Regular = Dock icon, menu bar, can take keyboard focus. A bare executable does not start that way.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        s.controller = [[CFSDevUiController alloc] init];
        s.controller.flags = &s.flags;
        NSApp.delegate = s.controller;
        createMenu(s.controller);
        [NSApp finishLaunching];

        // Width and height are in points. Never larger than 90 % of the screen minus menu bar and Dock.
        const NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        CGFloat w = width, h = height;
        if (NSScreen* screen = NSScreen.mainScreen) {
            const NSRect visible = screen.visibleFrame;
            const NSRect limit = [NSWindow contentRectForFrameRect:NSMakeRect(0, 0, visible.size.width * 0.9,
                                                                             visible.size.height * 0.9)
                                                         styleMask:style];
            w = std::min(w, limit.size.width);
            h = std::min(h, limit.size.height);
        }
        const NSRect content = NSMakeRect(0, 0, w, h);
        s.window = [[NSWindow alloc] initWithContentRect:content
                                               styleMask:style
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
        if (!s.window) {
            std::fprintf(stderr, "devui: could not create the window\n");
            return false;
        }
        s.window.releasedWhenClosed = NO; // the default would release it behind ARC's back
        NSString* name = [NSString stringWithUTF8String:title]; // nil if not valid UTF-8
        s.window.title = name != nil ? name : @"CFS";
        s.window.delegate = s.controller;
        s.window.acceptsMouseMovedEvents = YES; // off by default; needed for hover highlights and tooltips

        s.view = [[CFSDevUiView alloc] initWithFrame:content];
        s.view.wantsLayer = YES; // calls makeBackingLayer
        s.layer = static_cast<CAMetalLayer*>(s.view.layer);
        s.layer.device = s.device;
        s.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        s.layer.maximumDrawableCount = 2; // like the 2-buffer swap chain on Windows: less input-to-screen delay
        s.window.contentView = s.view;

        [s.window center];
        [s.window makeKeyAndOrderFront:nil];
        // macOS 14's [NSApp activate] is only a request, which the frontmost app can ignore: launched from a
        // terminal, the window then opened hidden behind it. The older call still brings it forward.
        [NSApp activateIgnoringOtherApps:YES];
        [s.window orderFrontRegardless];

        IMGUI_CHECKVERSION();
        ImGui::CreateContext();
        s.contextReady = true;
        ImGuiIO& io = ImGui::GetIO();
        io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
        io.IniFilename = nullptr; // no imgui.ini appearing in whatever folder the program is run from
        ImGui::StyleColorsDark();
        // No ScaleAllSizes here, unlike Windows: sizes are in points and macOS does the pixel scaling.
        s.fontScale = static_cast<float>(s.window.backingScaleFactor);
        loadFont(s.fontScale);

        s.osxReady = ImGui_ImplOSX_Init(s.view);
        s.metalReady = ImGui_ImplMetal_Init(s.device);
        // Normally created by the first ImGui_ImplMetal_NewFrame, but that is skipped while the window is
        // hidden, and ImGui::NewFrame() needs the font atlas to exist even then.
        if (!s.osxReady || !s.metalReady || !ImGui_ImplMetal_CreateDeviceObjects(s.device)) {
            std::fprintf(stderr, "devui: ImGui backend setup failed\n");
            return false;
        }
        return true;
    }
}

bool DevUi::beginFrame()
{
    @autoreleasepool {
        Impl& s = *impl_;
        if (!s.metalReady)
            return false;

        s.pumpEvents();
        if (s.flags.closeRequested) {
            [s.window orderOut:nil]; // disappear now, not after the caller has shut down audio
            return false;
        }

        // Retina: the layer's pixel size is its point size times the screen's scale, and both can change
        // (resize, or a drag to a screen with a different density).
        const CGFloat scale = s.window.backingScaleFactor;
        if (static_cast<float>(scale) != s.fontScale) {
            s.fontScale = static_cast<float>(scale);
            loadFont(s.fontScale);
            ImGui_ImplMetal_DestroyFontsTexture();
            ImGui_ImplMetal_CreateFontsTexture(s.device);
        }
        const NSSize points = s.view.bounds.size;
        s.layer.contentsScale = scale;
        s.layer.drawableSize = CGSizeMake(points.width * scale, points.height * scale);

        // Ask for the next screen image. This BLOCKS until one is free, and that wait is what paces the loop
        // to the display's refresh rate (the job Present(1) does on Windows).
        s.drawable = nil;
        const bool onScreen = !s.window.miniaturized && (s.window.occlusionState & NSWindowOcclusionStateVisible) != 0;
        if (onScreen && points.width > 0 && points.height > 0)
            s.drawable = [s.layer nextDrawable];
        if (s.drawable == nil) {
            // Minimized, fully covered, or screen off: nothing to wait on, so nap rather than spin a core.
            // The ImGui frame still runs, so the caller's per-frame logic (and --frames N) carries on.
            usleep(kHiddenSleepUs);
        } else {
            // We just waited up to a frame; pick up the input that arrived meanwhile so it shows now.
            s.pumpEvents();
            if (!NSEqualSizes(points, s.view.bounds.size))
                s.drawable = nil; // resized underneath us: the image is the wrong size, skip this one
        }

        ImGuiIO& io = ImGui::GetIO();
        if (s.flags.windowWasDragged) {
            // AppKit's drag loop eats the mouse-up, so ImGui would think the button is still held and
            // ignore the next click.
            s.flags.windowWasDragged = false;
            if ((NSEvent.pressedMouseButtons & 1) == 0)
                io.AddMouseButtonEvent(0, false);
        }

        if (s.drawable != nil) {
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = s.drawable.texture;
            ImGui_ImplMetal_NewFrame(pass); // only reads the pixel format
        }
        ImGui_ImplOSX_NewFrame(s.view); // display size, Retina scale, frame time, cursor shape
        ImGui::NewFrame();
        return true;
    }
}

void DevUi::endFrame()
{
    @autoreleasepool {
        Impl& s = *impl_;
        ImGui::Render(); // always: every NewFrame() must be finished, drawn or not
        if (s.drawable == nil)
            return;

        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = s.drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.08, 0.10, 1.0);

        id<MTLCommandBuffer> commands = [s.queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), commands, encoder);
        [encoder endEncoding];
        // The layer's displaySyncEnabled (on by default) shows it at the next refresh: vsync.
        [commands presentDrawable:s.drawable];
        [commands commit];
        s.drawable = nil;
    }
}

void DevUi::requestClose()
{
    impl_->flags.closeRequested = true; // same effect as the red button, seen by the next beginFrame()
}

} // namespace fss::devui
