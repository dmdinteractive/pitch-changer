# Voice Swap — pitch-changer exhibit prototype

Two people sit across from each other wearing headphones. Each has a knob that changes the pitch of the **other** person's voice, and both hear themselves and each other through their headphones. There's also a **Solo** mode for one person, where the knob changes your own voice.

It runs as a single web page (`index.html`) in **Google Chrome** on a Mac. Chrome is needed because it can send audio to two different headphone outputs at once.

## Running it

Double-click **`Start Voice Swap.command`**. It starts a small local web server and opens the app in Chrome at http://localhost:8765. Close the Terminal window to stop it.

(The first time, macOS may block it: right-click the file → **Open** → **Open**.)

Opening `index.html` directly as a file doesn't work: Chrome blocks the audio processor for pages opened from disk.

Then click **Allow microphone access**, pick your devices under **Setup**, and press **Start**.

## Hardware setups

| Setup | Mics | Headphones |
|---|---|---|
| Two USB headsets / USB-C headphone adapters | One mic per person | Two separate outputs |
| Audio interface with 2 inputs, 4+ outputs | Input 1 = A, input 2 = B | Outputs 1/2 = A, 3/4 = B |
| Solo testing with one pair of headphones | Same mic for both | One output: A = left ear, B = right ear |

## Using two identical headsets (e.g. two Logitech H390s)

macOS gives identical headsets the same name, so the app numbers them: **#1** and **#2**. A headset's mic and headphones share a number, and picking a person's mic also picks the headphones from the same headset. On first run, person A gets #1 and person B gets #2.

To check which physical headset is which, open **Setup**:

- **Test mics:** shows a live level bar next to each mic. Talk into one headset and only its bar should move.
- **Beep:** plays a short tone in that person's headphones (higher for A, lower for B).
- **Swap A ⇄ B:** swaps the two people's devices if they're reversed.

A yellow warning appears if both people share a mic or headphones, or if someone's mic and headphones are on different headsets. If a mic bar never moves, check the mute switch on that headset's cable. Plugging a headset into a different USB port can change which one is picked, so re-check after moving cables.

## Controls

- **Knobs:** drag up/down, scroll, or use the arrow keys. Double-click to center.
- **Keyboard:** Z / X = Person A down/up, N / M = Person B down/up.
- **MIDI:** a USB MIDI controller with knobs works. Press **Map MIDI knob**, then turn the hardware knob.

## Settings

- **Two people / Solo:** switch at the top of the page.
- **Knob range:** how far the pitch can move (default ±12 semitones = one octave).
- **Who hears it:** *Both* (you hear your own voice changed by the other person's knob too) or *Only the knob holder* (your own voice comes back unchanged, with no added delay).
- **Background noise:**
  - *Noise suppression:* Chrome's speech filter for steady noise like fans and crowd hum. Takes effect on the next Start.
  - *Rumble filter:* cuts hum and thumps below 100 Hz.
  - *Noise gate:* mutes a mic while nobody is talking into it. Raise it until the white mark on the mic meter sits just above the room noise but below speech.
- **Shifter grain:** smaller = tighter but more robotic, larger = smoother but more echo-y.
- **Auto-center:** returns the knobs to zero after a set idle time, so each new pair of visitors starts fresh.

Settings are saved in the browser between sessions.

## How it works

Audio is processed with the Web Audio API. Pitch shifting is a delay-line shifter with waveform-aligned crossfades (SOLA style), running in an AudioWorklet. It's accurate to within a few cents and adds roughly 5–15 ms of delay. In two-output mode, each pair of headphones gets its own `AudioContext`, routed with `AudioContext.setSinkId`.
