# CFS (Claude's build of FirstStreetSynthesis): top-level build.
#
# Layout (ARCHITECTURE.md §2):
#   core/          fss_core: the DSP + synth library. Standard library only.
#   tools/render/  offline CLI host (prints "hello" for now; renders WAVs from L1.1)
#   hosts/standalone/ real-time host: plays through the audio device (L2.1, miniaudio)
#   hosts/clap/    CFS.clap, the plugin (L3.2, hand-written CLAP), and a headless test host
#   tests/         Catch2 unit tests (D4)
#
# Configure/build/test with the presets (Windows: run tools/devshell.ps1 first so cl, cmake and ninja are on
# PATH; macOS: Xcode Command Line Tools + `brew install cmake ninja`):
#   cmake --preset release && cmake --build --preset release && ctest --preset release

# 3.25 is the first CMake that understands CMakePresets.json v6 (which adds workflow presets).
# VS 2022 17.14 ships 3.31, so this costs nothing.
cmake_minimum_required(VERSION 3.25)

# macOS: the oldest system the binaries run on. Must be set before project(). Without it clang targets the
# build machine's own macOS version, and the plugin wouldn't load on anything older.
# 13.3 is the first with std::to_chars for floats (preset files). Ignored on Windows.
set(CMAKE_OSX_DEPLOYMENT_TARGET "13.3" CACHE STRING "Oldest macOS version the binaries run on")

project(CFS
    # The plugin reports it to the host. Until 0.5.5 it was "branch.lesson of the last finished lesson"; since
    # L4.2 (whose number is lower than L5.5's) it only ever increases: the minor number goes up by one per lesson,
    # the patch number for fixes in between. Which lesson a version is: docs/DECISIONS.md, "versioning".
    VERSION 0.6.1
    DESCRIPTION "Claude's build of FirstStreetSynthesis, an FM-core hybrid synth"
    LANGUAGES CXX)
if(APPLE)
    add_link_options("LINKER:-no_warn_duplicate_libraries") # CMake repeats static libs on purpose; ld complains
    enable_language(OBJCXX) # .mm files: the Cocoa windows and ImGui's Metal/Cocoa backends
    set(CMAKE_OBJCXX_STANDARD 20)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
endif()

option(FSS_BUILD_TESTS "Build the unit tests (fetches Catch2)" ON)
option(FSS_WERROR      "Treat compiler warnings as errors in CFS's own targets" ON)

# --- Warnings -----------------------------------------------------------------------------------
# Warnings are teachers (L0.3). They go on an INTERFACE target that *our* targets link to, instead of
# into CMAKE_CXX_FLAGS, for two reasons:
#   1. Modern CMake: flags belong to targets, never to the whole directory tree.
#   2. Third-party code (Catch2) must not be built with our /WX, or a warning in their code breaks our build.
add_library(fss_warnings INTERFACE)
add_library(fss::warnings ALIAS fss_warnings)
if(MSVC)
    target_compile_options(fss_warnings INTERFACE
        /W4              # high warning level: catches implicit float<->double<->int narrowing (C4244), etc.
        /permissive-     # standard-conforming mode: reject MSVC-only extensions
        /Zc:__cplusplus  # make __cplusplus report the real standard (MSVC reports 199711L otherwise)
        /utf-8           # source and execution charset are UTF-8 (our comments use ≈, →, etc.)
        $<$<BOOL:${FSS_WERROR}>:/WX>)
else()
    target_compile_options(fss_warnings INTERFACE
        -Wall -Wextra -Wpedantic -Wconversion -Wshadow
        # Clang's -Wconversion also turns on -Wsign-conversion for C++ (GCC's doesn't, and MSVC's /W4 has no
        # equivalent). It fires on every array[int] in the DSP, where the index is masked or bounded anyway.
        -Wno-sign-conversion
        $<$<BOOL:${FSS_WERROR}>:-Werror>)
endif()

add_subdirectory(core)
add_subdirectory(tools/render)
add_subdirectory(hosts/midi) # L2.3: MidiMessage everywhere; device input + monitor: WinMM on Windows, CoreMIDI on macOS
add_subdirectory(hosts/presets) # L3.4: factory bank + the user's preset folder, for GUI hosts

# The two platforms with a window, MIDI and plugin-editor implementation: Windows (Win32 + D3D11 + WinMM) and
# macOS (Cocoa + Metal + CoreMIDI, since 0.6.1; D19). Elsewhere only core, fss_render and the tests build.
if(WIN32 OR APPLE)
    set(_fss_gui_platform ON)
else()
    set(_fss_gui_platform OFF)
endif()
# The real-time host (L2.1). miniaudio picks WASAPI or CoreAudio by itself.
option(FSS_BUILD_STANDALONE "Build hosts/standalone (fetches miniaudio, D9)" ${_fss_gui_platform})
# The CLAP plugin (L3.2, D13). Plain C ABI + the CLAP headers; only its editor (L3.5) is platform code.
option(FSS_BUILD_CLAP "Build hosts/clap: CFS.clap and its test host (fetches the CLAP SDK)" ${_fss_gui_platform})

# Dear ImGui (D12, and D14 since L3.5) on Win32 + D3D11 or Cocoa + Metal: the dev surface in fss_play AND the plugin's editor.
if(_fss_gui_platform AND (FSS_BUILD_STANDALONE OR FSS_BUILD_CLAP))
    add_subdirectory(hosts/devui) # fss_imgui + fss_devui: window, piano keyboard widget (fetches Dear ImGui)
endif()
if(FSS_BUILD_STANDALONE)
    add_subdirectory(hosts/standalone)
    if(_fss_gui_platform)
        add_subdirectory(hosts/play)  # fss_play: the playable synth = audio + MIDI + GUI + Engine
    endif()
endif()

if(FSS_BUILD_CLAP)
    add_subdirectory(hosts/clap)
endif()

if(FSS_BUILD_TESTS)
    enable_testing()
    add_subdirectory(tests)
endif()
