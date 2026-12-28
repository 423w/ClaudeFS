// editor_cocoa.mm: see editor_window.h. The macOS twin of editor_win32.cpp: an NSView with a Metal layer
// inside the host's NSView, one ImGui context per editor, and a 60 Hz NSTimer. Compiled with ARC (the compiler
// inserts retain/release for Objective-C objects, including the id<...> members of the C++ struct below).
//
// Differences from the Windows version, and why:
//   - NO imgui_impl_osx (ImGui's ready-made Cocoa input backend). It installs an NSEvent monitor for the whole
//     PROCESS, which in a plugin means reading the DAW's events. We only look at events the system delivers to
//     our own view, and translate them into ImGuiIO calls ourselves (~100 lines);
//   - sizes are POINTS. A Retina screen has 2 pixels per point; ImGui lays out in points and we tell it the
//     ratio (DisplayFramebufferScale), so only the font atlas and the render target know about pixels;
//   - never stall the host's UI thread: no vsync wait, and a frame is SKIPPED (not waited for) when the GPU or
//     the window server is behind. A window nobody can see is not drawn at all.
#include "editor_window.h"

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <imgui.h>
#include <imgui_impl_metal.h>

#include <algorithm>
#include <atomic>
#include <cfloat>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <memory>
#include <string>
#include <vector>

// OBJECTIVE-C CLASS NAMES ARE GLOBAL TO THE PROCESS, unlike C++ names inside a plugin's own binary. A DAW may
// load two builds of CFS (or a fork of it) at once; if both define "EditorView", the runtime keeps one and both
// plugins use it, with the other build's ivar layout: a crash. So the name carries the product and version:
// CMake defines CFS_EDITOR_VIEW_CLASS as e.g. CFS_EditorView_0_6_1. (The test host looks for the prefix.)
#ifndef CFS_EDITOR_VIEW_CLASS
#error "CFS_EDITOR_VIEW_CLASS must be defined by the build (hosts/clap/CMakeLists.txt)"
#endif

namespace fss::plugin {
namespace {

/// What the view reports to its owner. EditorWindow::Impl is private to the class, and an @interface cannot
/// name it, so the view talks to this small interface instead.
struct ViewClient {
    virtual void onMouse(NSEvent* e) = 0;
    virtual void onMouseExited() = 0;
    virtual void onScroll(NSEvent* e) = 0;
    /// True if the editor used the key; false means "not ours, give it to the host".
    virtual bool onKey(NSEvent* e, bool down) = 0;
    virtual bool onKeyEquivalent(NSEvent* e) = 0;
    virtual void onFlags(NSEvent* e) = 0;
    virtual void onFocusLost() = 0;
    virtual void onTick() = 0;
    virtual void onResized() = 0;

protected:
    ~ViewClient() = default;
};

} // namespace
} // namespace fss::plugin

@interface CFS_EDITOR_VIEW_CLASS : NSView
// A plain (non-owning) pointer, set to null by destroy(). If anything still holds the view after that (a queued
// event, the host), every handler below finds null and does nothing.
@property (nonatomic, assign) fss::plugin::ViewClient* client;
@end

@implementation CFS_EDITOR_VIEW_CLASS

- (CALayer*)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isFlipped { return YES; } // origin at the TOP left, like Win32 and like ImGui
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
// A click on an inactive plugin window should turn the knob, not just activate the window.
- (BOOL)acceptsFirstMouse:(NSEvent*)event { return YES; }
// Hosts with "movable by background" windows would otherwise drag the window along with the knob.
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    for (NSTrackingArea* a in [self.trackingAreas copy])
        if (a.owner == self)
            [self removeTrackingArea:a];
    // ActiveAlways: plugin windows are often not the key window, and hovering should still highlight and show
    // tooltips. InVisibleRect: AppKit keeps the rectangle equal to what is visible, so we never resize it.
    const NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways |
                                       NSTrackingInVisibleRect | NSTrackingEnabledDuringMouseDrag;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:opts owner:self userInfo:nil]];
}

- (void)mouseDown:(NSEvent*)e
{
    [self.window makeFirstResponder:self]; // so typing (the preset name) comes to us
    if (self.client)
        self.client->onMouse(e);
}
- (void)rightMouseDown:(NSEvent*)e
{
    [self.window makeFirstResponder:self];
    if (self.client)
        self.client->onMouse(e);
}
- (void)otherMouseDown:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)mouseUp:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)rightMouseUp:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)otherMouseUp:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)mouseMoved:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)mouseDragged:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)rightMouseDragged:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)otherMouseDragged:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)mouseEntered:(NSEvent*)e { if (self.client) self.client->onMouse(e); }
- (void)mouseExited:(NSEvent*)e { if (self.client) self.client->onMouseExited(); }
- (void)scrollWheel:(NSEvent*)e { if (self.client) self.client->onScroll(e); }

// "super" passes a key up the responder chain to the host, so the DAW's shortcuts and typing keyboard keep
// working while the editor has focus.
- (void)keyDown:(NSEvent*)e
{
    if (!(self.client && self.client->onKey(e, true)))
        [super keyDown:e];
}
- (void)keyUp:(NSEvent*)e
{
    if (!(self.client && self.client->onKey(e, false)))
        [super keyUp:e];
}
- (void)flagsChanged:(NSEvent*)e
{
    if (self.client)
        self.client->onFlags(e);
    [super flagsChanged:e];
}
// Cmd+key is offered to the window's views BEFORE keyDown, and then to the menu bar: without this, the DAW's
// Edit menu would take Cmd+V while the user is typing a preset name.
- (BOOL)performKeyEquivalent:(NSEvent*)e
{
    if (self.window.firstResponder == self && self.client && self.client->onKeyEquivalent(e))
        return YES;
    return [super performKeyEquivalent:e];
}
- (BOOL)resignFirstResponder
{
    if (self.client)
        self.client->onFocusLost(); // keys released elsewhere must not stay "held"
    return [super resignFirstResponder];
}

- (void)setFrameSize:(NSSize)size
{
    [super setFrameSize:size];
    if (self.client)
        self.client->onResized();
}
// Moved to a screen with another pixel density.
- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    if (self.client)
        self.client->onResized();
}

@end

namespace fss::plugin {

namespace {

constexpr double kFrameSeconds = 1.0 / 60.0;
// The layer owns 3 drawables. With at most 2 frames unfinished one is always free, so nextDrawable returns
// at once instead of blocking the host's UI thread.
constexpr int kMaxFramesInFlight = 2;
// Windows uses 15 px of Segoe UI. The Mac's system font is wider at the same size (at 15 the label
// "Oversample" lost its last letter on the FX page), so it is set one point smaller.
constexpr float kFontPoints = 14.0f;

/// Makes `ctx` ImGui's current context for one scope, then restores whatever was current before.
class ContextScope {
public:
    explicit ContextScope(ImGuiContext* ctx) : saved_(ImGui::GetCurrentContext()) { ImGui::SetCurrentContext(ctx); }
    ~ContextScope() { ImGui::SetCurrentContext(saved_); }
    ContextScope(const ContextScope&) = delete;
    ContextScope& operator=(const ContextScope&) = delete;

private:
    ImGuiContext* saved_;
};

void loadFonts(float pixelsPerPoint)
{
    ImGuiIO& io = ImGui::GetIO();
    io.Fonts->Clear();
    // The atlas is rasterized at PIXEL size (30 px on Retina) and drawn scaled back down to points: one texel
    // per screen pixel, so text is sharp. Fonts that ship with macOS; nothing is downloaded or bundled.
    // (SFNS is the system font. It is a "variable" font; stb_truetype ignores the variations and draws the
    // default instance, which is the regular weight.)
    ImFont* font = nullptr;
    for (const char* path : {"/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Supplemental/Arial.ttf",
                             "/System/Library/Fonts/Geneva.ttf"}) {
        // Check first: ImGui asserts on a missing file.
        if (!font && [NSFileManager.defaultManager isReadableFileAtPath:@(path)])
            font = io.Fonts->AddFontFromFileTTF(path, kFontPoints * pixelsPerPoint);
    }
    if (!font) {
        ImFontConfig cfg;
        cfg.SizePixels = 13.0f * pixelsPerPoint;
        io.Fonts->AddFontDefault(&cfg);
    }
    io.FontGlobalScale = 1.0f / pixelsPerPoint;
}

/// The keys ImGui needs for text editing. Position keys go by key code; letters go by the character they
/// type, so Cmd+A/C/V/X/Z follow the user's keyboard layout.
ImGuiKey keyFor(NSEvent* e)
{
    switch (e.keyCode) { // the values of Carbon's kVK_* constants
    case 48: return ImGuiKey_Tab;
    case 123: return ImGuiKey_LeftArrow;
    case 124: return ImGuiKey_RightArrow;
    case 125: return ImGuiKey_DownArrow;
    case 126: return ImGuiKey_UpArrow;
    case 116: return ImGuiKey_PageUp;
    case 121: return ImGuiKey_PageDown;
    case 115: return ImGuiKey_Home;
    case 119: return ImGuiKey_End;
    case 117: return ImGuiKey_Delete;
    case 51: return ImGuiKey_Backspace;
    case 49: return ImGuiKey_Space;
    case 36: return ImGuiKey_Enter;
    case 53: return ImGuiKey_Escape;
    case 76: return ImGuiKey_KeypadEnter;
    default: break;
    }
    NSString* c = e.charactersIgnoringModifiers.lowercaseString;
    if (c.length == 1) {
        const unichar u = [c characterAtIndex:0];
        if (u >= 'a' && u <= 'z')
            return static_cast<ImGuiKey>(ImGuiKey_A + (u - 'a'));
    }
    return ImGuiKey_None;
}

/// Report the modifier keys. We name the PHYSICAL keys (Super = Command); ImGui's macOS mode then swaps them,
/// so Command becomes io.KeyCtrl (Cmd+C copies, as a Mac user expects) and Control becomes io.KeySuper.
///
/// During mouse work we report Control as Command too. Two reasons: the editor says "hold Ctrl to drag
/// freely", and macOS-mode ImGui turns a Control+click into a RIGHT click, which would make Control+drag on a
/// knob do nothing. This editor has no right-click actions, so nothing is lost: Command and Control both work.
void addModifiers(ImGuiIO& io, NSEventModifierFlags flags, bool forMouse)
{
    const bool control = (flags & NSEventModifierFlagControl) != 0;
    const bool command = (flags & NSEventModifierFlagCommand) != 0;
    io.AddKeyEvent(ImGuiMod_Super, command || (control && forMouse));
    io.AddKeyEvent(ImGuiMod_Ctrl, control && !forMouse);
    io.AddKeyEvent(ImGuiMod_Shift, (flags & NSEventModifierFlagShift) != 0);
    io.AddKeyEvent(ImGuiMod_Alt, (flags & NSEventModifierFlagOption) != 0);
}

/// A 32-bit top-down BMP from BGRA pixels, the same bytes the Windows editor writes. The header is written
/// field by field (little-endian), because the structs that describe it live in windows.h.
bool writeBmp(const char* path, std::uint32_t w, std::uint32_t h, const std::vector<std::uint8_t>& bgra)
{
    std::vector<std::uint8_t> head;
    const auto put = [&head](std::uint32_t v, int bytes) {
        for (int k = 0; k < bytes; ++k)
            head.push_back(static_cast<std::uint8_t>(v >> (8 * k)));
    };
    const std::uint32_t headerBytes = 14 + 40;
    put(0x4D42, 2); // "BM"
    put(headerBytes + static_cast<std::uint32_t>(bgra.size()), 4);
    put(0, 4); // reserved
    put(headerBytes, 4);
    put(40, 4); // size of the info header
    put(w, 4);
    put(0u - h, 4); // negative height = rows top to bottom
    put(1, 2);      // planes
    put(32, 2);     // bits per pixel
    for (int k = 0; k < 6; ++k)
        put(0, 4); // compression (none), image size, resolution x/y, palette counts
    std::FILE* f = std::fopen(path, "wb");
    if (!f)
        return false;
    bool ok = std::fwrite(head.data(), 1, head.size(), f) == head.size();
    ok = std::fwrite(bgra.data(), 1, bgra.size(), f) == bgra.size() && ok;
    return std::fclose(f) == 0 && ok;
}

} // namespace

struct EditorWindow::Impl final : ViewClient {
    EditorModel& model;
    EditorState state;
    CFS_EDITOR_VIEW_CLASS* view = nil;
    CAMetalLayer* layer = nil;
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLTexture> offscreen = nil; // render target for forced frames (no window needed)
    NSTimer* timer = nil;
    ImGuiContext* ctx = nullptr;
    // Shared with the GPU completion handler, which runs on a Metal thread and may outlive this object.
    std::shared_ptr<std::atomic<int>> inFlight = std::make_shared<std::atomic<int>>(0);
    std::chrono::steady_clock::time_point lastFrame{};
    std::string clipboard; // ImGui wants a pointer that stays valid after the getter returns
    double pixelsPerPoint = 0.0;
    std::uint32_t width = kEditorWidth, height = kEditorHeight; // points
    unsigned buttonsDown = 0;                                   // bit per ImGui mouse button
    ImGuiMouseCursor cursor = ImGuiMouseCursor_Arrow;
    bool visible = false, rendering = false, mouseInside = false, fontsReady = false;

    explicit Impl(EditorModel& m) : model(m) {}

    bool create(NSView* parent)
    {
        device = MTLCreateSystemDefaultDevice();
        if (!device)
            return false;
        queue = [device newCommandQueue];
        if (!queue)
            return false;
        view = [[CFS_EDITOR_VIEW_CLASS alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
        view.client = this;
        view.wantsLayer = YES; // AppKit calls makeBackingLayer here
        view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever; // we draw on our own schedule
        view.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft; // don't stretch while resizing
        layer = static_cast<CAMetalLayer*>(view.layer);
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.opaque = YES;
        layer.framebufferOnly = YES; // only ever a render target: lets the GPU keep it compressed
        layer.displaySyncEnabled = NO; // don't wait for vsync on the host's UI thread
        layer.maximumDrawableCount = 3;
        layer.allowsNextDrawableTimeout = YES;
        // Our colours are sRGB values; say so, or a wide-gamut (P3) screen shows them oversaturated.
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        layer.colorspace = srgb;
        CGColorSpaceRelease(srgb);

        ImGuiContext* previous = ImGui::GetCurrentContext();
        ctx = ImGui::CreateContext();
        ImGui::SetCurrentContext(previous);
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        io.IniFilename = nullptr; // no imgui.ini next to the DAW
        io.LogFilename = nullptr;
        io.BackendPlatformName = "cfs_cocoa_view";
        io.BackendFlags |= ImGuiBackendFlags_HasMouseCursors;
        ImGuiPlatformIO& pio = ImGui::GetPlatformIO();
        pio.Platform_ClipboardUserData = this;
        pio.Platform_GetClipboardTextFn = [](ImGuiContext*) -> const char* {
            auto* self = static_cast<Impl*>(ImGui::GetPlatformIO().Platform_ClipboardUserData);
            NSString* s = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
            self->clipboard = s ? s.UTF8String : "";
            return self->clipboard.c_str();
        };
        pio.Platform_SetClipboardTextFn = [](ImGuiContext*, const char* text) {
            NSString* s = @(text);
            if (!s)
                return; // not valid UTF-8
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:s forType:NSPasteboardTypeString];
        };
        applyEditorStyle(1.0f); // sizes are points; macOS does the Retina scaling
        if (!ImGui_ImplMetal_Init(device))
            return false;
        [parent addSubview:view];
        return true;
    }

    void destroy()
    {
        stopTimer();
        if (view) {
            view.client = nullptr;
            [view removeFromSuperview];
            view = nil;
        }
        if (ctx) {
            // Let the GPU finish our frames before their buffers and textures go away (well under a frame).
            if (queue) {
                id<MTLCommandBuffer> fence = [queue commandBuffer];
                [fence commit];
                [fence waitUntilCompleted];
            }
            {
                const ContextScope scope(ctx);
                if (ImGui::GetIO().BackendRendererUserData)
                    ImGui_ImplMetal_Shutdown();
            }
            ImGui::DestroyContext(ctx);
            ctx = nullptr;
        }
        layer = nil;
        offscreen = nil;
        queue = nil;
        device = nil;
    }

    // ---- redraw -------------------------------------------------------------------------------------------

    void startTimer()
    {
        if (timer)
            return;
        // The block holds the view WEAKLY. An NSTimer retains its target, and the run loop retains the timer,
        // so a strong reference would keep the view alive (and ticking) for ever.
        __weak CFS_EDITOR_VIEW_CLASS* weak = view;
        timer = [NSTimer timerWithTimeInterval:kFrameSeconds
                                       repeats:YES
                                         block:^(NSTimer* t) {
                                           CFS_EDITOR_VIEW_CLASS* v = weak;
                                           if (!v)
                                               [t invalidate];
                                           else if (v.client)
                                               v.client->onTick();
                                         }];
        timer.tolerance = 0.002; // lets the system group wake-ups
        // Common modes, not just the default one: keep drawing while a menu or a window resize is tracking.
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    }

    void stopTimer()
    {
        [timer invalidate];
        timer = nil;
    }

    double currentScale() const
    {
        NSWindow* w = view.window;
        const double s = w ? w.backingScaleFactor : NSScreen.mainScreen.backingScaleFactor;
        return s > 0.0 ? s : 1.0;
    }

    /// Can anybody see the editor? (Not if the window is minimized, fully covered, or on another Space.)
    bool onScreen() const
    {
        NSWindow* w = view.window;
        return w && (w.occlusionState & NSWindowOcclusionStateVisible) != 0 && !view.isHiddenOrHasHiddenAncestor;
    }

    id<MTLTexture> offscreenTarget(NSUInteger w, NSUInteger h)
    {
        if (!offscreen || offscreen.width != w || offscreen.height != h) {
            MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:w
                                                                                        height:h
                                                                                     mipmapped:NO];
            d.usage = MTLTextureUsageRenderTarget;
            // The CPU reads it for snapshots. Unified memory (Apple Silicon) shares one copy; a discrete GPU
            // keeps two and has to be told to copy back ("Managed").
            d.storageMode = device.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
            offscreen = [device newTextureWithDescriptor:d];
        }
        return offscreen;
    }

    /// One frame. `force` (the test host) draws into an offscreen texture whether or not there is a visible
    /// window; the timer draws into the layer. `snapshotPath`: also write the frame to a BMP.
    bool render(bool force, const char* snapshotPath)
    {
        if (!ctx || !view || rendering || (!force && (!visible || !onScreen())))
            return false;
        // Skip rather than wait. Checked before ImGui::NewFrame, so queued input is kept for the next frame.
        if (!force && inFlight->load(std::memory_order_acquire) >= kMaxFramesInFlight)
            return false;
        // The pool frees this frame's temporary Objective-C objects now, not whenever the host drains its own.
        @autoreleasepool {
            const double scale = currentScale();
            const bool scaleChanged = scale != pixelsPerPoint;
            const NSSize points = view.bounds.size;
            const auto pxW = static_cast<NSUInteger>(std::lround(points.width * scale));
            const auto pxH = static_cast<NSUInteger>(std::lround(points.height * scale));
            if (pxW == 0 || pxH == 0)
                return false;

            id<CAMetalDrawable> drawable = nil;
            id<MTLTexture> target = nil;
            if (!force) {
                layer.contentsScale = scale;
                const CGSize pixels = CGSizeMake(static_cast<CGFloat>(pxW), static_cast<CGFloat>(pxH));
                if (!CGSizeEqualToSize(layer.drawableSize, pixels))
                    layer.drawableSize = pixels;
                drawable = [layer nextDrawable];
                target = drawable.texture;
            } else {
                target = offscreenTarget(pxW, pxH);
            }
            if (!target)
                return false;

            const ContextScope scope(ctx);
            rendering = true;
            ImGuiIO& io = ImGui::GetIO();
            if (scaleChanged) {
                pixelsPerPoint = scale;
                loadFonts(static_cast<float>(scale));
                if (fontsReady) { // on the first frame the backend creates the texture itself
                    ImGui_ImplMetal_DestroyFontsTexture();
                    ImGui_ImplMetal_CreateFontsTexture(device);
                }
            }
            io.DisplaySize = ImVec2(static_cast<float>(points.width), static_cast<float>(points.height));
            io.DisplayFramebufferScale = ImVec2(static_cast<float>(pxW) / io.DisplaySize.x,
                                                static_cast<float>(pxH) / io.DisplaySize.y);
            const auto now = std::chrono::steady_clock::now();
            const float dt = lastFrame.time_since_epoch().count() == 0
                                 ? static_cast<float>(kFrameSeconds)
                                 : std::chrono::duration<float>(now - lastFrame).count();
            io.DeltaTime = std::max(dt, 1e-5f); // ImGui requires > 0
            lastFrame = now;

            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.11, 0.12, 0.14, 1.0);

            ImGui_ImplMetal_NewFrame(pass);
            fontsReady = true;
            ImGui::NewFrame();
            drawEditor(model, state);
            ImGui::Render();

            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), cb, enc);
            [enc endEncoding];
            if (snapshotPath && target.storageMode == MTLStorageModeManaged) {
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit synchronizeResource:target];
                [blit endEncoding];
            }
            if (drawable) {
                [cb presentDrawable:drawable];
                const std::shared_ptr<std::atomic<int>> counter = inFlight;
                counter->fetch_add(1, std::memory_order_acq_rel);
                [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                  counter->fetch_sub(1, std::memory_order_acq_rel);
                }];
            }
            [cb commit];

            bool ok = true;
            if (snapshotPath) {
                [cb waitUntilCompleted]; // the only wait: we need the pixels
                std::vector<std::uint8_t> pixels(pxW * pxH * 4);
                [target getBytes:pixels.data()
                     bytesPerRow:pxW * 4
                      fromRegion:MTLRegionMake2D(0, 0, pxW, pxH)
                     mipmapLevel:0];
                for (std::size_t i = 3; i < pixels.size(); i += 4)
                    pixels[i] = 255;
                ok = cb.status == MTLCommandBufferStatusCompleted &&
                     writeBmp(snapshotPath, static_cast<std::uint32_t>(pxW), static_cast<std::uint32_t>(pxH), pixels);
            }
            if (mouseInside && !force)
                updateCursor(ImGui::GetMouseCursor());
            rendering = false;
            return ok;
        }
    }

    void updateCursor(ImGuiMouseCursor wanted)
    {
        if (wanted == cursor)
            return;
        cursor = wanted;
        [(wanted == ImGuiMouseCursor_TextInput ? NSCursor.IBeamCursor : NSCursor.arrowCursor) set];
    }

    void onTick() override { render(false, nullptr); }

    void onResized() override
    {
        width = static_cast<std::uint32_t>(view.bounds.size.width);
        height = static_cast<std::uint32_t>(view.bounds.size.height);
        render(false, nullptr); // redraw now, so a live resize doesn't lag behind the window
    }

    // ---- input: our view's events -> this editor's ImGuiIO ------------------------------------------------

    void addMousePosition(NSEvent* e)
    {
        const NSPoint p = [view convertPoint:e.locationInWindow fromView:nil]; // flipped: top-left origin
        ImGui::GetIO().AddMousePosEvent(static_cast<float>(p.x), static_cast<float>(p.y));
    }

    void onMouse(NSEvent* e) override
    {
        if (!ctx)
            return;
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        mouseInside = true;
        addModifiers(io, e.modifierFlags, true);
        addMousePosition(e);
        int button = -1;
        bool down = false;
        switch (e.type) {
        case NSEventTypeLeftMouseDown: button = 0; down = true; break;
        case NSEventTypeLeftMouseUp: button = 0; break;
        case NSEventTypeRightMouseDown: button = 1; down = true; break;
        case NSEventTypeRightMouseUp: button = 1; break;
        case NSEventTypeOtherMouseDown: button = static_cast<int>(e.buttonNumber); down = true; break;
        case NSEventTypeOtherMouseUp: button = static_cast<int>(e.buttonNumber); break;
        default: break; // moved or dragged: the position is all there is
        }
        if (button < 0 || button >= ImGuiMouseButton_COUNT)
            return;
        io.AddMouseButtonEvent(button, down);
        if (down) {
            buttonsDown |= 1u << button;
        } else {
            buttonsDown &= ~(1u << button);
            // Released outside: AppKit sent no "exited" we could act on while dragging, so leave now.
            if (!buttonsDown && !NSPointInRect([view convertPoint:e.locationInWindow fromView:nil], view.bounds))
                onMouseExited();
        }
    }

    void onMouseExited() override
    {
        if (!ctx)
            return;
        mouseInside = false;
        cursor = ImGuiMouseCursor_Arrow;
        // While a button is held, the drag continues outside the view (AppKit keeps sending it to us).
        if (buttonsDown)
            return;
        const ContextScope scope(ctx);
        ImGui::GetIO().AddMousePosEvent(-FLT_MAX, -FLT_MAX); // "no mouse": clears hover and tooltips
    }

    void onScroll(NSEvent* e) override
    {
        if (!ctx)
            return;
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        addModifiers(io, e.modifierFlags, true);
        addMousePosition(e);
        // Trackpads report points ("precise"), wheels report lines; ImGui's unit is one wheel notch.
        const float unit = e.hasPreciseScrollingDeltas ? 0.01f : 1.0f;
        io.AddMouseWheelEvent(static_cast<float>(e.scrollingDeltaX) * unit, static_cast<float>(e.scrollingDeltaY) * unit);
    }

    bool onKey(NSEvent* e, bool down) override
    {
        if (!ctx)
            return false;
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        const bool wanted = io.WantTextInput;
        const ImGuiKey key = keyFor(e);
        // Releases are always recorded, so a key can't stick when the text box closes while it is down.
        if (!down) {
            if (key != ImGuiKey_None)
                io.AddKeyEvent(key, false);
            return wanted;
        }
        if (!wanted)
            return false;
        addModifiers(io, e.modifierFlags, false);
        if (key != ImGuiKey_None)
            io.AddKeyEvent(key, true);
        // The typed text. Skip shortcuts, control characters and Apple's private codes for arrows etc.
        // (No input-method support: that needs NSTextInputClient, so no dead keys or CJK composition.)
        if (!(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
            NSString* text = e.characters;
            bool printable = text.length > 0;
            for (NSUInteger k = 0; k < text.length; ++k) {
                const unichar c = [text characterAtIndex:k];
                printable &= c >= 32 && c != 127 && !(c >= 0xF700 && c <= 0xF8FF);
            }
            if (printable)
                io.AddInputCharactersUTF8(text.UTF8String);
        }
        return true;
    }

    bool onKeyEquivalent(NSEvent* e) override
    {
        if (!ctx || e.type != NSEventTypeKeyDown || !(e.modifierFlags & NSEventModifierFlagCommand))
            return false;
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        const ImGuiKey key = keyFor(e);
        const bool editing = key == ImGuiKey_A || key == ImGuiKey_C || key == ImGuiKey_V || key == ImGuiKey_X ||
                             key == ImGuiKey_Z || key == ImGuiKey_LeftArrow || key == ImGuiKey_RightArrow ||
                             key == ImGuiKey_Backspace;
        if (!io.WantTextInput || !editing)
            return false; // the host's shortcut
        // Press and release together: macOS sends no keyUp for keys pressed with Command. ImGui queues the two
        // and applies them on successive frames.
        addModifiers(io, e.modifierFlags, false);
        io.AddKeyEvent(key, true);
        io.AddKeyEvent(key, false);
        return true;
    }

    void onFlags(NSEvent* e) override
    {
        if (!ctx)
            return;
        const ContextScope scope(ctx);
        ImGuiIO& io = ImGui::GetIO();
        addModifiers(io, e.modifierFlags, buttonsDown != 0 || !io.WantTextInput);
    }

    void onFocusLost() override
    {
        if (!ctx)
            return;
        const ContextScope scope(ctx);
        ImGui::GetIO().AddFocusEvent(false); // ImGui releases every key and button
        buttonsDown = 0;
    }
};

EditorWindow::EditorWindow(EditorModel& model) : impl_(std::make_unique<Impl>(model)) {}

EditorWindow::~EditorWindow() { impl_->destroy(); }

bool EditorWindow::setParent(void* parentWindow)
{
    if (!parentWindow)
        return false;
    NSView* parent = (__bridge NSView*)parentWindow; // the host owns it; we don't retain it
    if (impl_->view) { // already created: move it under the new parent
        [impl_->view removeFromSuperview];
        [parent addSubview:impl_->view];
        return true;
    }
    if (impl_->create(parent))
        return true;
    impl_->destroy(); // leave nothing half-made behind
    return false;
}

// macOS knows each screen's pixel density itself; the view asks its window (CLAP says hosts don't call this).
bool EditorWindow::setScale(double) { return false; }

void EditorWindow::size(std::uint32_t& width, std::uint32_t& height) const
{
    width = impl_->width;
    height = impl_->height;
}

void EditorWindow::adjustSize(std::uint32_t& width, std::uint32_t& height) const
{
    width = std::max(width, static_cast<std::uint32_t>(kEditorMinWidth));
    height = std::max(height, static_cast<std::uint32_t>(kEditorMinHeight));
}

bool EditorWindow::setSize(std::uint32_t width, std::uint32_t height)
{
    adjustSize(width, height);
    impl_->width = width;
    impl_->height = height;
    if (impl_->view)
        [impl_->view setFrameSize:NSMakeSize(width, height)];
    return true;
}

bool EditorWindow::show()
{
    if (!impl_->view)
        return false;
    impl_->visible = true;
    impl_->view.hidden = NO;
    impl_->startTimer();
    impl_->render(false, nullptr); // first frame now, not 16 ms later
    return true;
}

bool EditorWindow::hide()
{
    if (!impl_->view)
        return false;
    impl_->visible = false;
    impl_->stopTimer(); // a hidden editor costs nothing
    impl_->view.hidden = YES;
    impl_->onFocusLost(); // we won't see the button or key releases
    return true;
}

bool EditorWindow::snapshot(const char* bmpPath) { return impl_->render(true, bmpPath); }

void EditorWindow::renderNow() { impl_->render(true, nullptr); }

void EditorWindow::setPage(int page) { impl_->state.page = page; }

bool EditorWindow::controlRect(clap_id paramId, int rect[4]) const
{
    const int i = indexOf(paramId);
    if (i < 0 || !impl_->state.drawn[static_cast<std::size_t>(i)])
        return false;
    for (int k = 0; k < 4; ++k)
        rect[k] = static_cast<int>(impl_->state.rects[static_cast<std::size_t>(i)][static_cast<std::size_t>(k)]);
    return true;
}

} // namespace fss::plugin
