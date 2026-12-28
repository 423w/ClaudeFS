// test_host_win32.cpp: test_host_platform.h for Windows.
#include "test_host_platform.h"

#include <windows.h>

namespace hostplat {

const char* const kLoadCallName = "LoadLibrary";
const char* const kWindowName = "Win32";
const char* const kGpuName = "D3D11";
const bool kHostSetsScale = true;

void* loadLibrary(const char* path) { return LoadLibraryA(path); }

void* findSymbol(void* library, const char* name)
{
    return reinterpret_cast<void*>(GetProcAddress(static_cast<HMODULE>(library), name));
}

void unloadLibrary(void* library) { FreeLibrary(static_cast<HMODULE>(library)); }

/// A hidden top-level window standing in for FL Studio's plugin window.
void* createHostWindow()
{
    WNDCLASSW wc{};
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"fss_clap_host_window";
    RegisterClassW(&wc); // fails harmlessly if already registered
    return CreateWindowExW(0, wc.lpszClassName, L"host", WS_OVERLAPPEDWINDOW, 0, 0, 1400, 900, nullptr, nullptr,
                           wc.hInstance, nullptr); // never shown: the editor renders off screen just the same
}

void destroyHostWindow(void* host) { DestroyWindow(static_cast<HWND>(host)); }

void* findEditorView(void* host)
{
    return FindWindowExW(static_cast<HWND>(host), nullptr, L"CFS_PluginEditor", nullptr);
}

void sendMouse(void* view, Mouse what, int x, int y)
{
    const HWND child = static_cast<HWND>(view);
    const auto at = static_cast<LPARAM>(MAKELONG(x, y));
    switch (what) {
    case Mouse::Move: SendMessageW(child, WM_MOUSEMOVE, 0, at); break;
    case Mouse::Down: SendMessageW(child, WM_LBUTTONDOWN, MK_LBUTTON, at); break;
    case Mouse::Drag: SendMessageW(child, WM_MOUSEMOVE, MK_LBUTTON, at); break;
    case Mouse::Up: SendMessageW(child, WM_LBUTTONUP, 0, at); break;
    }
}

void idle() {} // nothing the editor does here waits for a message loop

} // namespace hostplat
