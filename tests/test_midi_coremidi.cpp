// Tests for hosts/midi/midi_input_coremidi (macOS port) without any hardware: the test creates its own
// *virtual* MIDI source (what a software keyboard does), opens it through MidiInputCoreMidi and sends to it.
// Where CoreMIDI is unavailable (a sandbox or headless CI without a MIDI server) the tests are skipped.
#include "midi_input_coremidi.h"

#include <catch2/catch_test_macros.hpp>

#include <CoreMIDI/CoreMIDI.h>
#include <mach/mach_time.h>
#include <unistd.h>

#include <chrono>
#include <initializer_list>
#include <string>
#include <thread>
#include <vector>

using namespace fss::midi;
using namespace std::chrono_literals;

namespace {

class VirtualSource
{
public:
    VirtualSource() : name_("CFS test source " + std::to_string(getpid()))
    {
        static MIDIClientRef client = 0; // never disposed: see sharedClient() in midi_input_coremidi.cpp
        if (client == 0 && MIDIClientCreate(CFSTR("CFS test"), nullptr, nullptr, &client) != noErr)
        {
            client = 0;
            return;
        }
        CFStringRef name = CFStringCreateWithCString(nullptr, name_.c_str(), kCFStringEncodingASCII);
        if (MIDISourceCreateWithProtocol(client, name, kMIDIProtocol_1_0, &source_) != noErr)
            source_ = 0;
        CFRelease(name);
    }
    ~VirtualSource()
    {
        if (source_ != 0)
            MIDIEndpointDispose(source_);
    }
    VirtualSource(const VirtualSource&) = delete;
    VirtualSource& operator=(const VirtualSource&) = delete;

    // Its index in listDevices(), or -1. The MIDI server may take a moment to publish a new source.
    int index() const
    {
        if (source_ == 0)
            return -1;
        for (int tries = 0; tries < 100; ++tries)
        {
            const auto names = MidiInputCoreMidi::listDevices();
            for (std::size_t i = 0; i < names.size(); ++i)
                if (names[i].find(name_) != std::string::npos)
                    return static_cast<int>(i);
            std::this_thread::sleep_for(10ms);
        }
        return -1;
    }

    // Sends UMP words, one packet each, at host time `when`.
    bool send(const std::vector<std::uint32_t>& words, MIDITimeStamp when = mach_absolute_time()) const
    {
        for (std::uint32_t word : words)
        {
            MIDIEventList list{};
            MIDIEventPacket* packet = MIDIEventListInit(&list, kMIDIProtocol_1_0);
            packet = MIDIEventListAdd(&list, sizeof(list), packet, when, 1, &word);
            if (packet == nullptr || MIDIReceivedEventList(source_, &list) != noErr)
                return false;
        }
        return true;
    }

private:
    std::string name_;
    MIDIEndpointRef source_ = 0;
};

// Delivery is asynchronous: pop until `count` messages arrived or two seconds passed.
std::vector<MidiMessage> receive(MidiInputCoreMidi& in, std::size_t count)
{
    std::vector<MidiMessage> out;
    const auto deadline = std::chrono::steady_clock::now() + 2s;
    MidiMessage m;
    while (out.size() < count && std::chrono::steady_clock::now() < deadline)
    {
        if (in.pop(m))
            out.push_back(m);
        else
            std::this_thread::sleep_for(1ms);
    }
    return out;
}

} // namespace

TEST_CASE("MidiInputCoreMidi: messages from a virtual source arrive through pop()", "[midi][coremidi]")
{
    VirtualSource source;
    const int index = source.index();
    if (index < 0)
        SKIP("CoreMIDI is not available here");

    MidiInputCoreMidi in;
    std::string error;
    REQUIRE(in.open(static_cast<unsigned>(index), error));
    CHECK(in.isOpen());

    // Note on, clock (must be ignored), mod wheel, pitch bend full up, note off.
    REQUIRE(source.send({0x20903C64u, 0x10F80000u, 0x20B0017Fu, 0x20E07F7Fu, 0x20803C40u}));
    const auto m = receive(in, 4);
    REQUIRE(m.size() == 4);
    CHECK((m[0].status == 0x90 && m[0].data1 == 60 && m[0].data2 == 100));
    CHECK((m[1].status == 0xB0 && m[1].data1 == 1 && m[1].data2 == 127));
    CHECK(classify(m[2]).pitchBend == 1.0f);
    CHECK((m[3].status == 0x80 && m[3].data1 == 60 && m[3].data2 == 64));
    CHECK(m[3].timestampMs < 5000u); // milliseconds since open(), not raw host ticks
    CHECK(in.droppedCount() == 0);

    // A packet time of 0 means "now".
    REQUIRE(source.send({0x20903D64u}, 0));
    const auto now = receive(in, 1);
    REQUIRE(now.size() == 1);
    CHECK(now[0].timestampMs < 5000u);

    in.close();
    in.close(); // twice is fine
    CHECK_FALSE(in.isOpen());
    REQUIRE(source.send({0x20903C64u}));
    std::this_thread::sleep_for(50ms);
    MidiMessage extra;
    CHECK_FALSE(in.pop(extra));

    // Re-opening works, and a second object on the same source gets its own copy of each message.
    MidiInputCoreMidi second;
    REQUIRE(in.open(static_cast<unsigned>(index), error));
    REQUIRE(second.open(static_cast<unsigned>(index), error));
    REQUIRE(source.send({0x20904064u}));
    CHECK(receive(in, 1).size() == 1);
    CHECK(receive(second, 1).size() == 1);
}

TEST_CASE("MidiInputCoreMidi: a burst fills the queue, drops are counted, order is kept", "[midi][coremidi]")
{
    VirtualSource source;
    const int index = source.index();
    if (index < 0)
        SKIP("CoreMIDI is not available here");

    MidiInputCoreMidi in;
    std::string error;
    REQUIRE(in.open(static_cast<unsigned>(index), error));

    constexpr std::uint32_t kSent = 1500;
    constexpr std::uint32_t kCapacity = MidiInputCoreMidi::Queue::kCapacity;
    std::vector<std::uint32_t> words;
    for (std::uint32_t i = 0; i < kSent; ++i) // CC number and value encode the sequence number
        words.push_back(0x20B00000u | ((i >> 7) << 8) | (i & 0x7Fu));
    REQUIRE(source.send(words));

    // Don't pop until everything has been delivered.
    for (int tries = 0; tries < 200 && in.droppedCount() < kSent - kCapacity; ++tries)
        std::this_thread::sleep_for(10ms);
    CHECK(in.droppedCount() == kSent - kCapacity);

    const auto m = receive(in, kCapacity);
    REQUIRE(m.size() == kCapacity);
    bool intact = true;
    for (std::uint32_t i = 0; i < kCapacity; ++i)
        intact = intact && m[i].status == 0xB0 && m[i].data1 == (i >> 7) && m[i].data2 == (i & 0x7Fu);
    CHECK(intact);

    // The queue works normally afterwards.
    REQUIRE(source.send({0x20903C64u}));
    const auto after = receive(in, 1);
    REQUIRE(after.size() == 1);
    CHECK((after[0].status == 0x90 && after[0].data1 == 60));
}

TEST_CASE("MidiInputCoreMidi: close() while messages are streaming", "[midi][coremidi]")
{
    VirtualSource source;
    const int index = source.index();
    if (index < 0)
        SKIP("CoreMIDI is not available here");

    std::atomic<bool> stop{false};
    std::thread sender([&] {
        while (!stop.load())
        {
            source.send({0x20903C64u, 0x20803C00u});
            std::this_thread::sleep_for(100us);
        }
    });
    int failedOpens = 0, lateMessages = 0;
    for (int round = 0; round < 50; ++round)
    {
        MidiInputCoreMidi in; // destroyed every round, with callbacks possibly still in flight
        std::string error;
        if (!in.open(static_cast<unsigned>(index), error))
        {
            ++failedOpens;
            continue;
        }
        std::this_thread::sleep_for(2ms);
        in.close();
        MidiMessage m;
        while (in.pop(m)) {} // drain what arrived before close()...
        std::this_thread::sleep_for(1ms);
        if (in.pop(m)) // ...after which nothing new may appear
            ++lateMessages;
    }
    stop.store(true);
    sender.join();
    CHECK(failedOpens == 0);
    CHECK(lateMessages == 0);
}
