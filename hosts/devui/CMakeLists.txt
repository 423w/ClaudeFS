# Dev control surface (L2.4, D12 = Dear ImGui). Win32 + Direct3D 11 on Windows, Cocoa + Metal on macOS.
#
# Three targets:
#   fss_imgui      third-party Dear ImGui (core + the platform's renderer backend), built WITHOUT our warnings
#   fss_devui      our thin shell: DevUi (window/device/frame loop) + NoteInput (on-screen/QWERTY keyboard)
#   fss_devui_demo a window that shows the widgets and logs note events (smoke test: --frames N)

# --- Dear ImGui -----------------------------------------------------------------------------------
# Same pinning pattern as Catch2 in tests/CMakeLists.txt: a tagged release tarball + its SHA-256.
# The hash is trust-on-first-use: it was computed from the first download (2026-11-17), so it proves
# "same bytes as the first time", not "the bytes the author published". Upgrading = new tag + new hash.
include(FetchContent)
FetchContent_Declare(imgui
    URL      https://github.com/ocornut/imgui/archive/refs/tags/v1.91.9b.tar.gz
    URL_HASH SHA256=8e1bbc76c71d74fef2fb85db7e7ca8eba13d6a86623c54992b60162db554ffdb
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
# ImGui ships no CMakeLists, so we only download it (MakeAvailable would try add_subdirectory) and
# describe the library ourselves.
FetchContent_GetProperties(imgui)
if(NOT imgui_POPULATED)
    if(POLICY CMP0169)
        cmake_policy(SET CMP0169 OLD) # allow the one-argument FetchContent_Populate on CMake >= 3.30
    endif()
    FetchContent_Populate(imgui)
endif()

add_library(fss_imgui STATIC
    ${imgui_SOURCE_DIR}/imgui.cpp
    ${imgui_SOURCE_DIR}/imgui_draw.cpp
    ${imgui_SOURCE_DIR}/imgui_tables.cpp
    ${imgui_SOURCE_DIR}/imgui_widgets.cpp
    ${imgui_SOURCE_DIR}/imgui_demo.cpp)         # ImGui::ShowDemoWindow: the best ImGui reference there is
if(WIN32)
    target_sources(fss_imgui PRIVATE
        ${imgui_SOURCE_DIR}/backends/imgui_impl_win32.cpp
        ${imgui_SOURCE_DIR}/backends/imgui_impl_dx11.cpp)
elseif(APPLE)
    # Only the renderer. ImGui's Cocoa INPUT backend (imgui_impl_osx.mm) goes into fss_devui below, NOT here:
    # it installs an event monitor for the whole process, which is fine in our own app and rude in a DAW.
    # The plugin's editor has its own NSView instead (hosts/clap/editor_cocoa.mm).
    target_sources(fss_imgui PRIVATE ${imgui_SOURCE_DIR}/backends/imgui_impl_metal.mm)
endif()
# SYSTEM: our targets include imgui.h, and SYSTEM makes MSVC treat it as an external header
# (/external:I + /external:W0), so our /W4 /WX never fires on ImGui's code.
target_include_directories(fss_imgui SYSTEM PUBLIC ${imgui_SOURCE_DIR} ${imgui_SOURCE_DIR}/backends)
target_compile_features(fss_imgui PUBLIC cxx_std_20)
if(WIN32)
    # d3d11/dxgi: the renderer; d3dcompiler: the DX11 backend compiles its two tiny shaders at startup.
    target_link_libraries(fss_imgui PUBLIC d3d11 dxgi d3dcompiler)
elseif(APPLE)
    target_compile_options(fss_imgui PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
    # OBJECTIVE-C CLASS NAMES ARE GLOBAL TO THE PROCESS, unlike C++ symbols in a plugin's own image. If two
    # plugins in one DAW both contain ImGui's Metal backend, the runtime keeps ONE of the two `MetalContext`
    # classes and both plugins use it: a crash as soon as their ImGui versions differ. So ours get a
    # prefix and our version.
    string(REPLACE "." "_" _cfs_version_id ${PROJECT_VERSION})
    target_compile_definitions(fss_imgui PRIVATE
        MetalBuffer=CFS_ImGuiMetalBuffer_${_cfs_version_id}
        FramebufferDescriptor=CFS_ImGuiFramebufferDescriptor_${_cfs_version_id}
        MetalContext=CFS_ImGuiMetalContext_${_cfs_version_id})
    target_link_libraries(fss_imgui PUBLIC "-framework Metal" "-framework QuartzCore" "-framework Foundation")
endif()

# --- Our shell ----------------------------------------------------------------------------------
add_library(fss_devui STATIC keyboard.cpp)
if(WIN32)
    target_sources(fss_devui PRIVATE dev_ui.cpp)
elseif(APPLE)
    target_sources(fss_devui PRIVATE dev_ui_cocoa.mm)
    set_source_files_properties(dev_ui_cocoa.mm PROPERTIES COMPILE_OPTIONS -fobjc-arc)
    # Third-party, so in its own target without our warnings.
    add_library(fss_imgui_osx STATIC ${imgui_SOURCE_DIR}/backends/imgui_impl_osx.mm)
    target_compile_options(fss_imgui_osx PRIVATE -fobjc-arc)
    target_link_libraries(fss_imgui_osx PUBLIC fss_imgui "-framework Cocoa" "-framework Carbon" "-framework GameController")
    target_link_libraries(fss_devui PRIVATE fss_imgui_osx)
endif()
add_library(fss::devui ALIAS fss_devui)
target_include_directories(fss_devui PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
# PUBLIC: anyone using DevUi draws their own ImGui panels between beginFrame() and endFrame().
target_link_libraries(fss_devui PUBLIC fss_imgui PRIVATE fss::warnings)
# (Windows only, harmless elsewhere.) Keep <windows.h> from defining min/max macros and pulling in rarely used headers. UNICODE makes
# macros like IDC_ARROW expand to the UTF-16 (W) variants we call explicitly.
target_compile_definitions(fss_devui PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN UNICODE _UNICODE)

add_executable(fss_devui_demo demo.cpp)
target_link_libraries(fss_devui_demo PRIVATE fss::devui fss::warnings)
