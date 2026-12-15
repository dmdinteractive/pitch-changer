// Core Audio I/O: one HAL output unit on one device (the app's private aggregate of
// both headsets), so all mics and headphones run in the same audio callback.
#include "voiceswap.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#define MAX_IO 4096
#define MAX_CH 64

struct vs_io {
    AudioUnit unit;
    vs_engine *e;
    int num_in, num_out, enable_input;
    AudioBufferList *in_list;
    float *in_mem;
    const float *in_ptrs[MAX_CH];
    float *out_ptrs[MAX_CH];
    _Atomic unsigned long long callbacks;
    _Atomic int last_frames;
};

static OSStatus render_cb(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                          UInt32 bus, UInt32 frames, AudioBufferList *io_data) {
    (void)bus;
    vs_io *io = ref;
    int nin = 0;
    if (io->enable_input && io->num_in > 0 && frames <= MAX_IO) {
        for (int i = 0; i < io->num_in; i++) {
            io->in_list->mBuffers[i].mNumberChannels = 1;
            io->in_list->mBuffers[i].mDataByteSize = frames * sizeof(float);
            io->in_list->mBuffers[i].mData = io->in_mem + (size_t)i * MAX_IO;
        }
        AudioUnitRenderActionFlags f = 0;
        if (AudioUnitRender(io->unit, &f, ts, 1, frames, io->in_list) == noErr) nin = io->num_in;
    }
    (void)flags;
    int nout = (int)io_data->mNumberBuffers;
    if (nout > MAX_CH) nout = MAX_CH;
    for (int c = 0; c < nout; c++) io->out_ptrs[c] = io_data->mBuffers[c].mData;
    vs_process(io->e, io->in_ptrs, nin, io->out_ptrs, nout, (int)frames);
    atomic_fetch_add_explicit(&io->callbacks, 1, memory_order_relaxed);
    atomic_store_explicit(&io->last_frames, (int)frames, memory_order_relaxed);
    return noErr;
}

#define CHECK(call, what)                                                         \
    do {                                                                          \
        OSStatus _s = (call);                                                     \
        if (_s != noErr) {                                                        \
            snprintf(err, err_len, "%s failed (error %d)", what, (int)_s);        \
            vs_io_stop(io);                                                       \
            return NULL;                                                          \
        }                                                                         \
    } while (0)

vs_io *vs_io_start(AudioDeviceID device, vs_engine *e, int enable_input, int num_in, int num_out,
                   int buffer_frames, char *err, int err_len) {
    if (num_in > MAX_CH || num_out > MAX_CH) { snprintf(err, err_len, "Too many channels"); return NULL; }
    vs_io *io = calloc(1, sizeof *io);
    io->e = e; io->num_in = num_in; io->num_out = num_out; io->enable_input = enable_input && num_in > 0;
    if (io->enable_input) {
        io->in_mem = calloc((size_t)num_in * MAX_IO, sizeof(float));
        io->in_list = calloc(1, offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * num_in);
        io->in_list->mNumberBuffers = num_in;
        for (int i = 0; i < num_in; i++) io->in_ptrs[i] = io->in_mem + (size_t)i * MAX_IO;
    }

    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent comp = AudioComponentFindNext(NULL, &d);
    if (!comp) { snprintf(err, err_len, "Audio output unit not found"); vs_io_stop(io); return NULL; }
    CHECK(AudioComponentInstanceNew(comp, &io->unit), "Creating the audio unit");

    UInt32 one = 1, zero = 0;
    CHECK(AudioUnitSetProperty(io->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                               io->enable_input ? &one : &zero, sizeof one), "Enabling input");
    CHECK(AudioUnitSetProperty(io->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, sizeof one),
          "Enabling output");
    CHECK(AudioUnitSetProperty(io->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                               sizeof device), "Selecting the audio device");

    AudioObjectPropertyAddress a = { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    UInt32 bf = (UInt32)buffer_frames;
    AudioObjectSetPropertyData(device, &a, 0, NULL, sizeof bf, &bf);   // best effort; the device may round it

    Float64 sr = 48000;
    UInt32 size = sizeof sr;
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &sr);

    AudioStreamBasicDescription f = { 0 };
    f.mSampleRate = sr;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    f.mBytesPerPacket = 4; f.mFramesPerPacket = 1; f.mBytesPerFrame = 4; f.mBitsPerChannel = 32;
    f.mChannelsPerFrame = (UInt32)num_out;
    CHECK(AudioUnitSetProperty(io->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f),
          "Setting the output format");
    if (io->enable_input) {
        f.mChannelsPerFrame = (UInt32)num_in;
        CHECK(AudioUnitSetProperty(io->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &f, sizeof f),
              "Setting the input format");
    }
    UInt32 maxf = MAX_IO;
    AudioUnitSetProperty(io->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxf, sizeof maxf);

    AURenderCallbackStruct cb = { render_cb, io };
    CHECK(AudioUnitSetProperty(io->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb),
          "Installing the audio callback");
    CHECK(AudioUnitInitialize(io->unit), "Initializing audio");
    CHECK(AudioOutputUnitStart(io->unit), "Starting audio");
    return io;
}

void vs_io_stop(vs_io *io) {
    if (!io) return;
    if (io->unit) {
        AudioOutputUnitStop(io->unit);
        AudioUnitUninitialize(io->unit);
        AudioComponentInstanceDispose(io->unit);
    }
    free(io->in_list);
    free(io->in_mem);
    free(io);
}

unsigned long long vs_io_callbacks(vs_io *io) { return io ? atomic_load(&io->callbacks) : 0; }
int vs_io_last_frames(vs_io *io) { return io ? atomic_load(&io->last_frames) : 0; }
