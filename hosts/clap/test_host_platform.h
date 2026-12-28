// test_host_platform.h: the few things fss_clap_host needs from the operating system. test_host.cpp holds the
// checks and is the same everywhere; test_host_win32.cpp and test_host_cocoa.mm implement this (CMake picks one).
// Plain C++ types only, so test_host.cpp never sees <windows.h> or Cocoa.
#pragma once

namespace hostplat {

// ---- loading the plugin, as a DAW does -------------------------------------------------------------------

/// Load CFS.clap: on Windows the DLL itself, on macOS the executable inside the bundle folder. Null on failure.
void* loadLibrary(const char* path);
/// The address of an exported symbol, or null.
void* findSymbol(void* library, const char* name);
void unloadLibrary(void* library);

// ---- the host's window and the mouse ---------------------------------------------------------------------

/// A hidden top-level window standing in for the DAW's plugin window. Returns what goes into clap_window.ptr
/// (a HWND, or the window's content NSView*).
void* createHostWindow();
void destroyHostWindow(void* host);
/// The editor's child view inside `host`, or null.
void* findEditorView(void* host);

enum class Mouse { Move, Down, Drag, Up };
/// Deliver a left-button mouse event to the editor's view at (x, y), in the editor's own units from its TOP
/// left. Sent straight to that one window: nothing is posted to the system, so the user's mouse is untouched.
void sendMouse(void* view, Mouse what, int x, int y);

/// Let the system run work it queued for this thread (between frames; a real host's message loop does this).
void idle();

// ---- names for the printed report, and what differs in CLAP ----------------------------------------------

extern const char* const kLoadCallName; // "LoadLibrary"
extern const char* const kWindowName;   // "Win32"
extern const char* const kGpuName;      // "D3D11"
/// Win32 hosts pass the DPI scale with clap_plugin_gui.set_scale; on macOS the plugin must refuse it.
extern const bool kHostSetsScale;

} // namespace hostplat
