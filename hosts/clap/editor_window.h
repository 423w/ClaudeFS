// editor_window.h: the editor's window (L3.5): a native child window inside the host's plugin window, a GPU
// device to draw it, a Dear ImGui context of its own, and a ~60 Hz timer that redraws it. One interface, two
// implementations, picked by CMake: editor_win32.cpp (HWND + D3D11) and editor_cocoa.mm (NSView + Metal).
//
// Everything here runs on the host's MAIN thread (every clap.gui call is [main-thread], and both systems deliver
// the timer and mouse events there). The audio thread never touches it:
// the editor reads the plugin's main-thread mirror and sends gestures through the plugin's queue.
#pragma once

#include "editor_ui.h"

#include <clap/ext/gui.h>
#include <clap/id.h>

#include <cstdint>
#include <memory>

namespace fss::plugin {

/// The one window type this build can embed itself in.
#if defined(__APPLE__)
inline constexpr const char* kWindowApi = CLAP_WINDOW_API_COCOA;
#else
inline constexpr const char* kWindowApi = CLAP_WINDOW_API_WIN32;
#endif

// PIXELS OR POINTS. CLAP's Win32 sizes are physical pixels, and the host passes the scale (set_scale). Its Cocoa
// sizes are logical points: macOS knows each screen's scale itself, so hosts don't call set_scale and the view
// asks its window. "Client pixels" below means that unit, with (0, 0) at the TOP left on both platforms.
class EditorWindow {
public:
    explicit EditorWindow(EditorModel& model);
    ~EditorWindow();
    EditorWindow(const EditorWindow&) = delete;
    EditorWindow& operator=(const EditorWindow&) = delete;

    /// Create the child window inside `parentWindow` (a HWND or NSView*) on the first call; re-parent on later ones.
    bool setParent(void* parentWindow);
    /// CLAP's scale (1.0 = 96 DPI). False if this platform ignores it (macOS).
    bool setScale(double scale);
    void size(std::uint32_t& width, std::uint32_t& height) const;
    void adjustSize(std::uint32_t& width, std::uint32_t& height) const; // clamp to the minimum size
    bool setSize(std::uint32_t width, std::uint32_t height);
    bool show();
    bool hide();

    // ---- for the test host (exported from the plugin binary as fss_debug_*; not part of CLAP) ----
    /// Draw one frame and write it to a 32-bit BMP file.
    bool snapshot(const char* bmpPath);
    /// The client-pixel rectangle of a parameter's control in the last frame (x0, y0, x1, y1).
    bool controlRect(clap_id paramId, int rect[4]) const;
    /// Draw one frame now (the test host has no message loop running the timer).
    void renderNow();
    /// Show editor page `page` (L5.1; kPageNames). Takes effect on the next frame.
    void setPage(int page);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace fss::plugin
