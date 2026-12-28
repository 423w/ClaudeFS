# hosts/clap: CFS as a CLAP plugin (L3.2, D13 = hand-written against the bare CLAP C headers).
#
# Targets:
#   fss_clap_sdk     the CLAP headers (third party, header-only, MIT), as an INTERFACE target
#   fss_clap_impl    the plugin itself, as a static library: FssClap + params/state/event translation.
#                    A library so the unit tests can create a plugin in-process and call its C function
#                    tables directly, with no DLL in between.
#   fss_clap         CFS.clap: the DLL a host loads. Only adds the exported entry point (entry.cpp).
#   fss_clap_host    a small headless CLAP host (test_host.cpp) that loads CFS.clap like a DAW would and
#                    checks it: lifecycle, params, state, bit-exactness against fss::Engine, timing.
#
# The plugin is a HOST ADAPTER over fss::Engine (ARCHITECTURE.md §2): no DSP in this folder, ever.

include(FetchContent)

# --- the CLAP SDK -----------------------------------------------------------------------------------
# Pinned like Catch2/miniaudio/ImGui: a release tag's tarball + its SHA-256 (trust-on-first-use, taken from
# the first download on 2026-11-18, approved by the owner). We only need include/, so we download and use
# the headers without running the SDK's own CMakeLists (which builds its tests when top-level).
FetchContent_Declare(clap
    URL      https://github.com/free-audio/clap/archive/refs/tags/1.2.10.tar.gz
    URL_HASH SHA256=58fdb977c6678859c15d57942378b651399178f49a3a8ecad1813b9f231dc096
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_GetProperties(clap)
if(NOT clap_POPULATED)
    if(POLICY CMP0169)
        cmake_policy(SET CMP0169 OLD) # one-argument FetchContent_Populate, as in hosts/devui
    endif()
    FetchContent_Populate(clap)
endif()
add_library(fss_clap_sdk INTERFACE)
# SYSTEM: CLAP's headers are third-party code; our /W4 /WX must not fire on them.
target_include_directories(fss_clap_sdk SYSTEM INTERFACE ${clap_SOURCE_DIR}/include)

# --- the plugin -------------------------------------------------------------------------------------
add_library(fss_clap_impl STATIC
    plugin.cpp
    state_v0.cpp
    trace.cpp
    editor_ui.cpp)      # L3.5: what the editor draws (ImGui only, testable headlessly)
# L3.5: the child window, GPU device and timer; one implementation of editor_window.h per platform.
if(WIN32)
    target_sources(fss_clap_impl PRIVATE editor_win32.cpp)
elseif(APPLE)
    target_sources(fss_clap_impl PRIVATE editor_cocoa.mm)
    string(REPLACE "." "_" _cfs_version_id ${PROJECT_VERSION})
    set_source_files_properties(editor_cocoa.mm PROPERTIES
        COMPILE_OPTIONS -fobjc-arc
        COMPILE_DEFINITIONS CFS_EDITOR_VIEW_CLASS=CFS_EditorView_${_cfs_version_id}) # why: see the file
    target_link_libraries(fss_clap_impl PRIVATE "-framework Cocoa")
endif()
target_include_directories(fss_clap_impl PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(fss_clap_impl
    PUBLIC  fss::core fss_clap_sdk fss_imgui fss::preset_library
    PRIVATE fss::midi_message fss::warnings)
target_compile_definitions(fss_clap_impl
    PUBLIC  FSS_VERSION_STRING="${PROJECT_VERSION}"
    PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN UNICODE _UNICODE)

# MODULE = a library that is only ever loaded at run time (LoadLibrary), never linked against. CLAP's
# convention is a normal DLL with the extension .clap and no "lib" prefix.
add_library(fss_clap MODULE entry.cpp)
set_target_properties(fss_clap PROPERTIES
    OUTPUT_NAME "CFS"
    PREFIX ""
    SUFFIX ".clap")
target_link_libraries(fss_clap PRIVATE fss_clap_impl fss::warnings)
if(APPLE)
    # On macOS a plugin is a BUNDLE: a folder CFS.clap/Contents/ with Info.plist and MacOS/CFS (the binary).
    # Finder shows it as one file. Hosts read the plist first, then dlopen the binary.
    set_target_properties(fss_clap PROPERTIES
        BUNDLE TRUE
        BUNDLE_EXTENSION clap
        SUFFIX ""
        MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in
        MACOSX_BUNDLE_GUI_IDENTIFIER io.github.423w.claudefs
        MACOSX_BUNDLE_BUNDLE_NAME CFS
        MACOSX_BUNDLE_BUNDLE_VERSION ${PROJECT_VERSION}
        MACOSX_BUNDLE_SHORT_VERSION_STRING ${PROJECT_VERSION})
    # Export ONLY our C entry points. A Mach-O library exports every C++ symbol by default, and the dynamic
    # linker may then share "weak" ones (templates, operator new) with another plugin's copy. A Windows DLL
    # never does that; this gives the Mac build the same isolation, and Debug's operator new trap stays ours.
    target_link_options(fss_clap PRIVATE "LINKER:-exported_symbol,_clap_entry" "LINKER:-exported_symbol,_fss_debug_*"
        "LINKER:-dead_strip")
    # Apple Silicon refuses to run unsigned code. "-" = ad-hoc: valid on this machine, no Apple account needed.
    # (Giving the plugin to other people needs a Developer ID signature + notarization: L6.5.)
    # The signature covers Info.plist too, and CMake rewrites that at configure time without relinking. Depending on
    # it makes a changed plist relink, and so re-sign; otherwise the bundle's signature is silently invalid.
    set_property(TARGET fss_clap APPEND PROPERTY LINK_DEPENDS
        ${CMAKE_CURRENT_BINARY_DIR}/CFS.clap/Contents/Info.plist)
    add_custom_command(TARGET fss_clap POST_BUILD
        COMMAND codesign --force --sign - $<TARGET_BUNDLE_DIR:fss_clap> VERBATIM)
endif()
# Debug builds trap audio-thread allocations (L2.2) inside the plugin too. The trap replaces operator new
# for this DLL only (each Windows module has its own), so it can't affect the host. It COUNTS (never aborts:
# crashing a DAW is worse than any bug it could report); the test host reads the count through an extra
# export that only Debug builds have (see entry.cpp).
target_link_libraries(fss_clap PRIVATE $<$<CONFIG:Debug>:fss_rt_trap>)
target_compile_definitions(fss_clap PRIVATE $<$<CONFIG:Debug>:FSS_RT_TRAP_LINKED=1>)

# --- the headless test host -------------------------------------------------------------------------
add_executable(fss_clap_host test_host.cpp)
if(WIN32)
    target_sources(fss_clap_host PRIVATE test_host_win32.cpp)
elseif(APPLE)
    target_sources(fss_clap_host PRIVATE test_host_cocoa.mm)
    set_source_files_properties(test_host_cocoa.mm PROPERTIES COMPILE_OPTIONS -fobjc-arc)
    target_link_libraries(fss_clap_host PRIVATE "-framework Cocoa")
endif()
# fss_clap_impl for the shared param mapping (clap_params.h) and fss::core for the direct-Engine reference
# render. The plugin itself is loaded at run time from CFS.clap, like a DAW does.
target_link_libraries(fss_clap_host PRIVATE fss_clap_impl fss::midi_message fss::warnings)
target_compile_definitions(fss_clap_host PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN UNICODE _UNICODE)
add_dependencies(fss_clap_host fss_clap)

# --- clap-validator (free-audio, MIT): the CLAP conformance suite --------------------------------------
# A prebuilt binary from the 0.4.1 release (Rust isn't installed here, so building it from source isn't an
# option). Downloaded with the owner's approval (Windows 2026-11-18, macOS 2026-12-28) and pinned by SHA-256
# like the sources above. It only ever runs against our own CFS.clap.
option(FSS_CLAP_VALIDATOR "Fetch clap-validator and register it as a CTest test" ${_fss_gui_platform})
if(FSS_CLAP_VALIDATOR AND FSS_BUILD_TESTS)
    if(APPLE)
        set(_validator macos-universal)
        set(_validator_hash bbec8cd7d18274e549d5d8c12ece3cec54be966129388dd2e742b9957f2ba9f1)
    else()
        set(_validator windows)
        set(_validator_hash d935c3af0a45c3911ea2e900f4aa5d6709dac82bb485f0c4ce28648ab2cd0c10)
    endif()
    FetchContent_Declare(clap_validator
        URL      https://github.com/free-audio/clap-validator/releases/download/0.4.1/clap-validator-0.4.1-127-g152b982-${_validator}.zip
        URL_HASH SHA256=${_validator_hash}
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
    FetchContent_GetProperties(clap_validator)
    if(NOT clap_validator_POPULATED)
        FetchContent_Populate(clap_validator)
    endif()
    set(_validator_dir ${clap_validator_SOURCE_DIR})
    if(APPLE) # the macOS zip contains a .tar.gz (which keeps the executable bit) that contains the binary
        file(GLOB _validator_tar ${clap_validator_SOURCE_DIR}/*.tar.gz)
        set(_validator_dir ${CMAKE_CURRENT_BINARY_DIR}/clap-validator)
        file(ARCHIVE_EXTRACT INPUT ${_validator_tar} DESTINATION ${_validator_dir})
    endif()
    file(GLOB_RECURSE _validator_exe ${_validator_dir}/clap-validator${CMAKE_EXECUTABLE_SUFFIX})
    if(NOT _validator_exe)
        message(FATAL_ERROR "clap-validator not found under ${_validator_dir}")
    endif()
    set(FSS_CLAP_VALIDATOR_EXE ${_validator_exe} CACHE INTERNAL "")
endif()
# The CTest registrations (test host, validator) live in tests/CMakeLists.txt, after enable_testing().
