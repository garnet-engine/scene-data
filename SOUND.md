# Sound in Workshop

Open **Sound** or choose **Open in Sound** on a sound, mixer, variation bank,
sound patch, distance profile or music asset. The library uses the project's asset database. To narrow
the list, enter a name or path under **Find project audio** and leave the field.
The three panes can be resized and redocked. Workshop remembers the layout.

## What am I hearing?

The bottom transport plays an isolated audition through Garnet's runtime
mixer. Opening the tab does not open a device. Leaving it stops playback.
The output meter, voice names and routes describe this audition. They do
not measure a running game.

- Selecting a clip pins it while you edit a document. **Play** routes the
  clip through the highlighted strip. **Loop** repeats it. With a bank, song
  or patch open, **Listen to clip** previews the pinned clip directly.
- **Waveform** analyzes the pinned clip in the background. Playing or
  layering a clip also starts the scan. **Cancel scan** leaves playback
  running. The bars are normalized for browsing. Peak and RMS in dBFS
  describe the decoded stereo signal before mixing. Use the meters to
  check actual channel output. Red marks a peak at or above full scale.
- Click the waveform to listen from that point. Drag in either direction
  to highlight a passage, then use **Play region**. With **Loop** enabled
  the passage repeats. **+ Layer** adds one pass on the selected bus.
  Click outside the selection to start there or choose **Clear** to use
  the whole clip for the next audition. Regions are temporary and never
  trim the asset or change a bank, patch or song.
- Choose **Zoom to region** to see a fresh waveform and peak and RMS
  readings for just that passage. Drag again to refine the selection.
  Positions stay relative to the original recording. For spans under
  10 ms the labels use mixer frames. **Full clip** restores the overview
  and keeps the refined selection. **Clear** also removes the selection.
  The [Kino clip reader](https://github.com/kino-player/kino-mixer#analyze-and-extract-clips)
  measures and copies the same range after resampling to the mixer rate.
  The first frame is included and the end frame belongs to the next range.
- Drag the source around the listener to compare stereo placement and
  distance falloff. Try changing the audible range and occlusion. These
  audition controls do not edit scene emitters. **Center source** resets
  the position.
- The first mixer in path order is the default. Open a different mixer
  to use it for subsequent auditions. With no mixer, clips go to master.
  If a bank or song names a missing bus, the transport reports the fallback.

## Edit a clip without changing the original

Choose **Waveform** on a pinned clip. **Edit copy** takes the whole clip,
or drag a range and choose **Edit selection** to take just that passage.
Zooming in helps isolate a transient. The selection may start anywhere in
a long recording but must fit in 30 minutes. Workshop decodes the copy on a
worker at 48 kHz. Changing the selection while it loads cancels the old job.

Clip copies and [recorded mixes](#record-a-mix) share one temporary take.
You can change the following settings in any order.

- **Trim silence** and **Normalize −1 dB** work on the original samples.
- **Reverse** changes playback direction and keeps left and right intact.
- **Fade in** and **Fade out** apply linear gain ramps after normalization
  and reversal. Choose **Off** or a duration from 5 ms to 5 seconds. Fades
  longer than the take span the take. Overlapping ramps multiply. A fade
  can lower the final peak below the normalization target.
- **Preview** plays exactly the samples that **Save WAV** will write.
  It bypasses the current rack, spatial controls and master fader. Stop or
  change a setting to end the preview. Press Preview again to hear the edit.

**Save WAV** creates and pins a new asset. **Discard** leaves the source
and its waveform selection available. Neither operation rewrites the original.
The palette and MCP expose `sound.edit_clip`, `sound.reverse_take`,
`sound.fade_in`, `sound.fade_out` and `sound.preview_take`. The fade commands
cycle through the same durations as the menus. Look under `audition.extract_job`
for pending work and `audition.recording` for the source asset, original frame
range and edit settings.

## Edit a take by ear

A **Take** waveform appears when a recording ends or a clip copy is ready.
The pinned clip keeps its own waveform and selection. The take shows the
selected stem in playback order, with a playhead during dry preview. The
bars summarize peaks and approximate the fade shape. **Original peak**
always describes the complete unedited recording.

- Click the take to listen from that point. Drag either way and choose
  **Play range** to hear just that part, including the fades as they sound
  in the whole edit. Switch stems to compare the same passage.
- Use **Frames…** for exact boundaries. Frame zero is the start of the
  current edit at 48 kHz. **In** is included and **Out** is excluded.
  For example, 0 to 4800 selects the first 100 ms. Choose **Set range**.
- **Clear** removes the selection. **Crop** keeps the selection across
  all stems and fits the waveform to it. Fades now start and end at the
  new edges. Normalization uses the loudest remaining peak in the set.
  A crop includes any current silence trim. Turn **Trim silence** on
  again to trim within the crop.
- **Undo edit** and **Redo edit** step through up to 100 take edits without
  affecting document history. The history ends on discard or successful
  import. **Save WAV** and **Save all WAVs** save the entire edit.
  [Save range WAV](#save-a-sum-or-range-as-a-copy) copies just the selection
  and leaves the edit intact.

The palette and MCP expose `sound.preview_take_selection`, `sound.crop_take`,
`sound.clear_take_selection`, `sound.undo_take` and `sound.redo_take`.
Under `audition.recording`, `selection` and the preview `position` use frames
relative to the current edit. The recording's `first` and `limit` describe
the retained interval in the original take, before reversal. `can_undo`
and `can_redo` report available history.

### Zoom a take

Drag across the waveform and choose **Zoom range** to fill the strip with
that passage. Drag again inside it to refine the selection. You can repeat
this down to individual frames. Switch stems or check their sum to compare
the same passage at the same scale.

**Earlier** and **Later** move the view by half its width, stopping at the
ends of the edit. The selection stays where you left it, even if you pan
past it. **Fit** shows the entire edit again. **Clear** removes the selection
and keeps the current zoom.

Zoom and pan leave playback, export bounds and undo history alone. Clicking
still plays from the clicked frame to the end of the edit. Use **Play range**
to stop at the selection's end. Reversing the take mirrors the view and
selection together. Cropping fits the new edit. Undo restores the previous
view and selection.

The palette and MCP expose `sound.zoom_take`, `sound.pan_take_left`,
`sound.pan_take_right` and `sound.fit_take`. The `audition.recording.view`
field is null at full width. Otherwise its `first` and exclusive `limit`
use the same edited frame coordinates as `selection`.

### Check a loop before exporting

Drag a range on the **Take** waveform or leave it clear to use the entire
edit. These previews play the selected stem dry and leave the pinned clip's
**Loop** setting alone.

- **Loop range** or **Loop take** repeats until you press **Stop** or change
  the edit, selection or stem. Listen for a click, a missing beat or a
  change of tone at the wrap point.
- **Hear join** skips straight to the last half second, plays through the
  wrap and stops after the first half second. Shorter ranges play twice.
  There is no extra fade or silence at the join.
- **Match end** keeps **In** fixed and looks up to 10 ms either side of
  **Out**, capped at a quarter of the range and bounded by the take. It
  compares the change between adjacent samples through the join on both
  channels of every stem. It favors the closest boundary on ties. The
  proposed selection can extend beyond the original highlight. Use
  **Undo edit** to restore your previous selection.

Matching can improve a click but can also change the beat length. For an
exact bar use **Frames…** and check the join by ear. **Crop** commits the
selection to the edit. Listen again after cropping because the fades and
normalization follow the new bounds. **Save WAV** exports one pass through
the edit. Enable looping on the sound that plays it in the game.

The palette and MCP expose `sound.loop_take`, `sound.preview_join` and
`sound.match_loop`. Under `audition.recording`, `preview_kind` is `once`,
`loop`, `join` or null when idle. The playhead wraps in edited frame
coordinates.

### Crossfade a loop

Use **Hear join** to check for a click or a sudden change of tone. A
crossfade mixes the two sides of the join progressively. Choose the
method according to whether the loop must stay in time.

- **Crossfade…** keeps the exact length of a highlighted passage. Leave
  some audio before or after it in the take. If there is enough audio
  before **In**, Workshop blends that lead-in into the end of the loop.
  Otherwise it blends the audio following **Out** into the start. Check
  those sounds first, since a nearby transient can become part of the loop.
  A clip copy only contains the audio you extracted.
- **Overlap ends…** works with the selection cleared. It uses the beginning
  of the take as the lead-in, shortening the loop by the overlap. This can
  work well for an ambient bed without a strict tempo.

Enter the blend in stereo frames at 48 kHz. For example, 480 frames is
10 ms. The field shows the available range. The maximum is half a second,
half the passage or the available audio on one side, whichever is shortest.
The action appears when at least two blend frames are available.

**Apply** crops and crossfades every stem together, replacing any fade-in
and fade-out. A stripe on the waveform marks the blended edge. Check
**Loop take** and **Hear join** before saving. The WAV contains the same
blend as the preview. Normalization uses the peaks after blending, and
**Reverse** moves the blend to the opposite edge. A new crop or silence
trim removes the blend. **Undo edit** restores the previous settings and
selection, so you can try a different length.

The palette and MCP commands `sound.crossfade_loop` (selection) and
`sound.overlap_loop` (whole take) apply 10 ms or the longest available
shorter blend. In `audition.recording`, `crossfade` reports `frames` and
the playback `edge` (`start` or `end`), or null when there is no blend.

## Record a mix

Choose **Record mix** during an audition or arm it before pressing **Play**.
It captures the stereo master, including layers, fader moves and effects.
Only the audition goes into the take. The microphone and other applications
are never recorded.

**End take** finishes the recording while playback continues. **Stop**
finishes both, or cancels an empty recording. The take also ends when the
device closes after the last effect tail or at 30 minutes. Save or discard
the take before starting another. To play back a saved take longer than
60 seconds, use streaming playback. **+ PCM** still has the runtime's
short-clip limit.

Workshop stores completed blocks in a private temporary file per track and
keeps a waveform index in memory. Budget about 22 MiB per minute per stereo
track on the temporary volume and the same again in the project for the
exported WAV. Importing successfully, discarding the take or closing the
editor removes the temporary audio. Save takes you want to keep before
closing.

### Monitor a live recording

A background writer handles all armed tracks together. Each track adds
1 MiB to a shared write buffer, about 2.7 seconds at 48 kHz. **End take**
lets playback continue while the last writes finish. Editing becomes
available once **Finishing recording…** clears.

- **Write buffer** appears at half capacity. If it keeps rising, end the
  take or reduce other disk activity. If the writer falls too far behind
  or a write fails, recording stops for the whole set. The editor keeps
  the common range, including buffered samples, for preview and export.
  Save to a volume with sufficient free space before closing.
- **Playback underrun** counts stereo frames the output device could not
  play during recording. This measures a gap in monitoring. Use **Preview**
  to check the recorded samples before deciding whether to redo the take.

### Edit and save a recording

- **Trim silence** removes quiet edges below about −72 dBFS, leaving up to
  10 ms on each side. A completely silent take keeps its duration.
- **Normalize −1 dB** scales both channels together to preserve the stereo
  balance. The displayed peak is the original peak. Both options start off
  and can be toggled without changing the captured samples.
- Save pending project edits, enter a unique name using letters, digits,
  underscores or hyphens, and choose **Save WAV**. Workshop writes a 32-bit
  float WAV under `audio/<name>.wav` in the asset root, imports it as
  `sound.<name>` and pins the clip. Existing files are never replaced.
  If saving fails, the take stays available for another attempt.

The palette and MCP expose `sound.record_mix`, `sound.end_take`,
`sound.trim_take`, `sound.normalize_take`, `sound.save_take` and
`sound.discard_take`. The Sound mode snapshot reports the frame count,
peak, export range and job state under `audition.recording`. Check
`max_frames` for the capture limit and `storage_error` for any write failure.
For live takes, `pending_pages`, `peak_pending_pages` and `capacity_pages`
describe the shared write buffer in 64 KiB pages. Wait for both `active`
and `finishing` to be false before editing. `underrun_frames` is relative
to the start of monitoring and is null without device readings.

### Match take loudness

Choose **Measure** on a finished take or clip copy to check what **Save WAV**
will write. The background job scans the full edited output of every track,
including fades, reversal and loop crossfades. Selecting a range does not
shorten the scan. **Crop** first to measure just that passage. You can cancel
a scan without changing the audio.

**Integrated** gives the gated loudness of the selected track. Click
**Sample peak** to locate the strongest stored sample before the output
clamp, or **True peak** to locate the estimated maximum of the exported
waveform, including peaks between samples. Either button selects up to
50 ms on each side of the peak. Use **Play range** to hear it.
Silence has no peak to select. Matching requires at least one 400 ms block
above the loudness gate. If any track would clip during export, choose
**Normalize −1 dB** and measure again. This cannot repair distortion
already present in the recording.

Set **Target** between −70 and 0 LUFS (default −16), then choose **Match
loudness**. For stems, select the reference with the arrows and choose
**Match all to this stem**. Every track receives the same gain change to
preserve the mix. The highest estimated true peak on *any* track limits
the change to keep each export at or below −1 dBTP. A loud sibling can
therefore keep the reference below target. Check the automatic rescan for
the achieved level. This ceiling applies when matching, and leaves the
dynamics intact. **Normalize −1 dB** alone still uses sample peaks. Use [Check sum](#check-stems-together)
to protect a specific combination too.

Matching replaces peak normalization. **Reset gain** returns to unity.
Changes to boundaries, fades, direction or normalization clear the match.
**Undo edit** restores prior gain settings. Measure again after undo or redo.

The palette and MCP expose `sound.measure_take`, `sound.cancel_measurement`,
`sound.select_take_peak`, `sound.select_true_peak`,
`sound.match_loudness` (last applied target) and
`sound.reset_take_gain`. Under `audition.recording`, `analysis_job` identifies
the running scan. The `analysis` array follows stem order and includes each
track's loudness readings, zero-based `peak_frame` before output clamping,
`true_peak_frame` on the exported signal and `clipped_frames` counting a stereo frame once if either channel exceeded
full scale. `gain_db` is null without a match. `target_lufs` records the
current target.

### Record a single bus

To save a stereo stem while listening to the whole mix, select a bus other
than master in **Channels**. Choose a recording point in the inspector.

- **Record post-fader** follows the strip's level, including automation
  and muting. Use this to capture a performance of the fader.
- **Record pre-fader** ignores that strip's fader, even when it's muted.
  Use this to keep the processing and decide the level later.

Both include incoming audio, inserts and sidechain ducking on that strip.
A return routed elsewhere and effects on the parent or master stay out of
the stem. Recording leaves monitoring and routing unchanged. Selecting
another strip keeps the original recording point. Check the bus name and
recording point in the transport.

Arm before playing or start during playback. **End take** keeps the mix
playing. To capture more than one strip, use [Arm](#record-several-stems-together).
The same 30-minute limit, edit controls and **Save WAV** apply. If the peak exceeds 0 dBFS, choose
**Normalize −1 dB** to avoid clipping during preview and export. A mixer
rebuild finishes a take that already has audio. An empty armed take follows
its bus through a rebuild, but removing the bus or switching to a different
mixer cancels it.

Use `sound.record_bus` or `sound.record_bus_pre` in the palette or MCP
with a non-master strip selected. Read `bus` and `pre_fader` under
`audition.recording`. For single takes, a null bus indicates a master recording or a clip copy.

### Record several stems together

Use **Arm** on the channel strips you want to record. Each bus starts
**Post**. Switch to **Pre** to keep that bus's fader out of the recording.
Arm master as well if you want a reference of the final output. The master
includes the other strips, so leave it out when summing stems back together.

**Record armed** starts all armed strips on the same frame. You can start
during playback or before playing. **End take** finishes the set and keeps
playback running. Use the arrows to choose a stem and **Preview stem** to
hear it in isolation. The same edits apply to every stem.

- **Trim silence** keeps everything from the first audible event on any
  strip to the last on any strip, with the usual 10 ms margins. Late
  entrances and silent tracks stay aligned.
- **Normalize −1 dB** uses the loudest peak across the set to preserve
  the relative levels. Reverse and fades use the same boundaries throughout.

Enter a file prefix and choose **Save all WAVs**. Each asset includes its
number in arm order and its strip name, for example `audio/intro_2_music.wav`.
The files import together and the selected stem becomes the pinned clip.
If a name is taken, choose another prefix. If the project rejects an import
after the WAVs are written, the files and temporary take remain available.
Use a new prefix to export again. **Discard** drops the whole take.
The strips stay armed for the next performance. **Disarm all** restores
**Record mix**. Switching mixers clears the arm choices.

One take can include up to eight stereo tracks including master, for up
to 30 minutes. A full-length eight-track recording needs about 5.15 GiB
of temporary space. If a mixer rebuild removes a source before playback begins,
recording is cancelled. Already captured audio remains available to save.

Palette and MCP commands include `sound.arm_bus`, `sound.arm_bus_pre`,
`sound.clear_arms`, `sound.record_stems` and `sound.next_stem`. Use the
usual take commands for preview, editing and export. The mode state maps
names to pre-fader flags in `audition.armed_buses`. For a multitrack take,
`audition.recording.stems` lists levels, frame counts and destinations in
arm order. `selected_stem` is a zero-based index.

### Check stems together

Choose **Check sum** to find out how the exported WAVs sound when played
together at unity gain. The number on the button counts the included
buses. You need at least two buses besides master. The recorded master
stays out of the sum because it already contains the routed mix.

- Use **Exclude from sum** on a parent bus if you have also recorded
  its children and want to avoid counting them twice. **Include in sum**
  adds it back. Leave at least two contributors. These choices affect
  monitoring only. **Save all WAVs** still writes every armed track.
- **Preview sum** plays the edited stems together, bypassing the mixer.
  The waveform, peak buttons, range playback and loop previews follow the
  sum. A pre-fader recording contributes its pre-fader level. Master effects,
  sends and routing are not reapplied.
- Measurement adds the WAV samples before the preview clamps the result.
  A warning counts stereo frames above full scale. Even without that
  warning, check **True peak** for overload between samples.
- **Match all to sum** uses the combined loudness as the target reference.
  The same gain applies to every file, including the master and excluded
  tracks. Both the chosen sum and every individual file constrain the
  gain to the −1 dBTP ceiling. The editor measures the result again.

**Back to stem** returns to individual listening. Editing the recording,
undoing or redoing invalidates the combined waveform. Run **Check sum**
again after those changes. Checking the sum creates no files. Choose
[Save sum WAV](#save-a-sum-or-range-as-a-copy) to keep a copy.

Use `sound.toggle_sum_stem` for the selected bus and `sound.stem_sum`
to enter or leave the combined view through the palette or MCP. Under
`audition.recording`, `sum_indices` lists zero-based contributors and
`stem_sum` contains the active combined readings, including `over_frames`.
Wait for `analysis_job` to clear before using `sound.preview_take` or
`sound.match_loudness`.

### Save a sum or range as a copy

Use **Save sum WAV** in **Check sum** to turn the included buses into one
stereo clip. This writes the entire edited sum, even with a selection.
For example, the prefix `harbor` produces `audio/harbor_sum.wav`. The
recorded master and excluded buses stay out of the copy.

**Save range WAV** writes just the highlighted passage from the waveform
you are listening to. Use it on a single take, a selected stem or a sum.
It preserves the existing fades, gain, loop crossfade and playback direction
at those frames. The file name includes the first frame and the exclusive
end frame in the current edit. For example, `harbor_2_music_2400-7200.wav`
contains 4,800 frames from the second recorded strip. The same range in
the combined view gives `harbor_sum_2400-7200.wav`.

- When a sum would clip, **Fit peaks · −1 dBTP** reduces gain on all
  tracks together, then measures again. This works even on a short impact
  with no integrated LUFS reading. If an individual track clips, choose
  **Normalize −1 dB** first, then **Check sum**. Undo restores the previous
  gain. The full sum save button appears when the samples fit.
- A clean range can still be saved if another part of the sum clips.
  An overloaded range fails without publishing a file. Check the true peak
  separately when cutting a passage, since the new edges can change it.
- Save project edits first. Each copy becomes a pinned project sound while
  the take, selection and undo history remain available. Change the file
  prefix to keep multiple versions. Existing files are never replaced.
  **Save all WAVs** still exports the individual tracks and closes the take.

The palette and MCP commands are `sound.save_sum`, `sound.save_take_range`
and `sound.fit_sum_peaks`. During export, `audition.recording.job` identifies
the cancellable write and `importing` gives the pending asset ID. Both
fields clear when the import finishes.

## Place a loop in a 3D scene

With spatial components registered, pin a short clip in Sound and choose
**Place 3D loop**. Workshop creates a node at the scene root, selects it and
frames its audible range. To place the source at a specific point instead,
drag a sound from Assets onto the 3D viewport. Drop it on a hierarchy row
to parent it to a moving object. Move the node with the usual transform tools.

- Select a waveform marker with scene guides visible. Drag a dot on the
  range boundary, or enter **Range** in the inspector. Press **F** to frame
  the range. The scene camera stops at 120 world units, so for very large
  ranges the handles can remain offscreen. A drag is one undo step. The
  distance is in world units even when the parent is scaled.
- Adjust gain and occlusion. Assign a saved **Distance profile** to change
  the attenuation curve. The inner ring shows the full-gain distance.
- Add **Audio Listener 3D** to the player or camera. Its local positive X
  axis defines the right speaker. With no listener the loop is silent.
  In a running game, moving outside the range releases the loop. Returning
  starts it again. This uses a decoded clip, so use short looping assets.

The command palette and MCP expose `sound.place_loop`. Scene edits use the
standard `garnet.audio_loop3d` fields `sound`, `range`, `gain`, `occlusion`
and optional `falloff`. The marker component is `garnet.audio_listener3d`.

### Audition scene loops

Open **Sound → Scene Loops** in a project with spatial components registered.
Choose **Play scene** to hear the enabled **Audio Loop 3D** sources in the
open scene through the selected mixer. The gold rings show the selected
emitter’s range. Select another emitter in the inspector or use **Next**.
**Solo** isolates the selection. **Show in Scenes** takes you to its node
for editing.

Green markers represent the authored listeners. Click a surface to try a
temporary listener, or click empty space to place it on the camera-facing
plane through the selected source. Drag to move, right-drag to orbit and
scroll to zoom. **At emitter** puts the listener at the selected source.
The temporary listener hears world +X on the right. **Restore** returns to
the authored positions and orientations. With no listener, start with
**At emitter**. None of these gestures edits the scene.

Playback uses each loop’s world position, distance profile, gain and authored
occlusion. The inspector shows the level and pan before filtering and bus
processing. Loops feed the ambience bus, falling back to master. The mixer’s
acoustic zones follow the listeners. Leaving range releases a voice and
returning starts it again. Playback stays armed through silence until you
stop, leave the view or remove the last source. This previews authored loops.
It does not run gameplay, trigger one-shot cues or infer occlusion from walls.

The palette and MCP expose `sound.scene_loops`, `sound.play`, `sound.stop`,
`sound.next`, `sound.scene_solo`, `sound.show_emitter`, `sound.scene_center` and
`sound.scene_listeners`. Sound state under `audition.scene` reports emitters,
selection, solo, active listeners and zone weights. An agent selection
attachment links to the selected scene node.

### Enable spatial components

Add `garnet-audio-scene` to the project. Require the adapter before the
editor host and use the same component registrations in the game and editor.

```crystal
require "garnet-scene-data/spatial_audio"

registry = Garnet::SceneData::Registry.new
Garnet::SceneData::Transform3D.register(registry)
Garnet::SceneData::SpatialAudio.register(registry)
```

Skip the transform registration if the project already uses
`Standard3D.register`. Workshop supplies the asset database. For a
packaged game pass two resolver procs to `SpatialAudio.register` after
the registry, one returning `Garnet::Audio::Sound` and the other returning
`Garnet::Audio::Falloff` for a string asset ID. Install
`world.add_plugin(Garnet::Audio::Scene::Plugin.new(three_dimensional: true))`
in the game. The scene overlay itself never opens an audio device.

## Shape distance falloff

Choose **+ Distance profile**, pin a clip, enable **Loop** and press **Play**.
Drag across **Gain by distance** to move the source along the center line
without changing pan. The left edge is the listener. The right edge is the
audible range. The orange marker follows the source as you move it on the
graph or the listener pad. Gain here is distance attenuation before occlusion
and mixing.

**Inner radius %** sets how much of the range plays at full gain. At 25%
and a range of 20 units, attenuation begins at 5 units. **Squared** uses the
default shape. **Linear** and **Smooth** reach half gain halfway through the
fade. **Carry** holds the level longer and **Drop fast** emphasizes nearby
sources. Adjust the near and far Bézier handles, then reduce **Influence** to
blend toward the squared curve. Edits and undo update the active voice.
The file stores the inner fraction and shape. Range, position, occlusion
and the pinned clip stay in the preview.

Load the saved file with `Garnet::Audio::Falloff.from_json(File.read(path))`
and pass the result as `falloff:` to `Output#play_at` or `SpatialMixer#play`.
Use the same profile on subsequent direct mixer placements.

## Audition acoustic zones

In a mixer, capture two snapshots under **Channels**. For a cave entrance,
save a dry outdoor mix and a second mix with more signal sent to a reverb
return. Capture just the relevant strip if music and dialogue should stay
independent. Open **Zones** and pick the outdoor snapshot.

- Drag the green listener to the entrance. Enter a name and add a sphere
  or box there. Pick the indoor snapshot in the inspector. Use **Move center
  to listener** to reposition a zone. **Listen at center** moves the listener
  without editing the zone.
- Edit the center in world coordinates. A box uses half sizes along X, Y
  and Z. The XY and XZ views project the shapes onto those planes. They
  preserve the listener's third coordinate. Check the coordinate readout
  and snapshot percentages to see which regions actually affect the mix.
- **Fade** is the distance from the outer edge to full strength, in world
  units. Set it to zero for a hard boundary. **Transition** smooths mix
  changes over time, including teleports. A higher priority zone takes
  its share before lower priorities. Equal priorities share their weight.
- Choose the bus under **Play through**, pin a clip and loop it. Drag the
  listener to hear the transition. The source stays centered and clear
  while testing the room. Leaving Zones restores its previous placement
  and occlusion. The listener position is temporary.

### Edit zones in 3D

In **Sound → Zones**, choose **Edit in 3D** to see the open scene behind
the mixer's zones. Right-drag to orbit, scroll to zoom and choose **Frame**
to fit the selected zone. **Next** frames the next zone. The scene camera
and entity selection stay where you left them.

- **Shape** moves the gold center parallel to the screen. Orbit to move
  along a different plane. Drag a red, green or blue handle to resize a
  box along X, Y or Z. Any of the handles adjusts a sphere's radius.
  The shape cannot shrink past its fade.
- **Fade** adjusts the distance between the outer boundary and full
  strength. Drag inward to widen the band, or outward to narrow it.
  Use the inspector for exact dimensions. Releasing a handle applies
  one mixer edit. Undo and Redo work on that mixer.
- **Listener** lets you click a mesh to hear the mix at its surface.
  Clicking empty space places the listener at the selected center's
  depth. Drag the green point to move parallel to the screen. The mix
  percentages update as you move. This leaves the saved listener alone.
  To position a zone on a surface, click there and choose **Move center
  to listener** in the inspector.

Choose **‹ Zones** to return to the XY or XZ map. The palette and MCP
command `sound.zone_3d` toggles the 3D editor. The Sound state reports
`audition.acoustics.editing_3d`.

Choose **View in Scenes** to frame the selected zone in the 3D viewport.
The mixer’s spheres and boxes appear in world coordinates. The selected
zone is gold with a second outline where its fade reaches full strength.
The overlay follows the open mixer, including unsaved edits. Use
`sound.view_zones` from Sound and `sound.toggle_zones` in Scenes. The
overlay is a guide and is hidden in 2D. From Scenes, choose **Edit acoustic
zones in Sound** (`sound.edit_zones`) to return to the 3D editor.

Save the mixer to persist its `acoustics` map. A game using
`Audio::Plugin.new(mixer_config: config)` and the audio scene plugin
updates the mix when scene listeners move. Without the scene plugin,
set `output.listeners` yourself. This controls the shared mix. It does
not simulate sound propagation through scene geometry.

Use `sound.zones` and `sound.zone_center` through the palette or MCP.
`set_acoustics` accepts the map as `value` with `outside`, `transition_ms`
and a `zones` object keyed by name. Each zone requires a snapshot, center
and either radius or half_size. `remove_acoustics` clears the map.
`audition.acoustics` reports the selection, listener and snapshot weights.
The selection attachment links back to the named zone.

## Mix and route

Enter an asset name and choose **+ Mixer** for a starting mix with music,
sound effects, ambience and dialogue. Each channel strip has a stereo
meter, peak readout, gain, mute and solo. Mute and solo are temporary.
Drag a fader, send level or continuous insert control to hear the
change while the clip plays. Releasing the slider commits one edit.

### Trim several faders together

On **Channels**, press **Trim** on each strip you want to adjust. Drag
**Trim (dB)** to hear the same relative change on those faders. Release
to commit one undoable edit, or press Escape during the drag to cancel.
For a precise adjustment, type a signed change in **Exact dB** and press
**Apply**. The slider returns to zero after each edit. **Clear** drops the
selection and leaves the edits in place.

The trim starts from authored gains. Muted strips stay muted during the
preview and silent faders stay at zero. **Max boost** shows how far you
can raise the loudest selected fader before it reaches unity. The slider
covers up to 12 dB in either direction. Exact changes can reach ±96 dB
within the available headroom. Check the master meter for clipping when
signals sum. Selecting both a child and its parent applies the change
twice along that path. For one shared control, [group the buses](#group-and-reroute-buses).

By default, recalling a snapshot can restore an earlier level. Turn on
**Include snapshots** before trimming to adjust the same faders wherever
they were captured. Those saved gains also constrain the boost. Sparse
snapshots keep their scope. Sends, inserts and transition curves stay intact.

Use `sound.toggle_trim_bus` on the selected strip and `sound.clear_trim`
to clear the selection. In MCP, `audition.trim` reports the selected buses,
authored gains, maximum boost and affected snapshots. Pass explicit names
to `apply_document_operations` to trim without changing the selection.

```json
[{"op":"trim_buses","buses":["music","ambience"],"db":-3,"snapshots":true}]
```

### Solo a signal path

Choose **Solo** on an effects return to hear just the signal coming through
that bus. For example, solo a reverb return to check its decay. The source
still feeds the reverb, but its direct output and unrelated voices on
master drop out. Existing tails on shared effects can still ring out.

- Choose **+ Solo** on another strip to include both paths. Click a lit
  **Solo** to remove that strip. **Only** switches to a single strip.
  **Clear solos** restores the full mix, keeping mute choices intact.
- **Feeds solo** identifies a source. **Return** carries soloed sound
  downstream. **Through** connects two selections. **Excluded** silences
  a bus, including its sidechain signal. These labels describe connections
  regardless of level. Soloing master includes every path.
- Voices keep their place and automation continues. Recordings and meters
  follow the signal on each bus. A source meter can still move while its
  direct route to master is blocked. Switching mixers clears the selection.

Use `sound.solo` to isolate the selected strip or release a sole selection,
`sound.toggle_solo` to add or remove it and `sound.clear_solos` to clear all.
In MCP, call `set_sound_solos` with the open mixer’s `document` and a list
of unique `buses`. An empty list clears all solos. In `get_mode_context`,
`audition.solos` lists the selection and `audition.solo_paths` reports
`open`, `solo`, `source`, `return`, `through` or `excluded` for each bus.
`audition.solo` reports the first selected bus or null.

### Reuse an insert chain

Choose a bus, then open **Presets** next to **Insert chain**. Enter a
name and choose **Save chain**. A preset keeps the ordered effects,
their authored parameters and bypass switches. Parentheses mark
bypassed inserts. Faders, sends, live snapshot previews and automation
stay with the bus.

Select a destination bus. **Append** adds a preset after its current
effects. **Prepend** adds it before them. Both preserve existing snapshot
targets and curves. Each insertion is a single undoable edit. **Update**
replaces the named preset with the selected bus's current chain. Updating
or deleting a preset leaves previously inserted copies alone. Save the
mixer to keep its preset library with the project.

To transfer settings between mixer files, choose **Copy** on one insert
or **Copy all** on the bus. Open another mixer, select a bus and choose
**Paste** or **Paste first**. This clipboard belongs to the Sound session.
**Clear copy** discards it. Adding effects can stop playback when the
mixer rebuilds.

The command palette and MCP expose `sound.rack_presets`,
`sound.copy_chain` and `sound.paste_chain`. The paste command appends.
For automation, read `rack_presets` from the mixer document and submit
document operations. For example, to save the music chain and put it
before the effects on ambience, use

```json
[
  {"op":"capture_rack_preset","bus":"music","name":"Underwater"},
  {"op":"apply_rack_preset","name":"Underwater","bus":"ambience","index":0}
]
```

Omit `index` to append. `insert_effects` takes an `effects` array instead
of a preset name and supports the same destination and index. Use
`update_rack_preset` with `bus` and `name` to overwrite a preset or
`remove_rack_preset` with `name` to delete it.

### Shape a filter by ear

Select a bus and add **EQ** or **Biquad** in its insert chain. The green
line shows the gain of that insert across 20 Hz to 20 kHz, from −24 to
+24 dB. Equal horizontal distances represent equal frequency ratios.
This is the filter response, so you can edit in silence. Use the spectrum
analyzer to see which frequencies are present in the playing signal.

Drag an EQ dot horizontally to tune a band and vertically to boost or
cut it. The dots show individual settings. The line includes all three
bands, so overlapping bands and shelves can move it away from a dot.
Use the Q sliders for bandwidth or resonance. For a single Biquad,
peaking and shelf modes have both axes. Pass and notch filters use a
horizontal cutoff handle on the zero line. **Bypass** flattens the
response and keeps your settings.

While a clip plays, drag to audition the change. Release to commit both
axes together, or move focus out of the window to cancel. Undo restores
the previous settings. The graph also follows live snapshot previews.

### Monitor compression and limiting

Choose a bus and add a **Compressor** or **Limiter**. Both also have
lookahead variants. The graph reads input level from left to right and
output level from bottom to top, in dBFS. The gray diagonal shows equal
input and output. The green curve predicts the settled output, including
makeup gain. A flatter slope above the threshold means stronger compression.
Increasing the knee on a lookahead insert rounds the bend.

Drag across the graph to move the compressor threshold or limiter ceiling.
The vertical line follows the value you hear. Release to commit one edit.
The regular slider and snapshot previews drive the same graph.

Play a clip and compare the three meters below the curve.

- **In** and **Out** show the loudest sample on either channel before and
  after this insert. Red marks a peak above 0 dBFS.
- **Cut** shows the greatest gain reduction before makeup. The bar fills
  from the right up to 24 dB. The numeric value continues beyond that.

Each reading covers the latest rendered block. Its peaks can occur at
different times, especially with lookahead. Attack and release affect
transients. A finite-ratio limiter can exceed its nominal ceiling. Check
**Out** and the final bus meters when setting headroom.

In MCP, read `audition.meters.<bus>.dynamics` in the Sound mode state.
Each entry identifies its zero-based rack `index`, `type` and `bypassed`
state. The fields `input_peak` and `output_peak` are linear amplitudes,
and `reduction_db` is positive attenuation. Readings clear on stop and
during dry recording playback.

### Save and compare mixes

Use the name field below the strips to create a bus or snapshot.
**Capture mix** stores the whole mix. Choose a strip and use its capture
button (for example, **Capture music**) to control that strip independently
of dialogue and the other buses. The snapshot includes gain, outgoing send
levels and supported insert settings. **Update** keeps that scope.
**Preview** lets you listen without editing the document. **Recall** writes
those values to the mixer as one undoable edit.

### Manage saved snapshots

On **Channels** or **Automation**, open **Edit & curves** beside a snapshot.
To try another mix while keeping the original, enter a **Snapshot name**
and choose **Duplicate**. Leave the field blank for an automatic name such
as `Dry copy`. The copy starts with the saved controls, scope and curves,
even when the current faders differ. Existing automation stays on the original.

**Rename** keeps the snapshot in place and updates every parameter endpoint,
zone and outside mix that uses it in this mixer. **Uses** shows those
references. Check your game code and other files separately for names
stored outside the mixer.

To retire a snapshot, select a destination under **Replace uses with**.
Review the source and destination, then choose **Replace and remove**.
The destination keeps its own settings. One undo restores the old snapshot
and all its references. **Cancel** leaves the mixer untouched. The editor
excludes choices that would make both ends of a parameter identical.
Unreferenced snapshots have a direct **Remove** button.

The palette command `sound.duplicate_snapshot` copies the open snapshot.
MCP reports references as paths in `audition.snapshot_editor.uses`, such
as `["parameters","rain","from"]` and `["acoustics","zones","Hall","snapshot"]`.
Use mixer document operations to manage names. For example, these edits
create a variation, rename it, then redirect the original's uses to it.

```json
[
  {"op":"duplicate_snapshot","name":"Dry","to":"Variation"},
  {"op":"rename_snapshot","name":"Variation","to":"Clear"},
  {"op":"remove_snapshot","name":"Dry","replacement":"Clear"}
]
```

### Edit a snapshot without recalling it

On **Channels**, choose **Edit & curves** beside a snapshot. Pick a strip
and a gain, send or insert setting. **Hear base** and **Hear saved** switch
just that control while the rest of the audition continues. **Reset audition**
restores the full base mix.

Drag **Saved** to listen and release to store the value in the snapshot.
Escape cancels the drag. For a precise change, enter an **Exact value**
and press **Set**. **Use base** copies the authored value into the snapshot.
Each edit is undoable and ends the preview. The base mixer stays unchanged.

**Exclude** removes the control and its curve. A plus marks a control the
snapshot leaves alone. Select it and choose **Include base value** to add
it. After the first inclusion or exclusion, **Update** refreshes only the
controls still included, even across multiple strips. Changing a value
alone keeps the original scope and any transition curve.

Use `sound.next_snapshot` to cycle through snapshots from the palette.
`audition.snapshot_editor` in MCP reports the active name, control, base
value, saved value and curve. A null saved value means the control is
excluded. Use `set_snapshot_value` with a number to add or edit a control,
or pass null to exclude it. For example, on a snapshot named Dive, this
batch lowers music and leaves dialogue under separate control.

```json
[
  {"op":"set_snapshot_value","name":"Dive","control":{"kind":"gain","bus":"music"},"value":0.25},
  {"op":"set_snapshot_value","name":"Dive","control":{"kind":"gain","bus":"dialogue"},"value":null}
]
```

### Shape snapshot transitions

Choose **Edit & curves** and select a captured control. A dot marks each
timing override. **Early** moves most of the way at the start of the fade,
**Late** saves most of the change for the end and **Smooth** softens
both ends. **Linear** forces a steady rate. **Inherit** removes the
override and follows the transition easing again.

Drag either handle vertically or use its slider. The handles shape a
cubic Bézier curve at one third and two thirds of the transition. The
graph shows progress against time for a linear transition. **Influence**
blends the custom shape with the underlying easing. Each drag commits
one undoable edit on release. **Update** keeps curves on surviving
controls. Use **Reset audition**, then **Preview** to hear the change.
When blending snapshots, their weights also mix the curves. An instant
recall still reaches every destination immediately.

Snapshots follow inserts through rack reordering, even when adjacent
effects have the same type. Removing a send or insert removes its stored
values. Remove single-strip snapshots before deleting their strip.

### Group and reroute buses

Select a strip and use **Output** to send its mix to master or another
bus, including one you just created. The editor places parents before
their children automatically. Output and new send choices exclude routes
that would create feedback through outputs, sends or sidechains.

For a single fader over several strips, select one and choose **Group buses…**
or run `sound.group_buses`. Enter a name and select any other strips with
the same output. **Create group** selects a new unity-gain bus feeding that
output. The selected strips now feed the group. Undo restores the previous
routing in one step. To move a strip out, select it and change its output.

Parallel sends keep their original destinations, so they can bypass the
group fader. Choosing an existing send destination as the output feeds it
twice. Remove the send first if you only want the main signal. A **Pre**
send continues when you lower the source fader. **Mute** silences the send too.

Add inserts, bypass them, change parameters
or move an insert up in the chain. HRTF angles use radians.
Changing topology or a fixed setting can rebuild the graph and stop
playback. Press **Play** again to hear it. Delay length, lookahead time,
impulse construction, smoothing time, waveshaper drive, bit depth, bypass
and discrete choices stay on the insert. For a delay throw, automate the
send level or wet mix to preserve the repeats.

### Inspect a stereo mix

Click **Analyze** in the transport before or during playback. It starts on
the selected mixer strip, or master in other views. Use the arrows beside
the bus name to move the analyzer without rerouting playback. Each bus
starts with a fresh display. Click **Pre-fader** to switch to **Post-fader**
and click again to switch back. The stage applies to the spectrum, RMS,
correlation and loudness. Changing stages starts a new measurement.

- **Pre-fader** reads the signal after the authored inserts and before
  ducking and the fader. A muted bus can still show activity here.
- **Post-fader** includes ducking, mute and gain before the bus feeds its
  parent. On master this is before final output clipping. Dry take previews
  bypass the audition mixer and do not feed this analyzer.

- Green bars show the left channel and orange bars show the right. Each bar
  shows the strongest frequency bin in its band. Click or drag across the
  plot for the frequency range and the two levels. Click the left margin
  to return to the strongest frequencies and overall RMS levels.
- Correlation near +1 means the channels move together. Negative readings
  warn that some content may cancel in mono. A dash means one or both
  channels are silent.
- **Freeze** holds the display while audio continues. **Resume** reads the
  most recent audio. The small marks retain the highest measured level
  per band. **Clear peaks** resets them and restores the summary. Stop
  keeps the last reading. Close **Analyze** or leave Sound to remove the
  analyzer. It adds nothing to the saved mixer.

The analyzer reads the most recent 4,096 stereo frames at 48 kHz (about
85 ms). It removes the mean from each channel for the Blackman-windowed
FFT. The 60 bands span 20 Hz to 20 kHz and flatten to one bin in the bass.
A full-scale sine centered on a bin reads 0 dBFS with a full window.
Levels bottom out at −96 dBFS. Short captures are zero-padded. Peaks
cover the windows inspected and can miss transients between updates.

The palette and MCP expose `sound.analyzer`, `sound.analyzer_next`,
`sound.analyzer_stage`, `sound.analyzer_freeze` and `sound.analyzer_clear`. Read
`audition.analyzer` for the bus, band edges in Hz, both channels’ levels,
peak holds, dominant frequencies, RMS and correlation.

### Compare loudness

Sound uses [Kino DSP](https://github.com/kino-player/kino-dsp) for its 48 kHz
stereo spectrum, loudness and true-peak readings. For offline comparisons,
feed the same stereo samples to `Kino::DSP::StereoAnalyzer` and call `finish`
after the last block. The editor supplies the selected bus and tap position.

Use **Analyze** on master in **Post-fader** mode to compare two mixes.
Choose **Reset loudness** just before the passage you want to measure.
Read **Integrated** at the end, then replay the same passage with the
other mix. Use the same stage for both passes.

- **Momentary** covers the last 400 ms. **Short-term** covers three
  seconds. Both report loudness in LUFS and update every 100 ms.
- **Integrated** uses overlapping 400 ms blocks and excludes very quiet
  material with an absolute and a relative gate. After 30 minutes, it
  rolls forward over the most recent 30 minutes.
- **Sample peak** tracks the highest absolute sample on either channel
  since reset, in dBFS. It can catch peaks between display updates.
- **True peak** estimates the highest level in dBTP, including peaks
  between samples. A positive value warns of possible overload during
  reconstruction even if no sample reaches full scale. The meter keeps
  the higher of the sample peak and the 4× oversampled estimate. At
  **Stop**, it includes the filter tail without extending the LUFS windows.
- A dash indicates an incomplete window, silence or a value at or below
  the display floor of −120. Integrated also needs audio above the gate.

**Freeze** holds the display while measurement continues. **Stop** keeps
the last reading until the next audition starts. **Reset loudness** clears
the loudness windows and both peak readings independently of **Clear peaks**,
which affects only the spectrum.

The palette and MCP expose `sound.loudness_reset`. Under `audition.analyzer`,
`stage` is `post_inserts_pre_fader` or `post_fader`. The `loudness` object
reports `frames` since reset, `rolling`, `momentary_lufs`, `short_term_lufs`,
`integrated_lufs`, `sample_peak_dbfs`, `true_peak_dbtp` and `true_peak_frame`
(the nearest zero-based frame since reset). Unavailable readings are null.

The stereo meter uses 48 kHz K-weighting, gating and the four-phase
interpolation filter from [ITU-R BS.1770-5, Annexes 1 and 2](https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.1770-5-202311-I%21%21PDF-E.pdf)
and the measurement windows in [EBU Tech 3341](https://tech.ebu.ch/docs/tech/tech3341.pdf).

### Hear and trace a sidechain

Select the bus to turn down, such as music. In **Duck when active**,
pick the bus to listen for, such as dialogue. Set the threshold and
reduction in dB, then the attack and release in milliseconds. Pick **Off**
to remove the detector. A sidechain controls the target without sending
the source audio into it. Muting the source also silences its detector.

For an A/B check, loop a music clip on the music bus, pin a dialogue clip,
select the dialogue bus, and press **+ Layer**. That adds one voice without
stopping the loop. **Routing** shows each output, pre/post send, sidechain,
stereo level and active gain reduction. Click either endpoint to inspect
it. The processing order accounts for both signal routes and detectors.

### Automate a mix

Capture two different mixes in **Channels**, then open **Automation**.
Give the parameter a name, choose the snapshots for zero and one, set
a transition duration and add it. Choose **Linear**, **Smooth**, **Ease in**
or **Ease out**. The graph shows how far the mix travels over time.
For example, **Ease in** covers one quarter of the change at half the
transition time. The preview slider sets the destination between snapshots.
Click either endpoint to hear the full transition.

To interpolate more than two snapshots, move their relative weight sliders.
A missing value uses the authored setting. A control absent from every
selected snapshot keeps its current automation. **Reset audition** restores
the authored mix without stopping playback. Editing the document also
ends a preview.

Give the game the saved asset via
`Garnet::Audio::Plugin.new(mixer_config: config)`. When your game state
changes, call `output.mix_parameter("danger", 0.75)` with the authored
name and a value from 0 to 1. Use `output.blend_snapshots` to drive
several weights. The game maps its effects channel to `effects` or `sfx`
and applies the same post-fader sidechains as the editor.

The palette and MCP support `sound.layer` and `sound.reset_mix`.
The mode snapshot exposes audition parameters, gain and the current
linear ducking multiplier. Read `audition.controls` for the current
`bus_gains`, `sends` and `inserts`. Document operations include
`capture_snapshot` (name and optional scope bus), `recall_snapshot` (name),
`set_parameter` (name, from, to and optional transition_ms and curve),
`remove_parameter`,
`set_duck` (bus, source and optional threshold_db, depth_db, attack_ms,
release_ms), and `remove_duck`. Removing a snapshot used by a parameter
requires removing or retargeting that parameter in the same transaction.

### Save a snapshot blend

In **Automation**, raise a weight under **Blend** to hear the result.
The percentage beside each slider shows its share of the total. A weight
of 0.25 for Dry and 0.5 for Hall gives one third Dry and two thirds Hall.
Use **Replay blend** to return to these settings after previewing another
snapshot. **Reset audition** clears the selection.

Enter a new **Blend name** and choose **Save blend**. This creates an
independent snapshot in one undoable edit. Save the mixer to use it in
the game. You can now recall it, use it as a game parameter endpoint or
assign it to a zone. Changing or removing the original snapshots leaves
the new one intact.

- The snapshot stores the target gains, sends, insert settings and blended
  transition curves. Saving during a fade captures its destination.
  Temporary mute and solo choices stay in the audition.
- A dash beside a weight means the snapshot is outside the blend. A slider
  returned to 0% still includes its controls, using their authored values
  when no other snapshot supplies them. Returning all weights to zero
  resets the preview.
- **Update** takes fresh values from the authored mix for the saved blend's
  existing controls. It leaves unrelated strips and newly added effects out.
  **Capture mix** still takes a separate snapshot of the entire authored mix.

The palette offers `sound.mix_automation` and `sound.preview_blend`.
In MCP, call `preview_sound_blend` with the open mixer’s `document` and
`weights` from zero to one. This opens Automation without starting playback.
Read `audition.blend` in `get_mode_context` for the weights, normalized
`shares` and `target`. To save, send a document operation with the observed
revision. The operation accepts any nonnegative relative weights with a
positive finite sum, so this example gives the same proportions.

```json
[{"op":"capture_blend","name":"Gallery","weights":{"Dry":1,"Hall":2}}]
```

## Vary repeated sounds

Create a **Variation bank**, select a clip and give a group a name.
**+ Group from selected clip** creates the first entry. Pin more clips
and use **+ Add selected clip**. Each entry has its own weight, gain,
pitch and listen button. **Trigger** runs the group's actual selection
policy, cooldown and voice limit. Compare a sequence with random or
weighted no-repeat. Group gain and pitch jitter vary repeated triggers.

### Control how often an entry repeats

Choose **Shuffle** under **Selection policy** to hear every entry once
before starting another cycle. Higher weights make entries more likely
to play early. Choose **Weighted no repeat** to let higher weights also
increase how often an entry plays. **Random** allows immediate repeats.

With Shuffle or Weighted no repeat, **More** and **Fewer** change **Avoid
last**. With four footsteps and **Avoid last 2**, two other entries must
play before the first can return, even across shuffle cycles. At **3** the
same four steps will repeat in the same order. Removing an entry narrows
the window automatically. The original preference returns when you add
enough entries again, unless you reset it.

**Timing & history** shows the entry number next to each clip. Two entries
can play the same recording with different gain or pitch. A skipped trigger
uses no entry. A new pattern audition starts with fresh history.

The palette includes `sound.select_shuffle`, `sound.select_weighted_no_repeat`,
`sound.select_random`, `sound.select_sequence` and `sound.select_switch`
(the last requires switch cases). To edit an existing group via MCP, send
an undoable operation through `apply_document_operations`.

```json
[{"op":"set_selection","name":"step","mode":"shuffle","avoid_last":2}]
```

Omit `avoid_last` to keep the saved value. The default is one.
`audition.pattern` exposes `selection_mode`, `avoid_last` and the effective
`repeat_window`. Each played trigger has a zero-based `entry_index`.
The inspector displays entry numbers starting at one.

### Decide what plays when a group is full

In the variation inspector, set **Max voices**. Under **When the group is
full**, choose how the next trigger competes with existing sounds.

- **Skip new** keeps the existing sounds. This is the default.
- **Stop oldest** gives the newest trigger a slot. Try it on footsteps
  when a turn or a change of surface should be heard immediately.
- **Stop quietest** replaces the voice with the lowest gain, including
  distance adjustments. This compares voice gains before bus processing.
  When gains match, the oldest voice yields.

Choose **Cut** to stop immediately, select a fade preset or enter a time
from 0 to 60000 milliseconds and choose **Set ms**. The old voice releases
its group slot immediately. Its fade still needs mixer capacity, so the
active voice count can briefly exceed the group limit. Cooldown and the
hard mixer limit can still prevent a trigger. Limits apply per group in a
single bank player. Separate game pattern calls use independent players.

To hear the difference, set **Max voices** to one, choose a long variation
and press **Trigger** twice. **Timing & history** reports which voice was
replaced or why the next trigger was skipped. The same rules apply to PCM
clips and streams. These settings edit the bank directly and support undo.

The palette commands are `sound.voice_reject`, `sound.voice_stop_oldest`
and `sound.voice_stop_quietest`. In MCP, `audition.pattern` reports
`max_voices`, `voice_policy` and `voice_release_ms`. Each trigger includes
the mixer-local `voice` and `replaced_voice` IDs when applicable. Use
`set_voice_policy` to change one group. Omitting `release_ms` keeps its
previous fade duration.

```json
[{"op":"set_voice_policy","name":"step","policy":"stop_oldest","release_ms":10}]
```

### Choose how variations load

Use **Bank audition** in the inspector to compare memory and streaming
behavior. The setting applies to this preview and resets when you open
another asset. Changing it stops playback and releases the bank cache.

- **Auto** checks the first eight distinct clips encountered across groups.
  It keeps clips up to one second long as decoded stereo PCM and streams
  longer clips and any additional entries. At 48 kHz the cache holds at
  most 3,072,000 bytes of sample data.
- **Stream all** reads even short variations from disk. Use this to test
  the streaming path with the same pitch, selection and timing controls.
  Each active stream has its own buffer and decoder. Opening a file for
  each trigger can add latency for frequently repeated sounds.

After triggering a group, look for **PCM** or **Stream** beside each
prepared clip. **After clip** measures streamed durations in a background
job before playback. **Stop** cancels the job. Later runs can reuse the
measurements until the asset catalog changes.

The palette and MCP commands are `sound.bank_auto` and `sound.bank_stream`.
Under `audition.pattern`, inspect `loading`, `preloaded`, `streams`,
`measurement_job` and `error`. In game code, pass separate clip and
stream lookups to `output.play_pattern(bank, clips, "step", streams: streams)`.
For **After clip**, prepare each stream with
`Garnet::Audio::MusicStream.measure(path, output.sample_rate)` before playback.

### Audition and save a pattern

**Run pattern** uses the selected group's saved settings. Groups without
a pattern start with eight attempts at 0.4-second intervals. **Trigger**
always plays a single variation. Open **Timing & history** to adjust the
next run. **Start delay** postpones the first attempt.

- **On interval** schedules from the previous attempt. This lets longer
  clips overlap and reveals voice limits. **After clip** adds the gap
  after the chosen clip's duration, accounting for pitch and sample rate.
  Set the gap to zero to play clips back to back.
- **Timing variation** randomizes the interval or gap around the set
  value. At 25%, a 0.4-second interval varies from 0.3 to 0.5 seconds.
  **Fixed seed** makes the sequence reproducible for comparing edits.
- A count of zero repeats until stopped. A skipped trigger counts as
  an attempt. The latest five events show either the chosen clip and
  its gain and pitch or a reason for skipping it. Times are relative to
  the start of the run on the mixer's sample clock.
- **Stop** keeps the results for inspection. Run again to start fresh.
  Changing the group, switch case or document stops the pattern.
  History belongs to the audition and stays out of the asset.

**Apply to group** writes the current settings to the selected group.
Save the bank to make the change available to the game. **Revert** discards
a timing preview. **Remove pattern** clears the group's saved timing.
Apply and remove support undo. Switching groups loads that group's own
settings. A game can call `output.play_pattern(bank, clips, "step")` to
play the authored timing and `output.stop(cue)` to end the run.

Use the palette commands `sound.apply_pattern` and `sound.reset_pattern`
to apply or revert a preview. MCP exposes the draft values alongside
`audition.pattern.saved` and `audition.pattern.running`. Use a document
operation to set timing directly, or `remove_pattern` with the group name
to remove it.

```json
[{"op":"set_pattern","name":"step","value":{"count":8,"delay":0.1,
  "interval":0.4,"jitter":0.25,"after_clip":false,"seed":1}}]
```

### Drive repetition from gameplay

Under **Timing & history**, enable **Gameplay intensity**. Set the
interval and gain and pitch multipliers at 0% and 100%. The curve shows
how far the sound has moved between those settings as intensity increases.
**Linear** changes at a constant rate. **Smooth** eases at both ends.
**Ease in** responds slowly at first, and **Ease out** responds quickly.

For footsteps, try a 0.4 s interval at 0% and 0.2 s at 100%. Choose
**Linear**, set attempts to zero and **Run pattern**. Drag **Live intensity**
to 50% and the interval becomes 0.3 s. The next step keeps the progress
already made through the interval. **After clip** changes only the gap.
Existing voices finish with their original pitch and gain. Editing
endpoints or changing curves stops the run so you can start a fresh one.

**Apply to group** stores the response settings. The slider position
is local to the audition. In gameplay, supply `intensity: 0.5` when calling
`output.play_pattern`, then call `output.pattern_intensity(cue, value)`
as a value between 0 and 1 changes. This works alongside switch choices.

The palette and MCP commands `sound.intensity_0`, `sound.intensity_50`
and `sound.intensity_100` audition the endpoints and midpoint. Inspect
`audition.pattern.effective` for spacing and multipliers before random
variation, and `next_frame` for the next scheduled mixer frame. A
`set_pattern` operation can include a `dynamics` object in its value.

```json
{"op":"set_pattern","name":"step","value":{"count":0,"interval":0.4,
 "dynamics":{"interval":0.2,"curve":"linear","gain_from":0.6,"gain_to":1,
             "pitch_from":0.95,"pitch_to":1.1}}}
```

### Select variations with gameplay parameters

For a switch, enter a game parameter such as `terrain` and a case value
such as `sand`, then assign the value to an entry. Repeat with another
value. Pick a case and trigger the group. A game supplies the same key
and value to its bank player. Unassign cases before removing entries to
avoid changing the meaning of stored indices.

## Set an audible clip limit

In the mixer, select **master** and choose an **Audible clips** preset.
Edit **Custom limit** for an exact positive count. **Off** restores the
default of mixing every admitted clip. Select an individual bus and increase
**Clip priority** to protect sounds such as dialogue. Higher numbers play
first. At equal priority the mixer prefers the higher estimated gain, then
the older voice. Changing the limit or priority keeps the audition running.

Use **+ PCM** to layer a full short clip on the selected bus while the
limit is enabled. Clear any region selection first. The palette and MCP
command is `sound.layer_pcm`. With a limit of one, lower the second bus’s
fader slightly and give it a higher priority. Layer a long sound on the
first bus and a short one on the second to hear the interruption and return.
**+ Layer** still streams from disk and accepts a selected region.

When the limit is full, a virtual clip keeps time silently. A looping bed can
resume in sync as soon as a short alert finishes. The master inspector shows
the virtual count. In a recorded game, check **Profiler → Audio → Virtual
clips** and inspect **Voices** to see which cues went virtual. This reduces
mixing work, while storage and the hard voice limit still apply. Streams and
procedural patches play independently.

Mixer documents support `set_clip_budget` with integer `value`,
`remove_clip_budget`, and `set_clip_priority` with `bus` and integer `value`.
The Sound audition state exposes `max_real_clips`, `virtual_clips` and
`virtual` on tracked voices.

## Compose adaptive music

Pin a clip before creating **Adaptive music**. The first stem starts
at full level in the default state. Add named stems from pinned clips,
then set their levels per state. New stems start silent until raised.
Duplicate a state to try a different mix and choose which state should
start in the game. Each stem loops at its own recorded length. Align
their first downbeats before import. Tempo sets the scheduling grid and
leaves the speed of the recordings unchanged.

Stems stream from disk, including recordings longer than a minute. When
a transition uses a **Loop** grid, the first audition measures the anchor
in the background so the transition lands on the exact loop frame after
resampling. **Stop** cancels preparation. Later auditions reuse the measured
length until the asset catalog changes. Other stems start without a scan.
The audition state exposes the background job as `music_job` and the names
of streamed stems as `music.streamed_stems`.

**Play state** starts the selected mix. Select a different state and
press **Play state** while running. By default the change begins on a bar
boundary with a two-beat equal-power fade.

### Design the change between states

Select the destination and open **Transitions**. Choose an outgoing
state under **From**. **Play source** starts it and keeps the destination
selected so **Play state** can trigger the change. The transport shows
the bar, beat, remaining beats to the change and fade status. Editing the
document stops playback so the next audition uses the saved or draft rules.

- Use **Any state** on either side for a shared rule. An exact pair wins,
  then a destination rule, a source rule and finally the global rule.
  Editing inherited timing creates an override. **Reset** removes it.
- Choose **Immediate**, **Subdivision**, **Beat**, **Bar** or **Stem loop**.
  Three divisions per beat gives a triplet grid. Two bars per interval
  schedules on alternate bars. A loop anchor follows a particular stem's
  recorded length, even when the other stems loop at different times.
- Set the fade in beats. Zero cuts immediately at the boundary. Linear
  is useful for related sounds. Equal power helps independent layers hold
  a steady combined level.
- Pin a clip in the library and add it under **Accent**. Zero lead plays it
  once at the boundary. A positive lead starts it earlier as a pickup.
  The player chooses the first boundary with room for the pickup, or
  starts the pickup straight away for **Immediate**. Requesting another
  destination before the change replaces the queued transition and pickup.

The timing strip keeps **Change** at the center. Drag on the left to set
how early the pickup starts, or on the right to set how long the fade
lasts. Each gesture snaps to eighths of a beat and creates one undo step.
Drag toward the center to reach zero. Use the sliders for a longer range.
During playback, a marker follows the mixer clock through the active rule.

Accents stream on demand, even for recordings longer than a minute.
If the next clip cannot open, the current song and any queued change
keep playing. Choose **Preload** for a short clip to decode it in the
background. Until it finishes, transitions still stream. **Stream** frees
the cached copy for future transitions without interrupting a scheduled
voice. This choice only affects the audition. In a game, pass accent
recordings in the streams or decoded sounds supplied to `play_music`.

The palette command `sound.transitions` opens this page. Use
`sound.preload_accent` and `sound.stream_accent` on the selected rule.
The mode's `audition.accent_cache` reports decoded clips and the pending job.
`audition.music` includes the source at scheduling time (`scheduled_from`),
target, sample rate, clock, accent, transition and fade end frames.
`streamed_accent` identifies the source type and `accent_active` includes
voices waiting for their start frame. The following document operations
set a default and a more specific rule.

```json
[
  {"op":"set_transition","value":{"from":"*","to":"*","grid":"beat","fade_beats":1}},
  {"op":"set_transition","value":{"from":"Explore","to":"Battle","grid":"bar",
   "count":2,"curve":"equal_power","fade_beats":2,"accent":"fill.wav","lead_beats":0.5}}
]
```

Use `remove_transition` with `from` and `to` to reset an override.
Deleting a state removes its rules in the same undo step. Reassign a
loop anchor before deleting its stem.

### Arrange a playlist

Open **Playlist** in an adaptive music asset to sequence independent
recordings on the song bus. The stem mix and playlist are separate
playback choices. Pin a recording and choose **+ Pinned clip** to
append it. Reuse the same clip in multiple uniquely named sections.
Select a row to reorder it, replace the recording or edit its timing.

- **Clip BPM** sets the timing grid without changing playback speed.
  **Skip beats** sets the entry point. **Play beats** sets the duration.
  Leave it blank to play the rest of the file. Choose **Apply section**.
- **Crossfade to next section** controls how the selected recording exits.
  **Cut** switches instantly. **Linear** blends the levels evenly and works
  well on aligned versions of a track. **Equal power** helps keep unrelated
  recordings from sounding quieter halfway through. Both start at one
  beat. Adjust **Fade (beats)** to change the overlap. At 120 BPM, two
  beats overlap the last second with the start of the next section.
- **Play playlist** begins at the first section. **Start here** begins
  at a specific row. The first audition measures the recordings in the
  background and checks that the sections fit. **Stop** cancels preparation.
- While listening, select a destination and choose **Next beat**, **Next bar**
  or **At end**. The outgoing section sets the tempo, and the song sets
  the number of beats per bar. Beat and bar jumps begin the fade on the
  requested boundary. If the section ends first, playback cuts at the end.
  **At end** works like the normal playlist order and starts the fade early
  enough to finish at the end. Short sections shorten the overlap. A fade
  already in progress finishes before the next jump. **Cancel** clears a pending jump.
- **Loop playlist** wraps back to the first section. The transport shows
  the current section, tempo, beat and time until a queued change. During
  a fade it shows both section names and the remaining overlap.

#### Trim and split on the waveform

Choose **Show on waveform** in the section inspector. This pins the
recording and selects the section's range without editing the asset.
Use **Zoom to region** to work on a short passage in a long track.
The numbered ruler starts at bar 1 on the section entry. Earlier bars
have negative labels. The playhead follows the current section when
it uses this recording, including its entry offset.

Drag in either direction to select a passage. **Free** selects by frame.
**Beat** and **Bar** snap new drags to the selected section's tempo and
the song's beats per bar. Zooming keeps the same grid origin. Listen
with **Play region** before committing an edit.

- **+ From region** appends the selection as a new section. It also
  works on an empty playlist. It uses the selected section's tempo
  for the same recording and the song tempo otherwise.
- **Use region** sets the section entry and duration. Selecting through
  the last frame leaves the duration open so it follows the file's end.
- **Split at start** cuts at the selection's left edge when it falls
  inside the section. The two sections share the original recording.
  The second gets a unique name and inherits the outgoing crossfade.
  The new internal boundary is a cut.

Each edit is one undo step. The source recording stays unchanged. Select
**Show on waveform** again to restore the authored range. If a shorter
replacement recording puts the section outside the file, drag a valid
range and choose **Use region** to repair it.

The palette and MCP expose `sound.section_waveform`, `sound.section_snap_free`,
`sound.section_snap_beat`, `sound.section_snap_bar`, `sound.use_section_region`,
`sound.split_section` and `sound.add_section_region`. Check `audition.section_snap`, `audition.region`
and `audition.waveform.position` for the grid and mixer-frame positions.

#### Drive the playlist in a game

Measure the recordings at the output rate during loading. Start the sequence
with `output.play_playlist(music, streams)`. Use
`output.queue_section(cue, "Chorus", "bar")` to line up a change,
`output.cancel_jump(cue)` to restore the usual order and
`output.playlist_status(cue)` to follow the current section and fade.
The editor integration test compares these commands with studio playback
through cancellation, a beat jump and the overlap.

The palette exposes `sound.playlist`, `sound.play_playlist`, `sound.next`,
`sound.queue_beat`, `sound.queue_bar`, `sound.queue_end` and `sound.cancel_jump`.
The assistant can attach a section and follow its link by name. The mode
reports playback in `audition.playlist`, including `outgoing`, `curve`,
`fade_frames` and `fade_remaining`. Use `set_playlist` to replace the
sequence in one undo step or `remove_playlist` to remove it.

```json
[
  {"op":"set_playlist","value":{"loop":true,"sections":[
    {"name":"Intro","sound":"intro.wav","bpm":120,"entry_beats":2,"length_beats":8,"fade_beats":2,"curve":"equal_power"},
    {"name":"Chorus","sound":"chorus.wav","bpm":144}
  ]}}
]
```

## Design a procedural sound

Choose **+ Sound patch** and press **Play**. In the starter chime,
Pitch sets the sine oscillator's frequency in hertz. Multiply shapes
the oscillator's volume with the attack and decay of an envelope. Output
applies a final gain and routes the result to the selected bus.

- **+ Node** opens search. Connect an output to an input to replace its
  fixed value. Select the receiving node to follow the connection back
  or disconnect it. **Fit** frames the graph.
- Sources include sine, triangle, pulse, seeded noise and audio clips.
  Pin a library clip before adding a Clip node. Use **Use selected clip**
  to swap it. Modulate speed with an LFO or parameter. A clip can loop.
- Use Add, Multiply and Mix for signal arithmetic, then low-pass,
  high-pass, drive or pan for processing. The graph requires one Output.
  Inputs accept a single wire. Signal cycles are rejected.
- Parameter nodes expose the node ID to gameplay. Edit the label without
  changing this key. Set minimum, maximum and a default in range. Only
  parameters connected to the output appear under **Live audition**.
  Drag a control during playback to hear a 240-frame ramp. The audition
  value carries into the next play without editing the file. **Reset to
  patch defaults** restores the draft's values.
- Duration is in seconds. Set it to zero for a sustained sound and use
  **Stop** to end it. Moving a node leaves playback running. Changes to
  the active signal stop the audition and clear live overrides.

### Expose an input to gameplay

Select a node and choose **Expose input** in its inspector. Pick an
unwired input, check the suggested **Gameplay ID** or enter your own,
then choose **Create parameter** or **Create trigger**. For example,
expose **Gain** on Output as `volume` to give the game a volume control
and the designer a track for fades. Undo removes the new node and wire
together.

- A parameter starts with the input's authored value and limits.
  Disconnecting it restores the original value. To drive several inputs
  together, wire the parameter's output to the other inputs too.
- A trigger keeps the input's start behavior. A clip's play trigger
  fires on play, while a stop trigger waits for a hit. Select the new
  trigger to change **Fire on play**.
- The ID is the key used by gameplay and automation. Once the receiving
  node feeds Output, the control appears under **Live audition** and in
  the patch timeline. Properties without a socket stay in the inspector.
- For a subpatch, the parent control takes over the instance input.
  It inherits any instance override. Compatible saved presets in this
  patch move their starting values, curves and hits to the new ID.
  The embedded definition and other instances stay unchanged. Update
  external game code that used the old qualified ID, such as
  `bell.pitch`. Save any draft you want to keep as a preset before
  changing the graph.

The palette command is `sound.patch_expose`. Through MCP, choose a node
and input name from `audition.patch_graph.free_inputs` in
`get_mode_context`. Pass a unique node ID and the receiving node and
input to `apply_document_operations`. An occupied input or duplicate ID
rejects the entire batch.

```json
[{"op":"expose_input","node":"output","name":"gain","id":"volume"}]
```

### Map one parameter to several inputs

Use **Map parameter** when two properties should move together but use
different units or ranges. In the starter patch, **Pitch** already drives
the oscillator from 60 to 1200 Hz. To make it quieter as the pitch rises,
select **Output**, choose **Map parameter** and pick **Gain**. Choose
`pitch` as the source. Enter `0.75` at 60 and `0` at 1200. Leave the
curve at `1`. The preview shows the gain at the parameter's default value.
Choose **Create mapping** and audition the patch. Moving **Pitch** now
changes both frequency and volume. The same relationship applies to
recorded automation, presets and gameplay.

The inspector offers unwired numeric inputs and parameters on this canvas,
including parameters awaiting their first connection. The arrows switch
sources. Each endpoint must be within the target's limits. You can reverse
the response by swapping the two output values. A curve above 1 starts
slowly and one below 1 starts quickly.

Each mapping adds a **Map range** node and two wires. Select the node
to inspect the response graph and midpoint, or to change the endpoints
and curve. The graph uses the authored values before modulation. The
input range starts as a copy of the parameter's limits. If you change
those limits later, adjust **Input min** and **Input max** on the mapping
to match. Undo removes the entire mapping in one step. Disconnecting
the destination restores its previous fixed value.

Mapping a subpatch input replaces the instance's qualified gameplay
control. If a saved preset sets or automates that input, remove the lane
first or use **Expose input** to keep its automation on a separate control.

The palette command is `sound.patch_map`. For MCP, read `map_sources` and
`map_inputs` under `audition.patch_graph` in `get_mode_context`. Supply
a unique ID for the mapping node in `apply_document_operations`. The
optional `curve` ranges from 0.1 to 8 and defaults to 1.

```json
[{"op":"map_input","node":"output","name":"gain","source":"pitch",
  "id":"output_gain_map","output_min":0.75,"output_max":0,"curve":1}]
```

For finer control, use **+ Node** to add processing along either branch.

| Goal | Node and connections |
| --- | --- |
| Soften abrupt changes | **Smooth** follows the first value immediately. Set separate rise and fall times in milliseconds in the inspector. Patch files store seconds. |
| Change a value only on beats | **Sample hold** captures the first frame, then samples again on each trigger. Connect **Trigger repeat** to its trigger input. |
| Play distinct notes | **Quantize** snaps to a step size relative to an origin. Use step 1 before **Note to frequency** to play whole MIDI notes. A4 defaults to 440 Hz. |
| Transpose a clip | **Semitones to ratio** converts intervals to speed multipliers. A value of 12 doubles playback speed. |
| Fade in decibels | **dB to gain** converts a decibel value to linear gain. −120 dB produces silence. |

### Preview a patch before rendering

Choose **Preview** under **Offline render** to hear the current starting
values, timed hits and parameter curves immediately. The transport shows
elapsed time and the duration limit. A playhead follows the audio across
the open automation graph. An Output finish event can end playback early.

- Use **Preview** inside **Presets** to compare a saved variation without
  loading its controls. **Replay** repeats the most recent live performance,
  including its original control moves. Neither replaces that performance.
- These full previews start at frame zero and replace current playback. The
  preview uses the settings from when you pressed the button. After editing
  a curve or moving a slider, press **Preview** again to hear the change.
- **Preview** and **Replay** send the dry patch directly to the output.
  Use these to compare the patch with a rendered take before bus effects.
- **Play in mix** runs the current settings or selected preset through the
  patch's bus, falling back to master if the bus is missing. **Replay in
  mix** does the same for the last performance. Listen to the effects and
  watch the meters while you adjust the mix. Use **Play** to perform live
  with the patch controls instead.
- Arm **Record mix** before mixed playback to capture the first sample,
  or start recording while listening. For separate tracks, [arm the
  strips you want](#record-several-stems-together), including master if
  needed. Dry playback is unavailable while armed or recording. Once
  recording starts, finish the take before starting another preview.
- Choose **Stop** to end playback. Neither route starts a background render
  or changes your edits, selection or undo history.

The command palette and MCP expose `sound.preview_render`,
`sound.preview_preset` and `sound.preview_last_play` for dry playback,
`sound.mix_render`, `sound.mix_preset` and `sound.mix_last_play` for
mixed playback, and `sound.stop` for both.
During playback, `audition.patch_preview` reports the `kind` (`options`,
`preset`, `last_play`, `view`, `loop_view` or `comparison`), optional preset name, output `bus` (null for dry
playback), sample rate, playback position and duration in frames. Position
starts at zero for each preview and excludes audio still queued on the device.

### Render a patch to a take

Use **Render to take** in the patch inspector to turn the current draft
into a reusable sound. It starts a new voice at frame zero with the patch
seed, live parameter values and selected clip loading policy. You can leave
an audition playing or switch assets while it runs. The render has its own
clock and reads referenced clips from the project. Later slider movements
and live **Fire** presses only affect the audition.

- **Options** sets a maximum length in seconds. The default is the patch
  duration, or five seconds for a sustained patch. The limit is 30 minutes.
  A shorter duration or an Output finish event ends the take early.
- [Timed hits](#time-trigger-hits) fire live triggers at specific frames
  alongside the patch's usual behavior.
- Rendering captures the stereo patch output before the mixer. For bus
  effects, snapshot changes or a live performance, use **Record mix** or
  record a stem instead.

Save or discard an existing take first. **Cancel render** drops the
unfinished take. On completion, preview, trim, match loudness or crossfade
the result in the [take editor](#edit-a-take-by-ear). Rendering leaves the
draft untouched. Save project edits before using **Save WAV** to import a
new sound. The take stays available while you save.

The palette and MCP expose `sound.render_patch` and
`sound.cancel_patch_render`. Follow `audition.patch_render_job` in
`get_mode_context` with `get_job`. The finished take appears under
`audition.recording`.

### Zoom the patch timeline

Open **Options** under **Offline render**. The narrow strip between
**−** and **+** shows the entire patch. Marks above the center line
show automation keys. Marks below it show timed hits. The highlighted
range is the part you can edit in the graph below.

- Drag across the strip in either direction to enlarge a passage.
  Click elsewhere in the strip to center the same span there.
- **+** and **−** zoom around the selected key or hit when it is visible.
  Otherwise they use the middle of the view. **Fit** shows all frames,
  including events beyond a shortened render limit.
- Choose **Frames…** to enter an exact range. **In** is the first frame
  to include. **Out** is the first frame to leave out, just like on a
  take. At 48 kHz, In 12000 and Out 36000 select half a second starting
  a quarter second into the patch. **Set range** applies the view.
  **Cancel** keeps the previous range.
- Switch between parameter curves and **Hit timeline** to line up a
  change in value with a trigger. Both graphs keep the same range.
  **Previous** and **Next** bring the selected event into view.
- Frame numbers and beat positions always start at the beginning of
  the patch. Zooming leaves the timing and full-length controls
  unchanged. Loading a preset or changing the signal resets the view.

The palette and MCP expose `sound.zoom_patch_in`, `sound.zoom_patch_out`,
`sound.pan_patch_left`, `sound.pan_patch_right` and `sound.fit_patch`.
Pan moves by half the visible span. `sound.patch_frames` opens frame
entry directly. Patches without live parameters still get the overview
and range controls. Expand **Hit timeline** to edit any triggers.
In `get_mode_context`,
`audition.patch_view` reports the inclusive `first` and `last` frames,
`total` frame count, `bpm` and `division` while the timeline is open.
`lane` identifies the active parameter or trigger when available.
`passage` indicates whether the view is selected for passage playback.

To set the same range from MCP, pass the current Sound `document` from
`get_mode_context` to `set_sound_patch_view` with `first` and an
exclusive `limit`. For example, `{"document":"patch","first":12000,"limit":36000}`
returns a view ending at frame 35999. The tool opens the render options
and leaves playback unchanged. It rejects a different document, empty
ranges and frames outside the timeline.

### Compare patch tracks

When a patch has two or more live inputs, choose **Offline render → Options →
Tracks**. Each parameter curve and trigger lane uses the same horizontal
scale, beat grid and playhead. Look down a column to check which hits
coincide with a change in pitch or gain. Each curve uses its own value
range, so compare timing across rows and read exact values in the editor
below.

Click a strip to edit that lane. Clicking the strip leaves events in
place. The graph below it accepts new hits or keys. Switching between
lanes keeps your zoom, passage, tempo and per-lane undo history. **Earlier**
and **Later** select the first lane on the adjacent page when there are
more than four tracks. Choose **Tracks** again to hide the comparison.

Use `sound.patch_tracks`, `sound.previous_patch_lane` and
`sound.next_patch_lane` from the palette or MCP. For direct selection,
read `audition.patch_graph.lanes` in `get_mode_context`, then pass the
open `document` and a lane `id` to `select_sound_patch_lane`. It opens
render options and returns the current view with the selected lane.
Disconnected nodes and inputs driven by a wire are excluded.

### Edit passage events on selected lanes

Zoom into a passage or use **Frames…** to set In and Out. Choose
**Events…** beside the playback controls. The selection starts at In
and stops just before Out. These actions edit the audition draft.
Save a render preset to keep the result.

All live lanes are included by default, even on other pages. To repeat
a rhythm while keeping a pitch sweep in place, open the trigger lane
and choose **Only active**. You can now inspect the pitch curve without
changing which events will be copied. For a custom selection, open
**Choose tracks** and use **Include** or **Included** beside each plot.
At least one lane must stay included. Choose **All** to restore the
default. Loading a preset also restores all lanes.

- **Copy** places the events at the destination frame, preserving their
  offsets from In. The destination defaults to Out so you can repeat a
  pattern. Each copy becomes the next selection.
- **Move** shifts the events instead. The source and destination may
  overlap. Unselected events keep their original times.
- **Quantize** aligns events on included lanes to the visible grid.
  Choose a beat grid to enable it. **Quantize visible** still affects
  only the active lane.
- **Clear events** removes hits and keys on included lanes inside the
  passage. Later events stay at their original times.

Values and step settings travel with their keys. A ramp crossing the
selection boundary contributes only its selected keys. The editor
recalculates the curve between keys and leaves the patch duration unchanged.
The whole destination must fit within the render. If two events would
occupy one frame on the same included lane, an included lane exceeds
its event limit or a selected time field is invalid, the entire operation
is rejected.

**Undo** and **Redo** show the number of lanes when an edit changes
several tracks. Use either from any affected lane to restore the linked
changes and the corresponding passage, even after changing which lanes
are included. If a newer edit on another lane blocks undo, choose
**Go to** to reach that lane and undo the newer edit first. Edits on
unrelated lanes stay intact.

The palette provides `sound.patch_events`, `sound.all_patch_event_lanes`,
`sound.only_patch_event_lane` and `sound.toggle_patch_event_lane`.
Use `sound.duplicate_patch_events`, `sound.quantize_patch_events` or
`sound.clear_patch_events` to edit the included lanes.

Through MCP, use `set_sound_patch_view` to select the source and
`edit_sound_patch_events` with the open `document` and an `action` of
`copy`, `move`, `quantize` or `clear`. Supply `destination` in 48 kHz
frames for copy and move only. By default the tool uses the lane IDs
in `audition.patch_view.event_lanes`. Pass `lanes` as a nonempty array
of distinct IDs from `audition.patch_graph.lanes` to override that
selection for one call. The response reports the editor's persistent
selection. After an edit, the graph may focus a changed lane for undo.

### Align patch events and loops to a beat

Open **Grid** beside **Frames…**. The hit timeline shows these controls
automatically. Choose **Beat**, **½**, **⅓** or **¼** and set the tempo
from 30 to 300 BPM. The same lines guide clicks and drags on automation
curves and trigger lanes. **Free** turns snapping off. Typed frames
always stay exact, even when the grid is on.

Changing the grid leaves existing events and the current passage in
place. Use either action independently.

- **Expand to grid** moves In back and Out forward to enclose whole
  subdivisions, stopping at the timeline edges. At 120 BPM with **½**
  selected, frames 7000 through 32999 expand to In 0 and Out 36000.
  Choose **Loop view** to hear the new passage. If it spans the whole
  patch, the loop controls stay available until you choose **Fit**.
- **Quantize visible** moves events in the active lane to the nearest
  visible grid lines. Events outside the view stay put. One **Undo**
  restores the lane. If two events would land on the same frame, the
  entire edit is rejected. Choose a finer grid or move one event first.

The grid is an editor setting. Presets store the resulting event times.
For MCP, call `set_sound_patch_grid` with the open patch's `document`,
`bpm` and `division` (0 for Free, 1–4 for subdivisions per beat).
The palette commands `sound.snap_patch_view` and
`sound.quantize_patch_lane` are also available through `run_command`.

### Listen to a passage

Zoom in on a transition or hit. **Play view** plays the highlighted
frames once. **Loop view** repeats the same audio until you press
**Stop**. **View to take** puts the passage in an empty take slot for
editing or export. You can audition a passage while keeping a finished
take. These three controls bypass the mixer and are unavailable while
recording or armed.

Choose **Play view in mix** or **Loop view in mix** to hear the same
passage through the patch's bus, or master if the bus is missing.
The mixer receives only the audible passage. Its faders and effects stay
live across repeats, so a delay can carry over into the next loop.
Arm **Record mix** or **Record armed** before playback to capture
the first frame. During recording, finish the take before starting
another preview. **End take** keeps the loop playing. **Stop** ends both.

Sound processes the lead-in silently in a background job so earlier hits,
patch effects and automation carry into the passage. A late passage can take
longer to prepare. Stop cancels a pending preview. Moving the view or
changing the settings leaves the current preview alone. Start a new
preview to hear your changes. If the patch finishes early, the passage
ends there. A loop repeats just that shorter passage. Mixed playback
still lets bus effects ring out after a single pass. A view entirely
past the end reports an empty range.

If you pan or zoom away while a passage plays, **Show playing passage**
(`sound.show_playing_patch_view`) brings its exact frames back into view
without restarting playback. It is available when the playing range
differs from the view and still fits on the timeline.

Use `sound.play_patch_view`, `sound.loop_patch_view` and
`sound.render_patch_view` from the palette or MCP. For mixed playback,
use `sound.mix_patch_view` or `sound.loop_patch_view_in_mix`.
The preview's `bus` reports the resolved route. During preparation
`audition.patch_render_job` identifies the job. Add the preview's
`first` to its relative `position` to get the frame in the patch.
When `loop` is true, the position wraps at `frames`. A captured take
reports the original start frame in `audition.recording.patch_first`.

### Time trigger hits

Under **Offline render → Options**, turn on **Hit timeline** and choose a
trigger beside it. Turn it off to return to parameter curves. Each trigger
has its own lane. **Preview**, **Play in mix** and **Render
to take** play all lanes and parameter curves together. The playhead
follows the current settings during dry and mixed previews.

- Click an empty spot to add a hit, or drag a marker to move it. Choose
  **Free** for unsnapped placement. **Beat**, **½**, **⅓** and **¼** snap
  new placements and drags to the beat or a fraction of it. At 120 BPM,
  half a beat is 0.25 seconds. Changing the grid or tempo leaves existing
  hits where they are. Presets store the resulting times. The grid stays
  local to the editor.
- Select a marker or use **Previous** and **Next** to reach overlapping
  markers. Enter **Hit frame** and choose **Add hit** or **Move** for
  exact placement independent of snapping. Frame zero is the start.
  Shortening the render leaves later hits visible so you can move or
  remove them before previewing or saving.
- To enter several hits at once, type seconds separated by commas in
  the trigger's field. For example, `0.25, 0.5` under **Fire strike at**
  places hits at frames 12000 and 24000. Times round to the nearest frame
  at 48 kHz. Coincident times on one trigger fire once. Each trigger
  accepts up to 256 entries.
- **Remove** deletes the selected hit. **Clear hits**, **Undo** and
  **Redo** affect the displayed trigger and any lanes linked by a passage
  edit. Save a preset to keep edits across sessions or signal changes.

The palette and MCP expose `sound.next_patch_hit`, `sound.remove_patch_hit`,
`sound.undo_patch_hits` and `sound.redo_patch_hits` for the visible lane.
In `get_mode_context`, read `audition.hit_trigger` for the chosen trigger
and `audition.patch_hits` for each edited lane's sorted frames, selected
frame and any input error.

### Capture a rhythm from the graph

You can turn pulses from a graph into editable timing for another sound.
For example, select **Scope B** on a Sequence to capture every second
step. Paste those hits into a clap trigger and adjust individual accents
on the [hit timeline](#time-trigger-hits). The copy contains frame numbers
only. The original graph continues to run with its wires intact.

Choose a trigger output in [Scope](#inspect-a-node-with-scope). This can
also be a clip's **Looped** event or an ADSR envelope's **Peak**.

- **Copy visible** takes exactly the hits in the upper trace at the moment
  you copy. Freeze or stop playback to keep that window still. Use this
  for a live performance you want to keep.
- **Render draft hits** runs the draft with its parameter curves, scheduled
  triggers and render duration in a background job. With a passage selected,
  **Render passage hits** runs from frame zero to preserve the timing and
  random choices, then keeps hits from In up to but excluding Out.
  Your audition continues and the current take stays untouched.

Check the rhythm strip and destination before pasting. You can open another
patch in Sound and take the rhythm with you. The destination defaults to
the selected trigger lane or the first live trigger. Click the name beside
**To** to cycle through available triggers.

- **Paste in place** preserves absolute patch frames.
- **Start at In** puts the first hit at the destination passage's In frame
  and keeps the spacing between hits. Out does not trim the result.

Pasting keeps existing hits and combines duplicates without snapping.
An invalid lane, a hit outside the render duration, or a total above 256
hits prevents the entire paste. **Undo** on the hit timeline reverses one
paste. Save a render preset to keep the timing. **Dismiss** or leaving Sound
clears the temporary copy. A failed, cancelled or empty capture leaves the
previous copy available.

Through MCP, choose an event from `audition.patch_graph.event_targets`
with `select_sound_patch_probe`. Run `sound.copy_scope_hits` or
`sound.render_patch_hits`. For a render, check `audition.patch_render_job`
and the job result before using the copy. In `get_mode_context`,
`audition.captured_hits` includes the source document, output, range,
frames and destination. Use `select_sound_patch_lane` to target a trigger
and run `sound.paste_patch_hits` or `sound.paste_patch_hits_at_in`.
Use `sound.clear_captured_hits` to dismiss the copy.

### Automate a patch render

Open **Options** under **Offline render**. Each live parameter connected
to the output has its own curve. Choose a parameter to edit it. All curves
play together when you choose **Render to take**, along with any timed
trigger hits.

- Click the graph to add a key. Drag it horizontally to change the frame
  or vertically to change the value. For exact timing, enter **Key frame**
  and **Key value**, then choose **Add key** or **Update**. Use **Remove**
  to delete the selected key. **Previous** and **Next** let you select keys
  even when they overlap on screen. Each parameter has its own **Undo**,
  **Redo** and **Clear curve**.
- **Linear** glides from the previous key and reaches the new value on
  the selected frame. **Step** holds the previous value until that frame
  and switches immediately. Without a key at frame zero, the starting
  value comes from Live audition. The last value holds to the end.
- At 48 kHz, a key at frame 24000 lands half a second into the sound.
  Each curve accepts up to 256 distinct frames. Shortening the render
  keeps the keys in place. Move or remove any keys past the new end
  before rendering. A finish event can still end the patch early.

Unsaved curves are temporary render settings. They leave **Play** and
**Render last play** unchanged. Moving nodes keeps the curves.
Changing the signal resets them. The palette and MCP
offer `sound.undo_render_curve` and `sound.redo_render_curve` for the
visible parameter. Read `audition.patch_automation` in `get_mode_context`
for each programmed parameter's keys in frame order, with `frame`, `value`
and `step` fields.

### Return to a patch draft

Open **Options** under **Offline render** and choose **Duplicate draft**
to try a new rhythm. The copy starts with the same settings and fresh
undo history. Each **Load** also opens a separate draft. Use
**Previous draft** and **Next draft** to change which version you edit.
Switching drafts stops playback. To compare versions without restarting
the sound, use [Loop A/B](#compare-two-patch-drafts-by-ear).

Each draft remembers its live parameter values, clip loading mode,
render limit, grid, passage and lane selection. It also keeps its own
undo history for hits and curves. Browsing or previewing a preset
leaves the drafts alone.

You can open the mixer or another asset and come back to the same draft.
Workshop keeps up to eight drafts per patch and remembers up to eight
other patches in this session. At the limit, the inspector shows which
draft the next load or duplicate will replace. Changing the signal,
reloading the document or refreshing the asset database can invalidate
drafts. Use **Add preset** and save the patch to keep a version in
the project.

The palette and MCP expose `sound.duplicate_patch_draft`,
`sound.previous_patch_draft` and `sound.next_patch_draft`.
Read `audition.patch_draft` in
`get_mode_context` for the current draft number, count and limit.

### Compare two patch drafts by ear

With at least two drafts, **B** is the one you're editing. **A** defaults
to the previous draft, or the next one if you're on the first. With three
or more drafts, click the **A** label to cycle through references.

Choose **Loop A/B** to hear the dry sound or **A/B in mix** to hear it
through the patch bus. Both versions render in the background using B's
visible passage. Choose **Fit** first to compare the entire sounds.
Each version plays through its lead-in before the loop starts, so a
delay or ramp that began earlier is in the right state. If one version
ends earlier, it stays silent until both restart together. Choose an
earlier passage if either version ends before the loop starts.

Playback starts on B. Switch between **A** and **B** while they play
to hear the same moment in both versions. The **Dry** readings show
integrated loudness in LUFS and true peak in dBTP for each rendered
passage before matching or bus effects. They exclude the lead-in and
the silence added to align unequal lengths.

- **Match loudness** turns down the louder draft by the difference in
  integrated LUFS. Use it to judge tone or dynamics without a level
  advantage. Both drafts need at least one 400 ms window above the
  loudness gate. A dash indicates an unavailable reading.
- **Match peaks** matches the highest absolute sample on each side.
  It works for short effects as long as neither draft is silent.
  Equal sample peaks can still sound different in perceived loudness.
- Choose an active match again to turn it off. Only one match can run
  at a time. Neither changes the drafts or boosts the quieter side.

Choose **Difference** to hear what changed. It plays half of A minus
half of B after matching, so identical signals cancel and opposite
peaks stay within full scale. Timing and phase shifts can produce a
strong difference even when both versions sound similar. Choose
**Difference** again to return to the previous side, or select **A**
or **B** directly. Switching and matching use five-millisecond ramps.

To record the switches, arm a mix or stems before choosing **A/B in mix**.
The comparison plays the versions captured when you started it. Choose
**Stop A/B** and start again to hear later edits.

The palette and MCP expose `sound.next_comparison_reference`,
`sound.compare_patch_drafts`, `sound.mix_patch_drafts`,
`sound.switch_patch_comparison`, `sound.match_patch_peaks`,
`sound.match_patch_loudness`, `sound.patch_difference` and
`sound.stop`. In `get_mode_context`, read
`audition.patch_draft.comparison_reference` for the reference number.
While looping, `audition.patch_preview.comparison` reports draft numbers
`a` and `b`, `selected`, `difference`, `match_peaks`, `match_loudness`, and
each side's frame count, peak, integrated loudness (`lufs_a`, `lufs_b`)
and true peak (`dbtp_a`, `dbtp_b`). Unavailable readings are null.

### Save and reuse patch render presets

Under **Offline render**, open **Presets**, enter a name and choose
**Add preset**. Save the patch to keep the preset in the project. Each
preset stores the starting values of live parameters, the render limit,
trigger hits, automation curves and clip loading policy. Times are stored
as exact frames at 48 kHz.

Use **Previous** and **Next** to browse the presets. The summary shows
the duration limit and the number of keys and hits.

- **Preview** plays the dry preset. **Play in mix** includes bus effects.
- **Render** makes a dry take directly from the preset. The current
  audition keeps playing and your working settings stay intact.
- **Load** stops playback and opens a [new draft](#return-to-a-patch-draft). Change a
  curve or parameter, then choose **Update** to replace that preset or
  **Add preset** with a new name to keep both variations.

To rename a compatible preset, type a new **Render preset name** and
choose **Rename selected**. This keeps the saved values even if you have
since moved the controls. Names must be unique. **Delete** removes the
selected preset. All these edits use patch undo and redo. A patch can
hold up to 64 presets. They use the current graph and audio files, so
changing a sample or rewiring nodes can change how a preset sounds.
Use **Save WAV** to preserve a particular render.

If a control disappears, a value falls outside its new range or the patch
gets shorter than a preset, Workshop shows the problem and disables
**Load**, **Preview**, **Play in mix** and **Render** for that preset.
Restore the control or duration, update the preset from compatible
settings, or delete it.

In game code, inspect `patch.preset_names` and pass a saved name to
`play_patch`. The game and Workshop share the same scheduler. The mixer
converts deadlines to its own sample rate.

```crystal
output.play_patch(patch, preset: "Performance 1")

# Prepare once for repeated plays with this patch and mixer rate.
plan = patch.preset("Performance 1", output.sample_rate)
output.play_patch(patch, preset: plan)
```

For patches with samples, supply the game's clip and stream mappings as
usual. Read `plan.stream_all?` for the saved loading preference. Omitting
`preset` plays the base patch even if a saved preset has become invalid.

The palette and MCP expose `sound.next_render_preset`,
`sound.load_render_preset` and `sound.render_preset`. Read
`audition.render_presets` for the names, current selection and any error.
Use the document operations `add_render_preset`, `update_render_preset`
and `remove_render_preset` with a `name`. Add and update also take a
`value` in the patch schema's `render_presets` format. Each trigger or
parameter uses distinct, increasing frame numbers starting at zero and
strictly below `frames`.

### Keep a live patch performance

Under **Offline render**, choose what to keep from your last audition.
There's no need to arm a recording. You can stop first, let the patch
finish, or capture the performance so far while it keeps playing.

- **Replay** lets you hear the performance again.
- **Keep as preset** turns live slider moves into editable keys and
  trigger presses into timed hits. Workshop selects the first unused
  name starting with **Performance 1**. Playback and your working settings
  stay intact. Use **Rename selected** to give it a descriptive name.
  Save the patch to keep it across sessions.
- **Render last play** creates a dry take for waveform editing or export.

To adjust the timing of a gesture, **Load** the captured preset and open
its parameter curve. A key before a move holds the previous value. The
next key ends the glide at the value reached before the next move or stop.
If you moved the slider several times before the next audio frame, only
the last value took effect. Presses of the same trigger on one frame
produce one hit. Changes after the final generated sample are excluded.

Each parameter can have up to 256 keys and each trigger can have up to
256 hits in a preset. If a performance needs more, Workshop leaves it
intact for replay or rendering. Use **Render last play** for the original
ramps, as interpolation through edited or shortened segments can differ
slightly in floating-point precision.

Workshop remembers the starting controls, live parameter moves and trigger
presses from the most recent patch audition. It replays them at their
original audio frames, including interrupted ramps. This produces a dry,
editable take. The duration limit and extra hits under **Options** apply
only to **Render to take**. Use **Record mix** for bus effects or fader
moves. A live capture ends at the last frame generated by the patch, which
can be slightly ahead of what the speakers have played.

Starting another patch audition replaces the performance. Moving nodes,
stopping and resetting profiler measurements keep it. Changing the signal,
opening another asset or refreshing the project's asset database clears
it. Workshop keeps up to 30 minutes and 65,536 control changes. If either
limit is exceeded the inspector explains why recovery is unavailable.
Save or discard an existing take before rendering another.

The palette and MCP expose `sound.preview_last_play`, `sound.keep_last_play`
and `sound.render_last_play`. In
`get_mode_context`, `audition.last_play` reports the frame count, sample
rate, number of changes and any limit error.

### Choose how patch clips load

Connect a Clip to the output path to reveal **Clip loading** in the
inspector. This also works with clips inside a connected subpatch.

- **Auto** checks up to eight distinct files. It keeps clips of one second
  or less in memory as stereo PCM and streams longer recordings and any
  additional files. At 48 kHz the PCM cache holds at most 3,072,000 bytes.
  Live audition and offline rendering measure the clip at the output rate.
  Kino reads until the clip ends or it finds one frame beyond the cutoff.
  A decoding error during this check names the file that failed.
- **Stream all** skips the length check. Use it to compare the same patch
  under streaming load. Every connected Clip node opens its own stream on
  the first render, including nodes waiting for a trigger. Loops and
  retriggers may need disk seeks. Preloading short hits avoids that cost.

Press **Play** or fire a trigger. Select a Clip to see **PCM** or **Stream**
next to its path. The file counts under **Clip loading** count each path
once. **Profile** shows memory use per playback method. Switching methods
stops the audition and clears the cache. This setting leaves the graph
unchanged and returns to **Auto** when you open another asset.

Use `sound.patch_auto` and `sound.patch_stream` from the palette or MCP.
`get_mode_context` reports the policy in `audition.patch_clips.loading`
and the prepared paths in `preloaded` and `streams` under the same key.

In a game, choose which assets to stream when starting the patch. Use the
paths from the Clip properties as keys in both maps. For a patch with a
short bell and a long ocean bed, pass the decoded bell and the ocean file
together.

```crystal
files = {"sea.wav" => Garnet::Audio::MusicStream.new("assets/audio/sea.wav")}
cue = output.play_patch(patch, {"bell.wav" => bell}, streams: files)
```

### Trim a clip and loop its middle

Select a **Clip** node and choose **Show waveform** to pin its recording.
Drag across the waveform and use **Play region** to check the selection.
Use **Zoom to region** to refine a short selection in a long recording.

- **Trim to selection** sets the playable range for just this node. An
  orange line across the top of the waveform marks that range. Trimming
  past an existing loop point resets both loop points to the trim.
- **Loop selection** enables looping over a selection inside the trim.
  The green line below the waveform shows what repeats. The sound starts
  at the trim start, plays the attack once, then repeats the middle.
- **Reset ranges** restores the full recording and default loop points.
  It preserves the Loop setting. Each edit is undoable and leaves the
  source recording and other nodes using it unchanged.

Wire a Trigger to **Release** on the Clip to hear the end of a held sound.
Release lets playback continue past the loop end through the tail and fire
**Finished**. **Stop** cuts playback immediately and fires **Stopped**.
Triggering the clip again plays the attack and enables its loop again.

For precise changes, enter absolute times in seconds in **Start time**,
**End time**, **Loop start** and **Loop end**. Zero trim times use the
file boundaries. Zero loop times inherit the trim boundaries. Playback
includes the start frame and excludes the end frame.

The palette and MCP commands are `sound.patch_waveform`, `sound.patch_trim`,
`sound.patch_loop_region` and `sound.patch_reset_region`. Trim and loop
commands require a selection on the same recording. In `get_mode_context`,
`audition.patch_clips.region` reports the selected node and frame ranges.
An open end is null until the matching waveform has been analyzed. For
document edits, set `start_time`, `end_time`, `loop_start`, `loop_end`
and `loop` together in one batch of `set_property` operations.

### Trigger clips and envelopes

Press **Fire Strike** in **Live audition** to strike the chime again while
its pitch control and oscillator keep running. A stopped patch starts with
the hit at frame zero. Select **Strike** and turn **Fire on play** off to
make the envelope wait for the first manual hit. For an instrument that
stays ready between hits, set the patch duration to zero. A hit does not
extend a finite duration.

Orange wires carry trigger events. Connect a **Trigger** to the Trigger
input of a Clip or Envelope to restart it on each hit. Leave that input
open to play from the beginning as usual. Only triggers that feed the output
get a **Fire** button. Each event node's inspector shows how many times
it fired and the last frame, even after the patch ends naturally.

- **Trigger repeat** starts on play unless Start is wired. A Start hit
  plays immediately and restarts the rhythm. Stop silences future hits.
  Set Interval in seconds or wire a Parameter to vary the next interval.
- **Trigger delay** holds one hit. Another hit replaces the pending one.
  Cancel clears it. A simultaneous Stop or Cancel takes priority.
- **Trigger merge** combines two event streams. Two hits at the same
  sample become one. A single output can feed several inputs, so one
  event can start multiple layers together.

Play a saved patch with `Audio::Output#play_patch`. For the starter patch, use
`output.patch_parameter(cue, "pitch", 660.0, frames: 240)` on the returned
cue to reproduce an audition change. Call `output.patch_trigger(cue, "strike")`
for an immediate hit or queue one in advance with `at_frame: 24000_i64`
for half a second into a 48 kHz voice. Each playing cue has separate state.

### Route hits between sounds

Select the **receiving** node on an orange wire and choose **Route hits**.
If several trigger inputs are connected, choose which one to split. The
editor inserts a router and selects it. Other connections from the same
source stay intact. One undo restores the original wire.

- **Branch** keeps the previous destination on **Yes**. Each hit goes to
  Yes when **Condition** is at least 0.5, otherwise to **No**. A newly
  inserted branch starts at 1. Wire a gameplay parameter to Condition
  to switch sounds while playing.
- **Sequence** advances in order. Use it to alternate left and right
  footsteps. **Shuffle** plays each choice once per cycle and avoids an
  immediate repeat between cycles when there are several choices.
  Inserting either starts with two steps. **A** keeps the original
  destination. **B** receives hits but plays nothing until you wire it.

Choose **Wire** on an output to pick a free trigger input, or **+ Wire**
to send the same event to another destination. The picker skips cycles,
occupied inputs and child triggers used by saved presets. Click a destination
to select and frame it. A router needs a path to Output to run. For an
active router, choose **Scope** beside a port to pin its trace. Each event
has its own count and last hit frame.

Sequence and Shuffle wait for a hit. **Steps** sets the number of choices
from 1 to 8. The inspector keeps wired letters outside the current count
visible so you can recover them by increasing Steps. A wired step count
is sampled on each hit. A change in count starts a fresh cycle. **Reset**
clears the selection before any hit on the same sample. **Out** holds the
selected step number, or 0 before the first hit. **Done** fires on the
last step. Wiring Done to Output's **Finish** cuts off that sample. To
hear a final clip through its tail, use the clip's **Finished** event.

To start from a changing value, add **Threshold** with **+ Node**.
For example, a danger level with a threshold of 0.8 and hysteresis of
0.1 fires **Rise** when it reaches 0.8. It fires **Fall** only after it
drops below 0.7. **Out** stays at 1 between those events and 0 otherwise.
Connect Out to a Branch's Condition to keep small fluctuations from
switching sounds repeatedly.

The command palette action is `sound.patch_route`. In MCP, choose a
connected input from `audition.patch_graph.route_inputs` in
`get_mode_context`. With `apply_document_operations`, supply the receiver,
input name, unique router ID and type (`trigger_branch`,
`trigger_sequence` or `trigger_shuffle`). This example splits the
starter envelope's trigger.

```json
[{"op":"insert_router","node":"shape","name":"trigger",
  "id":"alternate","type":"trigger_sequence"}]
```

Use `connect` from `["alternate","b"]` to another trigger input, or
`select_sound_patch_probe` with ID `alternate` and port `b` to inspect it.

### Hold and release a note

Select the starter chime's **Envelope** and choose **Convert to ADSR**.
The editor keeps the node, its attack and decay settings and its existing
wires. It adds a Trigger wired to **Note off**. One undo restores the
original envelope and removes that trigger. The patch duration stays
unchanged. Set **Duration** to zero to hold a note indefinitely.

Press **Fire Strike**, then **Fire Note off** in Live audition. The
inspector draws the three slopes in proportion to their times. The
highlighted stretch represents the hold, which lasts until note off.
When a control is wired, the diagram shows the base settings. The event
counters below the diagram report actual playback frames.

- **Attack** rises to full level. **Decay** falls to **Sustain**, the
  level held while the key is down. **Release** fades from the current
  level, even if you lift the key during attack or decay. Striking again
  during release starts the next attack at the current level.
- Enter times in milliseconds. Patch data and control wires use seconds.
  Curve values of 1 give linear ramps. Raise a curve to keep the level
  near its starting value longer or lower it to move faster at first.
  Each stage reads its time and curve at entry. Decay reads Sustain too.
- Wire **Peak**, **Sustained** or **Finished** to trigger other sounds
  on entry to decay, sustain or silence. To retire a single-note voice
  after the release, wire Finished to **Finish** on Output. Leave Finish
  open to play another note on the same voice.

You can also add **ADSR** from **+ Node** and connect its Out to one
input of Multiply with an oscillator on the other. An unwired Trigger
starts on play. Use **Add note off trigger** or connect a timing event
to Note off. If both inputs fire together, note off wins.

The palette command `sound.patch_adsr` performs the same conversion
and wiring as the inspector. The document operation `convert_to_adsr`
takes a `node` ID and changes only its type, so an agent can wire an
existing trigger instead. In the game, use `output.patch_trigger(cue,
"note_off")` with the generated trigger's ID. If the ID was already
taken, check the graph for a suffix such as `note_off_2`.

### Chain clips without a timer

For an intro that runs straight into a second recording, connect the
**Out** pins of both Clip nodes to **Add**, then send the sum to **Output**.
Connect the intro's **Finished** pin to the second clip's **Trigger**.
The second clip waits in silence until the first frame after the intro.
Change the intro's speed during playback and the handoff follows it.

To end the voice when the second clip ends, connect its **Finished** to
**Finish** on Output. Set Duration to zero so a fixed duration cannot cut
the sequence short. A positive duration still caps playback. Only the
outer patch controls the voice lifetime.

Clip nodes have three orange event outputs.

- **Finished** fires once after the last sample of a non-looping clip.
- **Looped** fires when playback wraps. Connect it to a second Clip or an
  Envelope to add an accent on each repetition.
- **Stopped** fires when a trigger on **Stop** interrupts a playing clip.
  Use this to play a release sound. Stop wins over a simultaneous start.
  A new Trigger hit restarts the clip without firing Finished.

Select a Clip to see the count and last frame for each event. The
receiving node shows the source port, such as `intro.finished`. Click
that connection in the inspector to go back to the source.

### Reuse a sound as a subpatch

Open a patch and choose **+ Use** beside another saved patch in the library.
Wire the new node's output into the graph. For example, feed two instances
of a bell into Add and set the second instance's pitch an octave higher.
The instances have separate envelopes and clip playback positions. Both
share one embedded definition in the parent document.

- The source's active Parameter and Trigger nodes become input ports by ID.
  A wire overrides that input. Wire the same trigger to both bells to strike
  them together. A wire into a parameter uses the left channel and respects
  the parameter's minimum and maximum.
- Set an unwired parameter in the instance inspector to override its saved
  default. **Reset** restores inheritance. **Live audition** changes are
  temporary. The game uses the same qualified IDs, such as `bell_2.pitch`
  and `bell_2.strike`.
- **Open source** takes you to the original document. Save it, return to the
  parent in the library, select an instance and choose **Refresh all uses**.
  This updates that definition in this parent only. Undo restores all its
  instances together. Incompatible wires or overrides block the refresh.
  Resolve them before retrying. Other parent documents retain their own
  copies until refreshed.
- The embedded graph still plays without the source document. Referenced
  clips remain separate assets and must be available. The editor rewrites
  their paths relative to the parent. Removing the final instance leaves
  its definition in **+ Node** for reuse. Remove it under **Unused subpatches**
  to drop the copy from this document.
- The outer patch controls duration, bus and random seed. The child Output
  applies its own gain. Graphs support eight levels of nesting and up to
  128 nodes after expansion.

### Inspect a node with Scope

Choose **Scope** above the patch graph, select a node and press **Play**.
The scope follows your selection without restarting playback or changing
the file. Try selecting Pitch, then the oscillator, then Output. You'll
see the frequency control, the raw waveform and the final signal before
the bus effects. A subpatch instance shows its own output. Nodes outside
the output path do not run.

Use **Pin** to keep watching a signal while you select another node.
For example, pin Output and adjust an oscillator upstream. **Locate**
frames the monitored node on the canvas. **Unpin** follows the current
selection again. Pinning keeps the probe attached. **Freeze** holds the
samples themselves. A change to the running program clears old samples
but keeps a valid pin for the next audition. Disconnecting the pinned
signal returns the scope to your selection.

On a subpatch, **Inside** lists the active nodes in that instance.
Choose one to pin its signal, including any instance overrides. The
page button cycles through longer lists. **Instance** returns to the
combined output. **Locate** takes you to the enclosing instance.

The top trace is left and the bottom trace is right. Both share a scale
that expands for values above one. The readout gives the last values in
the visible window and its range across both channels. Each column
preserves the lowest and highest samples in its interval.

- Select a trigger to see pulses, the number of hits in view and the
  exact frame of the last hit. For clips and ADSR envelopes, click
  **out ›** to step through the event ports. A finish pulse can fall on
  the first frame after the last audible sample.
- Cycle the time button through 5, 25, 100 and 500 ms. **Freeze** holds
  the trace while audio continues. **Resume** starts a fresh trace if
  frames passed during the pause. After **Stop**, the last trace stays
  available for zooming. Choose **Scope** again to release it.
- Drag on the trace to freeze it and read the precise frame and stereo
  values. Change the time window to zoom around that frame. **Peak**
  selects the largest absolute sample on either channel in the visible
  range. The sample arrows step one frame at a time.
- On a trigger trace, clicking a pulse selects the first hit in that
  column. The hit arrows jump between individual events, even when two
  fall in one column. With no cursor, the previous arrow starts at the
  newest hit and the next arrow starts at the oldest. Both search the
  full retained half second.
- Live playback and dry or mixed patch previews run the graph. Rendered
  passages, A/B loops and recorded takes play stored audio. A **Held**
  trace belongs to the previous graph playback.

Use `sound.patch_scope`, `sound.patch_scope_port`,
`sound.patch_scope_window` and `sound.patch_scope_freeze` in the palette
or through MCP. Use `sound.patch_scope_previous`, `sound.patch_scope_next`
and `sound.patch_scope_peak` to inspect individual frames.
Use `sound.patch_scope_pin` to toggle pinning, `sound.patch_scope_locate`
to frame the node and `sound.patch_scope_inside` to toggle the browser.

For a direct connection, call `select_sound_patch_probe` with the open
`document`, a node `id` from `audition.patch_graph.scope_ports` and an
optional `port` from that node's list (default `out`). For example,
`{"document":"patch","id":"bell.shape","port":"peak"}` monitors an
ADSR peak inside the bell instance. This opens and pins the scope
without changing selection or starting playback.

In `get_mode_context`, `audition.patch_scope` reports the node, port choices,
qualified `target`, canvas `owner`, `pinned` flag, status and time window.
The optional `cursor` gives the absolute frame and its `left` and `right`
values. The `view` gives the first patch frame, frame count, last visible
stereo values, extrema and event counts.
The scope measures generated samples, which may still be queued at the
device. The profiler includes the cost of capturing samples while enabled.

#### Compare two nodes during playback

In **Scope**, choose **Set reference** on a node or event port, then
select another node or output. The upper trace follows your selection.
The lower one keeps watching the reference. Both read the same running
voice, so even a shuffled choice or noise burst lines up. Changing the
pair starts fresh traces on the next render block. If playback has ended,
press **Play** again. **Clear ref** returns to a single trace.

- To check a gain change, set the starter patch's **amp** as the reference
  and select **output**. The plots share a scale. **Δ peak** gives the
  largest absolute difference on either channel. **RMS** measures the
  difference across both channels. Both use the signals' native units.
  Choose **Peak difference** to freeze at the first maximum.
- To check a branch, set its incoming trigger as the reference and select
  **Yes**. The counts show simultaneous hits and hits unique to each side.
  **First unmatched hit** freezes on the earliest difference. If the
  traces match, there is no difference to jump to.
- To check an envelope's attack, compare its trigger with the envelope
  signal. The traces share a clock. Each keeps its own units, so there
  is no difference score for this pair.

Drag either trace to freeze both and inspect the same frame. Zooming
changes the comparison range. Only frames present in both buffers count.
An event that ends the voice may have no matching audio sample.
Stopping keeps the last pair available. Disconnecting the reference
removes it. Changing references leaves the patch and audio routing intact.

For MCP, pin the first node with `select_sound_patch_probe`, run
`sound.patch_scope_reference` to keep it as the reference and follow
selection, then pin the second node. Read `reference`, `comparison`
and `reference_cursor` under `audition.patch_scope` in `get_mode_context`.
`comparison.view` describes the reference over the shared interval.
`sound.patch_scope_difference` jumps to `comparison.peak_frame` when
available. Run `sound.patch_scope_reference` again to clear the reference.

#### Inspect frequencies at a patch node

Select an oscillator, start playback and choose **Spectrum** beneath
the waveform. Compare its strongest frequencies with those at the
output of a filter or an entire subpatch. You can also **Pin** a node
and adjust a control upstream. To check what changes after the signal
reaches the mixer, open the independent [bus analyzer](#inspect-a-stereo-mix).

The plot uses the same stereo bands, levels and correlation as the bus
analyzer. Drag across the spectrum to read both channels in a band
while audio continues. Click the margin to see the dominant frequencies
and RMS levels again. **Clear peaks** also clears the highest levels
observed in each band. Switching signals or replaying starts a new
measurement. Trigger pulses use the hit display instead.

The spectrum reads up to 4,096 frames from the visible waveform. In
longer windows, shading marks the part being analyzed. It follows the
latest visible frame until you drag on the waveform to freeze the trace.
Then it centers on the selected sample as far as the visible range
allows. Use a 100 or 500 ms view to resolve bass frequencies, or a
shorter view to isolate a transient. The frame numbers above the plot
give the exact range, including after **Stop**.

Use `sound.patch_scope_spectrum` and `sound.patch_scope_clear_peaks`
through the command palette or MCP. In `get_mode_context`,
`audition.patch_scope.spectrum` gives the absolute `first` frame,
`frames`, band edges, selected band index, correlation and per-channel
measurements. It is null when hidden or without signal samples.

### Profile an audition

Open a patch and click **Profile** above the graph. **Active** counts the
operations that run per sample, including nodes inside subpatches.
**Expanded** also counts unused canvas branches against the 128-node
limit. Choose an active instance to frame it and inspect its controls.
Choose a node under **Outside output path** to find a disconnected branch.
A node count measures graph size. Individual nodes can have very different
rendering costs.

Press **Play** and change a live control. The chart shows the last 96
nonempty source renders, newest on the right. The line marks the time
available to generate each block. For 480 frames at 48 kHz, that is 10 ms.
A 2 ms render uses 20%. The average divides total render time by total
audio duration. **Peak** identifies the highest percentage, including short
blocks at the end of a sound. The over-budget count covers the entire run.

- Timing measures elapsed time inside the patch source, including stream
  opening, refills and seeks. Mixer effects,
  the rest of the game and the output device are outside this measurement.
- The device underrun counter reports missing frames filled with silence
  during this audition, including effect tails. Buffering can absorb a
  slow render. An underrun can also have other causes. Offline auditions
  have no device counters.
- PCM reports decoded stereo sample storage for the active patch. Two
  nodes using the same sound object count once. **Streams** reports peak
  read-ahead storage, even for a patch that ends within its first audio
  block. Two nodes streaming the same file have independent
  playback positions and use two 32 KiB buffers. These figures exclude
  decoder internals, mixer buffers, other cached assets and graph overhead.
- **Reset** clears measurements without changing playback or the document.
  **Stop** keeps the report available. Replay, changing the active signal
  or opening another asset starts fresh.

Use `sound.patch_profile` and `sound.patch_reset_profile` in the palette
or through MCP. In `get_mode_context`, `audition.patch_graph` includes the
operation counts, active instance sizes and disconnected node IDs.
`audition.patch_profile` includes elapsed milliseconds, `clip_count` and
`clip_bytes` for PCM, `stream_count` and `stream_buffer_bytes` for streams,
device counters when available, the worst block and the bounded history.
Block `first` is a zero-based patch frame. A `load` of 1 means 100%.

## Files and automation

Creation imports a new file under `audio/` in the asset root. Mixer,
bank, music, patch and distance documents use `.mixer.json`, `.sfxbank.json`,
`.music.json`, `.soundpatch.json` and `.falloff.json`. Clip paths written by the editor are relative to the
document. Use Workshop undo, redo and save. Saving an asset does not
automatically wire it to a game's playback code.

Use `workspace.mode.sound` and `sound.play`, `sound.repeat`,
`sound.stop`, `sound.loop`, `sound.waveform`, `sound.zoom_region`,
`sound.show_clip`, `sound.clear_region`,
`sound.next`, `sound.mute`, `sound.solo`, `sound.patch_add`, `sound.patch_fit`,
`sound.patch_trigger` (fire the selected Trigger),
`sound.patch_refresh` (update the selected subpatch from its saved source)
or `sound.new_{mixer,sfxbank,music,soundpatch,falloff}`
from the palette or MCP via `run_command`. File and selection attachments
link back to the document and selected bus, group, state or node.
For a `falloff` document, `set_inner` takes a numeric `value` in [0, 1).
`set_curve` takes a `value` object containing `early` (far handle), `late`
(near handle) and optional `influence`, each in [0, 1]. `reset_curve`
restores squared attenuation. `audition.spatial` exposes the current preview
position, range, obstruction, gain, pan and profile.
The mixer operation `set_snapshot_curve` takes the snapshot name, a captured
control and a curve. For example, this brings the Hall send in early.

```json
[{"op":"set_snapshot_curve","name":"Cavern",
  "control":{"kind":"send","bus":"sfx","target":"Hall"},
  "curve":{"early":1,"late":1,"influence":0.8}}]
```

For a gain use `{"kind":"gain","bus":"sfx"}`. An insert takes
`{"kind":"insert","bus":"Hall","index":0,"type":"reverb","param":"mix"}`.
Handles and optional influence range from zero to one. Pass `"curve":null`
to inherit. The insert index starts at zero.

A patch selection includes the node, adjacent wires and any embedded
definition. For document operations, `set_subpatch` takes a local `name` and
a `value` containing a complete `patch` plus an optional `source` GUID.
Add a node of type `patch:NAME` to instantiate it. Use `reset_subpatch_input`
with a node ID and input name to clear an override. Use `remove_subpatch`
with a definition name once no instances remain. A raw clip
attachment provides asset metadata. The mode snapshot exposes audition
voices, routing, peak and RMS levels. The `audition.wave_job` ID tracks an
active scan. On success `audition.waveform` gives source rate, channel count,
linear peak and RMS, mixer rate, total frames and playback position.
`audition.waveform.view` gives the visible frame range and its peak and RMS.
Both the view and `audition.region` use mixer frames from `first` inclusive
to `limit` exclusive.
The `audition.pattern` field includes
the settings, counters, sample rate, start frame and latest 32 trigger
results in chronological order. Patch playback exposes `audition.patch_frame`, `audition.patch_parameters` and `audition.patch_triggers`. The latter maps
each active event node ID and clip event (for example `intro.finished`)
to its `count` and `last_frame`. Use the document schema's `output_ports`
map to discover the port names and types for each node type. Stop or replay
clears the previous run. Document kinds are `mixer`, `sfxbank`,
`music`, `soundpatch` and `falloff`. Use `get_document_schema` for operations and pass
the observed revision with `apply_document_operations`. For example,
this operation array adds a parallel reverb return to a starter mixer.

```json
[
  {"op":"add_bus","name":"Hall"},
  {"op":"add_effect","bus":"Hall","effect":{"type":"reverb","params":{"mix":1.0}}},
  {"op":"set_send","bus":"sfx","target":"Hall","gain":0.25,"pre_fader":false}
]
```

With a mixer strip selected, `audition.routing` reports the bus, its parent,
valid outputs and siblings. This batch groups two starter buses and routes
an older strip to the new group. Each strip keeps its sends and effects.

```json
[
  {"op":"group_buses","name":"World","buses":["sfx","ambience"]},
  {"op":"set_parent","bus":"music","parent":"World"}
]
```

## What remains for parity

| Workflow | Reference and next acceptance test |
| --- | --- |
| Mix automation | [Unity Audio Mixer](https://docs.unity.com/en-us/engine/6000.6/manual/audio/mixer/specifics) and [Godot buses](https://docs.godotengine.org/en/stable/tutorials/audio/audio_buses.html). Snapshots now capture full mixes or individual strips. Offline tests compare samples during curved gain, insert and send transitions. Individual control curves support handle editing, inheritance, weighted blends and undo. |
| Repetition | [Unity Audio Random Container](https://docs.unity3d.com/6000.0/Documentation/Manual/AudioRandomContainer-UI.html). Reusable group patterns run in the game and studio. Tests compare audio, timing and skips across different render block sizes. Live intensity changes retime active runs and modulate subsequent gain and pitch. Game and studio output are compared across a mid-interval change and a pitched stream between two short clips. |
| Interactive music | [Godot interactive streams](https://docs.godotengine.org/en/stable/classes/class_audiostreaminteractive.html) and [Unreal Quartz](https://dev.epicgames.com/documentation/unreal-engine/overview-of-quartz-in-unreal-engine). Directed rules, pickups, beat subdivisions and mixed-length loop anchors are supported. Playlists support entry offsets, tempo changes and queued cuts or crossfades. Tests compare game and editor samples through a queued fade. |
| Procedural sound | [Unreal MetaSounds](https://dev.epicgames.com/documentation/unreal-engine/metasounds-the-next-generation-sound-sources-in-unreal-engine). The editor and game share a signal graph and sample-level control ramps. [Parameter mappings](#map-one-parameter-to-several-inputs) let a single control drive several inputs with independent ranges and curves. A regression compares editor and game samples after saving a reversed gain mapping driven by pitch. Typed triggers start clips and envelopes on exact samples, with repeat, delay and merge nodes. Reusable patch instances have typed inputs, independent state, undoable source refresh and game/editor sample comparisons. An offline test compares all 128 active nodes against game playback. The profiler measures render time, active clip storage and device underruns during auditions. |
| Spatial scenes | [Godot AudioStreamPlayer3D](https://docs.godotengine.org/en/stable/classes/class_audiostreamplayer3d.html). Distance profiles and snapshot zones have offline game/editor playback comparisons. The mixer map uses world coordinates. The 3D viewport supports [loop placement and range editing](#place-a-loop-in-a-3d-scene) and read-only acoustic zone overlays. Sound's [3D zone editor](#edit-zones-in-3d) renders the open scene. [Scene Loops](#audition-scene-loops) compares an authored loop against headless game output in a sample-level regression. Tests exercise zone handles, undo, save and listener placement on mesh surfaces. |
| Runtime diagnosis | [Unreal Audio Insights](https://dev.epicgames.com/documentation/unreal-engine/audio-insights-in-unreal-engine) and [Unity Audio Profiler](https://docs.unity3d.com/6000.0/Documentation/Manual/ProfilerAudio.html). The Profiler’s Audio pane and MCP report recorded mixer load, active PCM storage, stream costs, voice counts, bus peaks and device underruns. Select a range and jump to a peak frame. [Voices](README.md#profiling-sessions) links recorded requests and mixer voices to historical emitters, including skipped and culled requests. PCM clips support [priority-based virtualization](#set-an-audible-clip-limit). Streams and procedural sources stay active. |

Standalone clip previews, **+ Layer** and music stems stream from disk. The waveform
worker reduces blocks to 192 bars without retaining the whole PCM recording.
Codec buffering and seek cost vary by format. **+ PCM** and explicitly
preloaded accents use the runtime's
2,880,000-frame limit per clip (60 seconds at 48 kHz). Device-specific
output checks remain open.

Run the audio-enabled integration suite with
`CRYSTAL_PATH="src:$(crystal env CRYSTAL_PATH)" crystal spec -Dpreview_mt -Dexecution_context -Dsound_editor spec/sound_mode_spec.cr`.
It renders offline without requiring a speaker or microphone.
