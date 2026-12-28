# macOS port, 0.6.1 (between lessons, CFS)
*Date finished:* 2026-12-28  ·  *Built by:* Claude (with three Sonnet subagents: editor, dev UI, MIDI + standalone)

## Goal
CFS builds, tests and plays on an Apple Silicon Mac as completely as on the Windows laptop: CLAP plugin with its
editor, `fss_play`, `fss_standalone`, MIDI, presets. Same real-time rules, and no CPU given away.

## Predictions
None were written down before building, so there's nothing honest to put here. The yardsticks were the repo's own
numbers from L2.1, L2.6 and L3.5, compared below.

## What actually happened
**Tests.** 232 of 232 pass in Release and in Debug, from clean build folders, with no compiler warnings.
clap-validator: 35 passed, 0 failed, 9 skipped. The headless host opens the real editor; with Metal's validation
layer on it reports nothing, and there are 0 allocations in `process()`.

**The sound is the same, and mostly to the bit.** `tests/test_modmatrix.cpp` hashes the output of 12 patches:

| patches | on the Mac |
|---|---|
| E-piano, Bell, Marimba, E-piano chorus, FM bass, Brass, Organ | **identical to a Windows build's hashes** |
| Reso pluck, Wobble bass, FM pad, Legato bass, Init | differ, through the OS's `exp`, `exp2` and `tan` |

For the second group the Mac has its own table. It isn't just "whatever came out": the engine from *before* the mod
matrix (commit 0c31d7f), built on the Mac, gives the same 12 hashes. That's the claim the test makes on Windows too.

**In a real DAW.** The owner installed 0.6.1 with `tools/install_clap.sh`, loaded it in FL Studio on the Mac and reports that
it works (2026-12-28). That's an overall verdict; the individual checks in FL-STUDIO.md weren't reported one by one.

**CPU** (`fss_render l2.6` unless noted; 48 kHz, 256 frames, budget 5333 us; share of one core):

| | Windows (Ryzen 7 7735HS) | Mac |
|---|---|---|
| 16 voices | 276 us, 5.2 % | **140-147 us, 2.7 %** |
| 16 voices, unison 8 (`l4.4`) | 2013 us, 37.7 % (before L4.2 made copies cheaper) | 623 us, 11.7 % |
| reverb / drive 4x (`l5.5`, `l5.2`) | 1.3 % / 1.1 % | 0.28 % / 0.38 % |
| editor, CPU per frame | 0.49 ms | 0.15-0.2 ms |

Live at 64 frames, `fss_standalone` ran 1497 callbacks with a peak of 2.6 % and none over budget. Reported latency is
2.8 ms; the hardware adds about 2.4 ms more, which that figure leaves out. The Windows column is from the lessons'
journals, so it's older code: e.g. 16 voices were 6.5 % after L4.1, which makes the real gap in that row wider.

**Where the time goes changed.** L2.6's villains were MSVC's `exp2` (34 ns) and `llround` (13 ns). Here they cost 1.3
and 0.6 ns. Vibrato is still the most expensive feature (about 59 of 142 us), then the FM core itself.

## How it works
Each job that touches the OS has one header and one source file per platform:

| job | header | Windows | macOS |
|---|---|---|---|
| plugin editor | `hosts/clap/editor_window.h` | `editor_win32.cpp` (D3D11) | `editor_cocoa.mm` (Metal) |
| dev UI | `hosts/devui/dev_ui.h` | `dev_ui.cpp` | `dev_ui_cocoa.mm` |
| MIDI in | `hosts/midi/midi_input.h` | WinMM | `midi_input_coremidi.cpp` |
| test host window | `hosts/clap/test_host_platform.h` | `test_host_win32.cpp` | `test_host_cocoa.mm` |

In `core/` only four things changed:
- **`denormal_guard.h`**: ARM has one flush-to-zero bit (FPCR bit 24) where x86 has two. It matters less: 64 ringing
  filters cost 9.2 us without it and 7.5 with, but the tail then settles into a 1e-42 limit cycle instead of silence.
- **`spsc_queue.h`**: Apple's cache lines are 128 bytes, so the producer's and consumer's counters sit 128 apart.
- **`parse_float.h`**: Apple only ships `std::from_chars` for floats from macOS 26.
- **`-ffp-contract=off`** in CMake: see below.

**Why fused multiply-add breaks "same bits".** `a * b + c` normally rounds twice. ARM (and Clang, by default) does it in
one instruction and rounds once: more accurate, faster, and *different*. In a feedback FM patch that last-bit difference
grows until the hash, though not the ear, notices. Turning it off costs 5-9 % CPU here.

## Alternatives rejected
- **JUCE or another framework**: would replace working code, and hide the parts worth reading.
- **ImGui's ready-made Cocoa input in the plugin**: it watches the whole process's events, i.e. the DAW's.
- **OpenGL**: deprecated on macOS.
- **Relaxing the golden test to a tolerance**: a hash catches a wrong port; "within 1e-4" hides one.

## What surprised me
- **Clang deleted the test's allocations.** The trap test makes a string and drops it; a compiler may remove a
  new/delete pair nobody can observe, so the trap counted 2 instead of 4. The pointer now escapes through a volatile.
- **miniaudio can fall back to a silent "Null" device** when exclusive mode is refused, and still report success. The
  Mac build now asks only for Core Audio. *The Windows build may have the same hole; worth a check.*
- **Objective-C class names are global to the process.** Two CFS versions in one DAW would share one `EditorView` class
  and crash, so the names carry the version.
- **CMake's default plist calls a plugin an application** (`APPL`; it should be `BNDL`). Replacing it then broke the
  signature, which covers the plist: CMake rewrote the file without re-signing. The `clap_signature` test guards that.
- **Cmd and Ctrl swap in ImGui on a Mac**, and Ctrl+click is a right click. In the editor both keys free a snapped ratio.

## Compare with your version
- Try your FSS core on the Mac before any GUI: `core/` plus `tools/render` need no OS code, and golden hashes from
  Windows tell you at once whether the port is right.
- Does your code assume `alignas(64)` separates cache lines, or that `long` is 32 bits? Both are false here.
- How much OS code leaked into your editor's drawing code? That amount is what a port costs you.

## Decisions made
- **D19**: macOS, native, one source file per OS. D9, D10 and D14 got a Mac half.

## Experiments to try
1. Remove `-ffp-contract=off` from `core/CMakeLists.txt`, rebuild, and watch which golden hashes break.
2. Make `DenormalGuard` do nothing and run `fss_render l2.6`: compare section 4 with L2.6's Windows numbers.
3. Set `alignas` in `spsc_queue.h` back to 64 and time the queue with two threads.

## Open questions / for later
- **The shared files were edited on the Mac and have not been compiled with MSVC.** On the laptop, run
  `cmake --workflow --preset release` before trusting 0.6.1 there. Most at risk: `editor_win32.cpp`,
  `test_host_win32.cpp`, `test_host.cpp`, `plugin.cpp`.
- Not confirmed one by one: a real MIDI keyboard (the tests use virtual CoreMIDI sources; in FL Studio, check bend, mod
  wheel and pedal), automation, saving and reopening a project, and moving the editor between a Retina and a normal
  display.
- ThreadSanitizer reported 7 data races in the CoreMIDI tests. They look like false alarms (CoreMIDI isn't instrumented,
  so TSan can't see its locking), but that's a reading of the traces, not a proof.
- Ableton Live doesn't load CLAP. It needs VST3 or AU: L3.3.
- The signature is ad-hoc, good for this Mac. Giving CFS to someone else needs a Developer ID and notarization (L6.5).

## Sounds
No new ones: `fss_render` with no arguments writes the same set as on Windows into `renders/`.
