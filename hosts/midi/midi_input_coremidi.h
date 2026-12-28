// midi_input_coremidi.h: MIDI input from a hardware/virtual source via Apple's CoreMIDI (macOS port).
//
// Same public interface as MidiInputWinmm (hosts only ever see midi::MidiInput, see midi_input.h), and the
// same reasons for doing it by hand (D10): CoreMIDI is a plain C API that ships with the OS.
//
// Threads:
//   - The *main thread* lists sources, opens and closes. One thread (main or audio) is the CONSUMER: pop().
//   - CoreMIDI calls our receive block on a *high-priority thread it owns*. That thread is the single
//     PRODUCER of the queue. It must not allocate, lock or print: it unpacks, pushes, returns.
//   - One object = one port = one connected source, so one queue never has two producers. To listen to
//     several devices, use several objects (as fss_play does).
//
// The header doesn't include <CoreMIDI/CoreMIDI.h>: the port handle is just a 32-bit integer.
#pragma once

#include "midi_message.h"

#include <fss/util/spsc_queue.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace fss::midi {

class MidiInputCoreMidi
{
public:
    // Same size as the WinMM class: several seconds of dense playing even if the consumer stalls.
    using Queue = fss::util::SpscQueue<MidiMessage, 1024>;

    MidiInputCoreMidi();
    ~MidiInputCoreMidi();
    MidiInputCoreMidi(const MidiInputCoreMidi&) = delete;
    MidiInputCoreMidi& operator=(const MidiInputCoreMidi&) = delete;

    // Names of the MIDI sources, index = the index for open(). Non-ASCII characters become '?'.
    // Main thread; allocates.
    static std::vector<std::string> listDevices();

    // Connects to source `deviceIndex` and starts receiving. Returns false and fills `error` on failure.
    bool open(unsigned deviceIndex, std::string& error);
    // Disconnects. After it returns, no callback pushes into the queue again. Safe to call twice.
    // Messages already queued can still be popped.
    void close() noexcept;
    bool isOpen() const noexcept { return port_ != 0; }

    // Consumer side: one thread only.
    bool pop(MidiMessage& out) noexcept { return state_->queue.pop(out); }

    // Messages dropped because the queue was full (the callback can't wait).
    std::uint32_t droppedCount() const noexcept { return state_->dropped.load(std::memory_order_relaxed); }

private:
    // Everything the receive block touches lives here, NOT in the object. The block holds its own
    // shared_ptr, so even a callback that CoreMIDI starts late (after close() or after the object is
    // destroyed) finds valid memory. See close() in the .cpp.
    struct State
    {
        Queue queue;
        std::atomic<std::uint32_t> dropped{0};
        std::atomic<std::uint32_t> activeConnection{0}; // which open() may push; 0 = none
        std::atomic<std::uint32_t> callbacksRunning{0};
        static_assert(std::atomic<std::uint32_t>::is_always_lock_free);
    };

    std::shared_ptr<State> state_; // created once, never replaced: pop() is safe at any time
    std::uint32_t port_ = 0;       // MIDIPortRef
    std::uint32_t connection_ = 0; // counts open() calls; a number is never reused
};

} // namespace fss::midi
