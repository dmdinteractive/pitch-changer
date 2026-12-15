// MIDI input: listens to every connected MIDI source and reports Control Change messages.
// Reconnects automatically when controllers are plugged in or removed.
#include "voiceswap.h"
#include <CoreMIDI/CoreMIDI.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static MIDIClientRef g_client;
static MIDIPortRef g_port;
static vs_midi_cc_cb g_cb;
static void *g_ctx;

static void connect_all(void) {
    ItemCount n = MIDIGetNumberOfSources();
    for (ItemCount i = 0; i < n; i++) {
        MIDIEndpointRef src = MIDIGetSource(i);
        MIDIPortDisconnectSource(g_port, src);
        MIDIPortConnectSource(g_port, src, NULL);
    }
}

static void notify_proc(const MIDINotification *m, void *ref) {
    (void)ref;
    if (m->messageID == kMIDIMsgSetupChanged) connect_all();
}

static void read_proc(const MIDIPacketList *pl, void *ref, void *src) {
    (void)ref; (void)src;
    const MIDIPacket *p = &pl->packet[0];
    for (UInt32 i = 0; i < pl->numPackets; i++) {
        int status = 0;
        for (int j = 0; j < p->length;) {
            unsigned char b = p->data[j];
            if (b & 0x80) {                       // status byte
                if (b >= 0xF0) { j++; continue; } // system messages: ignore
                status = b; j++;
                continue;
            }
            // data bytes under running status
            int type = status & 0xF0;
            int len = (type == 0xC0 || type == 0xD0) ? 1 : 2;
            if (j + len > p->length) break;
            if (type == 0xB0 && g_cb) g_cb(g_ctx, status & 0x0F, p->data[j], p->data[j + 1]);
            j += len;
        }
        p = MIDIPacketNext(p);
    }
}

int vs_midi_start(vs_midi_cc_cb cb, void *ctx) {
    g_cb = cb; g_ctx = ctx;
    if (g_client) return 0;
    if (MIDIClientCreate(CFSTR("Voice Swap"), notify_proc, NULL, &g_client) != noErr) return -1;
    if (MIDIInputPortCreate(g_client, CFSTR("Voice Swap In"), read_proc, NULL, &g_port) != noErr) return -1;
    connect_all();
    return 0;
}
