// midi_input_coremidi.cpp: see the header for the threading story.
//
// Which CoreMIDI receive API: MIDIInputPortCreateWithProtocol(kMIDIProtocol_1_0), not the older
// MIDIReadProc. It delivers Universal MIDI Packets (UMP), where every MIDI 1.0 channel message is one
// complete 32-bit word: no running status, no messages split across packets, nothing to parse with state.
// MIDIReadProc hands over raw bytes (we would need MidiStreamParser) and is deprecated. CoreMIDI converts
// whatever the device speaks into the protocol we ask for.
#include "midi_input_coremidi.h"

#include <CoreMIDI/CoreMIDI.h>
#include <mach/mach_time.h>

#include <thread>

namespace fss::midi {

namespace {

// One MIDI client for the whole process, created on first use and never disposed. Apple's documentation
// of MIDIClientDispose says that disposing a process's last client can shut the MIDI server down and make
// every later MIDIClientCreate fail, and the OS cleans up at exit anyway. Main thread only.
MIDIClientRef sharedClient(OSStatus& status) noexcept
{
    static MIDIClientRef client = 0;
    status = noErr;
    if (client == 0)
    {
        status = MIDIClientCreate(CFSTR("CFS"), nullptr, nullptr, &client);
        if (status != noErr)
            client = 0; // not cached: a later call may succeed
    }
    return client;
}

std::string toAscii(CFStringRef s)
{
    std::string out;
    const CFIndex length = CFStringGetLength(s);
    for (CFIndex i = 0; i < length; ++i)
    {
        const UniChar c = CFStringGetCharacterAtIndex(s, i); // UTF-16, like the WinMM names
        out.push_back(c >= 0x20 && c < 0x7F ? static_cast<char>(c) : '?'); // keep console output ASCII
    }
    return out;
}

} // namespace

MidiInputCoreMidi::MidiInputCoreMidi() : state_(std::make_shared<State>()) {}

MidiInputCoreMidi::~MidiInputCoreMidi() { close(); }

std::vector<std::string> MidiInputCoreMidi::listDevices()
{
    std::vector<std::string> names;
    OSStatus status = noErr;
    if (sharedClient(status) == 0) // connects us to the MIDI server
        return names;
    const ItemCount count = MIDIGetNumberOfSources();
    for (ItemCount i = 0; i < count; ++i)
    {
        // The "display name" is what Audio MIDI Setup shows: device and port name combined.
        CFStringRef name = nullptr;
        const MIDIEndpointRef source = MIDIGetSource(i);
        if (source != 0 && MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name) == noErr
            && name != nullptr)
        {
            names.push_back(toAscii(name));
            CFRelease(name); // "Get...Property" still hands us a reference we own
        }
        else
            names.push_back("(unavailable)"); // keep index == source index
    }
    return names;
}

bool MidiInputCoreMidi::open(unsigned deviceIndex, std::string& error)
{
    close();
    OSStatus status = noErr;
    const MIDIClientRef client = sharedClient(status);
    if (client == 0)
    {
        error = "MIDIClientCreate failed (OSStatus " + std::to_string(status) + ")";
        return false;
    }
    const MIDIEndpointRef source =
        deviceIndex < MIDIGetNumberOfSources() ? MIDIGetSource(deviceIndex) : MIDIEndpointRef{0};
    if (source == 0)
    {
        error = "no MIDI source with index " + std::to_string(deviceIndex);
        return false;
    }

    // Packet times are in mach "host time" ticks (24 MHz on Apple Silicon). Look up the conversion to
    // nanoseconds here, once, so the callback only multiplies and divides.
    mach_timebase_info_data_t timebase{};
    mach_timebase_info(&timebase);
    const std::uint64_t openedAt = mach_absolute_time();

    // Copies captured by the block (by value: the block outlives this function).
    const std::shared_ptr<State> state = state_;
    const std::uint32_t connection = ++connection_;
    state->activeConnection.store(connection);

    MIDIPortRef port = 0;
    status = MIDIInputPortCreateWithProtocol(
        client, CFSTR("CFS input"), kMIDIProtocol_1_0, &port,
        // ---- runs on CoreMIDI's high-priority thread: no allocation, no locks, no I/O ----
        ^(const MIDIEventList* list, void* /*sourceRefCon*/) {
            // Announce ourselves BEFORE checking the flag; close() clears the flag BEFORE reading the
            // counter. With sequentially consistent atomics at least one side sees the other, so either
            // we don't touch the queue or close() waits for us.
            state->callbacksRunning.fetch_add(1);
            if (state->activeConnection.load() == connection)
            {
                const MIDIEventPacket* packet = &list->packet[0];
                for (UInt32 p = 0; p < list->numPackets; ++p)
                {
                    const std::uint64_t at = packet->timeStamp != 0 ? packet->timeStamp // 0 means "now"
                                                                    : mach_absolute_time();
                    const std::uint64_t ticks = at > openedAt ? at - openedAt : 0;
                    const auto ms = static_cast<std::uint32_t>(ticks * timebase.numer / timebase.denom / 1000000u);
                    // A packet may hold several messages of different sizes: step over each one whole,
                    // so the 2nd word of a sysex chunk is never mistaken for a note.
                    for (UInt32 w = 0; w < packet->wordCount; w += umpWordCount(packet->words[w]))
                    {
                        MidiMessage m;
                        if (unpackUmpWord(packet->words[w], ms, m) && !state->queue.push(m))
                            state->dropped.fetch_add(1, std::memory_order_relaxed); // full: never wait
                    }
                    packet = MIDIEventPacketNext(packet);
                }
            }
            state->callbacksRunning.fetch_sub(1);
        });
    if (status != noErr)
    {
        state->activeConnection.store(0);
        error = "MIDIInputPortCreateWithProtocol failed (OSStatus " + std::to_string(status) + ")";
        return false;
    }
    status = MIDIPortConnectSource(port, source, nullptr);
    if (status != noErr)
    {
        state->activeConnection.store(0);
        MIDIPortDispose(port);
        error = "MIDIPortConnectSource failed (OSStatus " + std::to_string(status) + ")";
        return false;
    }
    port_ = port;
    return true;
}

void MidiInputCoreMidi::close() noexcept
{
    if (port_ == 0)
        return;
    // Unlike WinMM's midiInReset, neither MIDIPortDisconnectSource nor MIDIPortDispose is documented to
    // wait for a callback that is already running (or about to run). So we don't rely on them:
    //   1. clear the flag: a callback that starts from now on does nothing;
    //   2. dispose the port (which also drops its connections);
    //   3. wait out a callback that got in before step 1. It only unpacks and pushes: microseconds.
    state_->activeConnection.store(0);
    MIDIPortDispose(port_);
    while (state_->callbacksRunning.load() != 0)
        std::this_thread::yield(); // main thread, so waiting is allowed
    port_ = 0;
}

} // namespace fss::midi
