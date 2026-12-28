// midi_input.h: the platform's MIDI device input under one name, fss::midi::MidiInput.
//
// Hosts (fss_play, fss_standalone, fss_midi_monitor) use this alias and never name an OS API. Both classes have
// the same interface (listDevices, open, close, pop, droppedCount) and the same threading contract: a system
// thread pushes, one consumer thread pops. An alias instead of a virtual base class: there is exactly one
// implementation per build, so there is nothing to choose at run time and no reason to pay for a virtual call.
#pragma once

#if defined(_WIN32)
#include "midi_input_winmm.h"
namespace fss::midi { using MidiInput = MidiInputWinmm; }
#elif defined(__APPLE__)
#include "midi_input_coremidi.h"
namespace fss::midi { using MidiInput = MidiInputCoreMidi; }
#else
#error "No MIDI input on this platform yet"
#endif
