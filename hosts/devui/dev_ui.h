// dev_ui.h: a window to draw Dear ImGui panels in (L2.4, D12).
//
// DevUi owns the boring platform plumbing: a window, a GPU device and the ImGui context with its backends.
// Windows: Win32 + Direct3D 11 (dev_ui.cpp). macOS: Cocoa + Metal (dev_ui_cocoa.mm). A host's GUI loop is the
// same on both:
//
//     fss::devui::DevUi ui;
//     if (!ui.open("CFS", 1280, 800)) return 1;
//     while (ui.beginFrame()) {     // false once the user closes the window
//         ImGui::Begin("Patch"); ... ImGui::End();
//         ui.endFrame();            // renders and waits for vsync
//     }
//
// This is the GUI thread. It must never be the audio thread: endFrame() blocks on vsync (~16 ms).
//
// On macOS all calls must come from the main thread (AppKit requires it).
//
// The header is deliberately free of platform headers (pimpl): <windows.h> is huge and defines macros like
// `near`/`far`, and Cocoa headers only compile as Objective-C++. Neither should leak into the includers.
#pragma once

#include <memory>

namespace fss::devui {

class DevUi {
public:
    DevUi();
    ~DevUi(); // closes the window and releases GPU/ImGui (RAII), if open() succeeded
    DevUi(const DevUi&) = delete;
    DevUi& operator=(const DevUi&) = delete;

    // Creates and shows the window. width x height is the content area: pixels at 100 % scaling on Windows,
    // points on macOS. Capped to fit the screen. `title` is UTF-8.
    // Returns false (and prints the reason to stderr) if the window or GPU device can't be created.
    bool open(const char* title, int width, int height);

    // Pumps pending window messages and starts an ImGui frame. Returns false when the window has been
    // closed; then don't call endFrame(), just leave the loop.
    bool beginFrame();

    // Renders the frame's ImGui draw data and presents it, synchronized to the monitor refresh (vsync).
    void endFrame();

    // Asks the window to close; the next beginFrame() returns false. (Used by the demo's --frames N.)
    void requestClose();

private:
    struct Impl; // all the platform state lives in dev_ui.cpp / dev_ui_cocoa.mm
    std::unique_ptr<Impl> impl_;
};

} // namespace fss::devui
