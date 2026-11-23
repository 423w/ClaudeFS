# CFS First Sounds

[index.html](index.html) is a hands-on introduction to CFS for someone who has never touched a synth. It has ten
one-gesture "moments", six hidden secrets, three make-your-own challenges, four presets and a final map of the
plugin's editor. Open the file in a browser (double-click works) and press a key. It is one self-contained file:
no build step, no libraries, nothing downloaded. Progress is kept in the browser's `localStorage` when that's
allowed, and the page works without it.

It is **not** the plugin. It's a small Web Audio model of CFS's signal flow, written to *behave* like CFS, so
that what the reader learns (what Ratio does, what a modulator's envelope does, where the filter sits) is true
of the real thing. This file lists where the model matches the DSP in `core/` and where it simplifies.

## The moments

| # | Moment | The gesture | What gets named |
|---|--------|-------------|-----------------|
| 1 | Play a note | any key | (nothing yet: a plain sine on Operator D) |
| 2 | One knob, a bell | drag C's Level up | Level |
| 3 | Who's pushing? | "Hear the pusher" on, then off | Operator C / D, modulator / carrier |
| 4 | Ratio | two whole ratios, then Free and an in-between one | Ratio (and Ctrl in the real editor) |
| 5 | A note's life | Pluck ↔ Pad slider, both ends | Attack, Decay, Sustain, Release, envelope |
| 6 | Bright at the start | C's Decay down | a modulator's envelope = brightness over time |
| 7 | Darken, then move | Cutoff down, then Env amount up | Filter, Cutoff, Env amount, F decay |
| 8 | Wobble | LFO2 > cutoff up, then change LFO2 rate | LFO, LFO 2 |
| 9 | Make it huge | Unison ≥ 4 | Unison, Detune, Width |
| 10 | Put it in a room | Reverb mix up, then Chorus or Delay on | the FX page |

Then there are the challenges (bell, bass, pad, each a checklist of parameter targets with hints) and the CFS map.
The map is built from `hosts/clap/editor_ui.cpp`'s real layout and captions. Secrets unlock as you go: Feedback
(saw from a sine), the 3.5 church-bell ratio, Waves, Resonance, Vibrato (LFO 1), and Algorithms (Operators A and B).

Controls use the param table's names, ranges and skews (`core/include/fss/synth/params.h`). Inside a panel they
show the editor's captions: its `caption()` rule is ported, so "LFO2 rate" reads "Rate" under LFO 2, just as in
the plugin. Until a moment has let you hear a control, it shows a plain-words label instead ("brightness", "the
pusher").

## How the model maps to the real DSP

| CFS (core/) | The page (`makeCore()` in index.html) | Same? |
|---|---|---|
| 4 operators, phase modulation, `level · env · wave(phase + pm)`, pm in radians, modulator Level = index (`operator.h`) | the same formula, phase in cycles, pm in radians | **same** |
| 8 algorithms as a 4×4 matrix, carriers at 1/N (`algorithm.h`) | the same 8 edge lists, compiled to the same matrix and 1/N carrier gains | **same** |
| self-feedback reads the operator's previous output, averaged over two samples (`fm_voice.h`) | the same two-sample average | **same** |
| 9 waves, band-limited saw and square (`op_waves.h`) | the same 9 shapes; saw and square with a PolyBLEP; the sine-family waves (half, abs, quarter, alt, camel) are naive | close: no DC handling, more aliasing at the top |
| sine from a table (`sine.h`) | a 4096-point table, linear interpolation | close |
| Ratio snaps to 1/8, 1/4, 1/2, 1..32 unless Ctrl (`snapRatio`) | the same snap list; the **Free** switch stands in for Ctrl | **same** |
| ADSR: attack is a capacitor-like curve (overshoot to 1.3), decay/release are exponential, times = "time to −60 dB", retrigger from the current level (`adsr.h`) | linear attack; one-pole exponential decay/release with the same −60 dB time definition; retrigger from the current level | close: the attack curve is straighter |
| no separate amp envelope: the carriers' envelopes are the volume | the same (the diagram's "Amp" box is just level and pan) | **same** |
| TPT state-variable filter per voice, stereo, LP/BP/HP/Notch, cutoff smoothed in octaves (`svf.h`) | the same TPT SVF ([ZAV]), per voice, L and R; coefficients every 8 samples; BP normalized to unity peak | close |
| filter envelope in octaves, key tracking around middle C | the same units (Env amount in octaves, key track per octave from C4) | **same** |
| LFO 1 per voice → vibrato; LFO 2 global → cutoff and FM index (`lfo.h`, `voice.h`) | the same split; 7 shapes; LFO 2 retrigger restarts on each note | close: no LFO 1 delay/fade, no key sync switch |
| unison: n copies spread over Detune cents, constant-power panned over Width, power-normalized (`voice.h`) | the same spread, pan law and √(2/n) normalization; random start phases for the copies | close |
| param smoothing (levels 5 ms, cutoff 10 ms) | one 10 ms one-pole for levels, cutoff, resonance and output | close |
| FX order drive > crush > chorus > flanger > phaser > delay > reverb > width (`fx_chain.h`) | chorus > delay > reverb, in that order, as Web Audio nodes | a subset, same order |
| output soft clip: transparent below ±0.8, smooth knee to ±1 (`engine.h softClip`) | the same curve, in a WaveShaper | **same** |

## Where it simplifies (on purpose)

- **No velocity.** Computer keys have no touch, so every note plays at 0.8, and Vel sens, Key level, Key rate and
  Vel > cutoff are left out. (The E-piano and Bell presets lose some life because of this.)
- **The effects are Web Audio nodes, not CFS's DSP.** The chorus is one delay line per side, swept in opposite
  directions (CFS has 1 to 4 voices with phase offsets). The delay is a ping-pong with a fixed 6 kHz damping and a
  time in ms (no tempo sync). The reverb is a `ConvolverNode` fed with generated noise that dies away 60 dB in
  Decay seconds and gets duller as it goes. CFS uses an 8-line FDN (`reverb.h`, D17). Same knob meanings,
  different sound.
- **Safe ears, which CFS doesn't need.** A limiter (−10 dB threshold, 20:1) and the soft clip sit before the
  volume, the volume fades in from silence when audio starts, and moment 8's setup only raises Resonance to 2.5.
  CFS has only the soft clip.
- **8 voices**, with stealing (the quietest released voice, else the oldest). CFS has 16. No mono/legato/glide.
- **No mod matrix, no mod envelope, no fixed-frequency operators, no detune knob** (presets use detune
  internally), no FM 2x oversampling, no drive/crush/flanger/phaser/width. The map shows where they live.
- **The scope** watches the synth before the effects, so the wave stays readable. Its harmonic lines are
  multiples of the last note played, which makes in-between ratios visibly "miss" them (moment 4).
- **The presets** are approximations of `presets.h` (E-piano, Bell hall, Supersaw, Wobble bass), minus velocity
  and key scaling, with a loudness trim so they sit near each other.

## Engine and testing notes

- The DSP core is one function, `makeCore(sampleRate)`, that depends on nothing outside itself. Its own source text
  (`makeCore.toString()`) becomes the AudioWorklet module, through a Blob URL. If the browser refuses that, the same
  core runs in a `ScriptProcessorNode` on the main thread (it can crackle when the page is busy). Add `#scriptprocessor`
  to the URL to force the fallback for testing. The pill in the header shows which engine is running (hover over it).
- `window.cfsLearn` in the browser console exposes the patch, the state, the audio graph, `goto(i)`, `setValue(id, v)`
  and `noteOn(src, note)`, for driving the page without a mouse.
- Measured in Node (offline render of the core): ratio 1.4 puts its sidebands at 0.4f and 2.4f with nothing on the
  harmonics; feedback 1.5 on a carrier gives a 1/n-like series; the worst case (8 notes × 8 unison copies, every
  operator active) takes about 0.2 s of CPU per second of audio on this machine.
