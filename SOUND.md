# Sound in Workshop

Open **Sound** or choose **Open in Sound** on a sound, mixer, variation bank
or music asset. The library uses the project's asset database. To narrow
the list, enter a name or path under **Find project audio** and leave the field.
The three panes can be resized and redocked. Workshop remembers the layout.

## What am I hearing?

The bottom transport plays an isolated audition through Garnet's runtime
mixer. Opening the tab does not open a device. Leaving it stops playback.
The output meter, voice names and routes describe this audition. They do
not measure a running game.

- Selecting a clip pins it while you edit a document. **Play** routes the
  clip through the highlighted strip. **Loop** repeats it. With a bank or
  song open, **Listen to clip** previews the pinned clip directly.
- **Waveform** decodes the pinned clip. Click a point on the waveform to
  listen from there. The waveform is normalized for browsing. Use the
  meters for actual channel peaks. Red marks a peak at or above full scale.
- Drag the source around the listener to compare stereo placement and
  distance falloff. Try changing the audible range and occlusion. These
  audition controls do not edit scene emitters. **Center source** resets
  the position.
- The first mixer in path order is the default. Open a different mixer
  to use it for subsequent auditions. With no mixer, clips go to master.
  If a bank or song names a missing bus, the transport reports the fallback.

## Mix and route

Enter an asset name and choose **+ Mixer** for a starting mix with music,
sound effects, ambience and dialogue. Each channel strip has a stereo
meter, peak readout, gain, mute and solo. Mute and solo are temporary.
A gain drag previews the change and commits one edit on release.
Use the name field below the strips to add a bus or capture a snapshot.
Snapshots store master and bus gains. Recall is undoable.

Select a bus name to inspect its output, parallel sends and ordered
effect chain. Outputs can go to master or an earlier bus. A **Pre** send
continues when you lower the source fader. **Mute** silences the send too.
Feedback routes are rejected. Add inserts, bypass them, change parameters
or move an insert up in the chain. HRTF angles use radians. A routing
or effect change rebuilds the graph and stops playback. Press **Play**
again to hear it. Gain and snapshot changes work during playback.

## Vary repeated sounds

Create a **Variation bank**, select a clip and give a group a name.
**+ Group from selected clip** creates the first entry. Pin more clips
and use **+ Add selected clip**. Each entry has its own weight, gain,
pitch and listen button. **Trigger** runs the group's actual selection
policy, cooldown and voice limit. Compare a sequence with random or
weighted no-repeat. Group gain and pitch jitter vary repeated triggers.

### Listen to a pattern

**Run pattern** auditions the selected group eight times at 0.4-second
intervals by default. Open **Timing & history** to adjust the next run.

- **On interval** schedules from the previous attempt. This lets longer
  clips overlap and reveals voice limits. **After clip** adds the gap
  after the chosen clip's duration, accounting for pitch and sample rate.
- **Timing variation** randomizes the interval or gap around the set
  value. At 25%, a 0.4-second interval varies from 0.3 to 0.5 seconds.
  **Fixed seed** makes the sequence reproducible for comparing edits.
- A count of zero repeats until stopped. A skipped trigger counts as
  an attempt. The latest five events show either the chosen clip and
  its gain and pitch or a reason for skipping it. Times are relative to
  the first trigger on the mixer's sample clock.
- **Stop** keeps the results for inspection. Run again to start fresh.
  Changing the group, switch case or document stops the pattern.
  Timing and history are audition settings and never change the bank.

### Select variations with gameplay parameters

For a switch, enter a game parameter such as `terrain` and a case value
such as `sand`, then assign the value to an entry. Repeat with another
value. Pick a case and trigger the group. A game supplies the same key
and value to its bank player. Unassign cases before removing entries to
avoid changing the meaning of stored indices.

## Compose adaptive music

Pin a clip before creating **Adaptive music**. The first stem starts
at full level in the default state. Add named stems from pinned clips,
then set their levels per state. New stems start silent until raised.
Duplicate a state to try a different mix and choose which state should
start in the game. Use stems with matching loop lengths and phase.

**Play state** starts the selected mix. Choose another state and press
**Play state** again while running. The runtime schedules an equal-power
crossfade at the next bar using the document's tempo and meter. Changing
the document itself stops the audition. Individual stem listen buttons
are useful for checking the source recording.

## Files and automation

Creation imports a new file under `audio/` in the asset root. Mixer,
bank and music documents use `.mixer.json`, `.sfxbank.json` and
`.music.json`. Clip paths written by the editor are relative to the
document. Use Workshop undo, redo and save. Saving an asset does not
automatically wire it to a game's playback code.

Use `workspace.mode.sound` and `sound.play`, `sound.repeat`,
`sound.stop`, `sound.loop`,
`sound.next`, `sound.mute`, `sound.solo` or `sound.new_{mixer,sfxbank,music}`
from the palette or MCP via `run_command`. File and selection attachments
link back to the document and selected bus, group or state. A raw clip
attachment provides asset metadata. The mode snapshot exposes audition
voices, routing, peak and RMS levels. Its `audition.pattern` field includes
the settings, counters, sample rate, start frame and latest 32 trigger
results in chronological order. Document kinds are `mixer`,
`sfxbank` and `music`. Use `get_document_schema` for operations and pass
the observed revision with `apply_document_operations`. For example,
this operation array adds a parallel reverb return to a starter mixer.

```json
[
  {"op":"add_bus","name":"Hall"},
  {"op":"add_effect","bus":"Hall","effect":{"type":"reverb","params":{"mix":1.0}}},
  {"op":"set_send","bus":"sfx","target":"Hall","gain":0.25,"pre_fader":false}
]
```

## What remains for parity

| Workflow | Reference and next acceptance test |
| --- | --- |
| Mix automation | [Unity Audio Mixer](https://docs.unity.com/en-us/engine/6000.6/manual/audio/mixer/specifics) and [Godot buses](https://docs.godotengine.org/en/stable/tutorials/audio/audio_buses.html). Drive a blend of mix states from gameplay and trace sidechain ducking through a visible routing graph. |
| Repetition | [Unity Audio Random Container](https://docs.unity3d.com/6000.0/Documentation/Manual/AudioRandomContainer-UI.html). Timed and consecutive auditions, randomized timing and history are available. Persist automatic playback policies in reusable game assets and check editor and game timing against the same trace. |
| Interactive music | [Godot interactive streams](https://docs.godotengine.org/en/stable/classes/class_audiostreaminteractive.html) and [Unreal Quartz](https://dev.epicgames.com/documentation/unreal-engine/overview-of-quartz-in-unreal-engine). Author per-transition rules, pickup clips, arbitrary beat subdivisions and sync changes across different-length clips. |
| Procedural sound | [Unreal MetaSounds](https://dev.epicgames.com/documentation/unreal-engine/metasounds-the-next-generation-sound-sources-in-unreal-engine). Patch reusable source, control and DSP nodes, then bind parameters to the game and audition them while playing. |
| Spatial scenes | [Godot AudioStreamPlayer3D](https://docs.godotengine.org/en/stable/classes/class_audiostreamplayer3d.html). Edit emitters, falloff curves and acoustic zones in the scene and follow the listener through them. |
| Runtime diagnosis | [Unreal Audio Insights](https://dev.epicgames.com/documentation/unreal-engine/audio-insights-in-unreal-engine) and [Unity Audio Profiler](https://docs.unity3d.com/6000.0/Documentation/Manual/ProfilerAudio.html). Record a game session, trace voices and virtual voices to emitters and inspect CPU, memory and streaming costs. |

Clip audition currently decodes into memory on demand with the runtime's
2,880,000-frame limit per clip (60 seconds at 48 kHz). Long-form streaming,
background waveform generation and testing device-specific output remain
separate work.

Run the audio-enabled integration suite with
`CRYSTAL_PATH="src:$(crystal env CRYSTAL_PATH)" crystal spec -Dpreview_mt -Dexecution_context -Dsound_editor spec/sound_mode_spec.cr`.
It renders offline without requiring a speaker or microphone.
