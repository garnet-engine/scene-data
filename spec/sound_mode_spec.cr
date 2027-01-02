{% if flag?(:sound_editor) %}
  require "spec"
  require "kino-mixer/takes"
  require "file_utils"
  require "garnet-audio/plugin"
  require "../src/garnet-scene-data/spatial_audio"
  require "garnet-text-harfbuzz"
  require "harfbuzz/testing"
  require "garnet-ui/testing"
  require "../src/garnet-scene-data/editor/workspace"

  module SoundSpec
    alias E = Garnet::Editor
    alias A = Garnet::Audio
    alias D = Garnet::SceneData

    def self.asset(dir, file, kind, id, data)
      path = File.join(dir, "assets", file)
      File.write(path, data) if data
      File.write(path + ".garnet.json", {version: 1, guid: UUID.random.to_s, kind: kind, id: id}.to_json)
    end

    def self.project(long_clip = false, *, subpatch = false, spatial = false, varied = false, second_mixer = false, &)
      dir = File.tempname("sound-project")
      Dir.mkdir_p(File.join(dir, "assets/audio"))
      File.write(File.join(dir, "garnet.project.json"), {
        schema: 1, name: "Studio", app_id: "org.example.studio", assets: {roots: ["assets"]},
        scenes: {start: "main"}, targets: {desktop: {backend: "gl"}},
      }.to_json)
      asset(dir, "main.scene.json", "scene", "main", %({"version":1,"root":{"id":"world"}}))
      doc = E::SoundDocumentType.new("mixer").create_blank(D::Registry.new)
      asset(dir, "audio/main.mixer.json", "mixer", "mix", doc.to_json)
      asset(dir, "audio/second.mixer.json", "mixer", "second", doc.to_json) if second_mixer
      wav = A::Recording.new(48000, 2)
      wav.append(Slice(Float32).new(4096) { |i| varied ? (i % 101 - 50) / 100_f32 : 0.2_f32 })
      wav.write_wav(File.join(dir, "assets/audio/tap.wav"))
      asset(dir, "audio/tap.wav", "sound", "tap", nil)
      if long_clip
        long = A::Recording.new(24_000, 1)
        long.append(Slice(Float32).new(61 * 24_000, 0.25_f32))
        long.append(Slice[0.75_f32])
        long.write_wav(File.join(dir, "assets/audio/long.wav"))
        asset(dir, "audio/long.wav", "sound", "long", nil)
      end
      bank = A::SfxBank.new({"step" => A::SfxGroup.new("step", [A::VariationEntry.new("tap.wav")], max_voices: 1)})
      asset(dir, "audio/world.sfxbank.json", "sfxbank", "bank", bank.to_json)
      music = E::SoundDocumentType.new("music").create_blank(D::Registry.new, {"sound" => JSON::Any.new("tap.wav")})
      asset(dir, "audio/song.music.json", "music", "song", music.to_json)
      asset(dir, "audio/chime.soundpatch.json", "soundpatch", "patch", E::PatchGraph.starter.to_json)
      if subpatch
        Dir.mkdir_p(File.join(dir, "assets/audio/library"))
        child = E::PatchGraph.starter
        child["nodes"].as_h["sample"] = JSON.parse(%({"type":"clip","position":[0,300],"properties":{"clip":"../tap.wav"}}))
        asset(dir, "audio/library/bell.soundpatch.json", "soundpatch", "bell", child.to_json)
      end
      if spatial
        asset(dir, "audio/room.falloff.json", "falloff", "room", A::Falloff.new(0.5).to_json_any.to_json)
      end
      factory = ->(_project : E::Project) do
        registry = D::Registry.new
        if spatial
          D::Transform3D.register(registry)
          D::SpatialAudio.register(registry)
        end
        registry
      end
      session = E::ProjectSession.new(E::Project.open(dir), factory,
        documents: E::PluginSet.discover.document_registry)
      face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
      font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
      workspace = E::Workspace.new(session.active.document.to_json, font, session.active.path, project_session: session)
      workspace.frame(1280_f32, 820_f32)
      workspace.run_command("workspace.mode.sound")
      workspace.frame(1280_f32, 820_f32)
      yield workspace, session, workspace.plugins.mode("sound").mode.as(E::SoundMode)
    ensure
      workspace.try(&.close)
      FileUtils.rm_rf(dir) if dir
    end

    def self.await_wave(editor, mode)
      deadline = Time.instant + 10.seconds
      while mode.mode_state["audition"]["wave_job"].as_i64?
        fail "Waveform job timed out" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 5.milliseconds
      end
      editor.frame(1280_f32, 820_f32).accessibility.any? { |entry| entry.test_id == "sound-waveform" }.should be_true
      mode.mode_state["audition"]["waveform"]
    end

    def self.await_extract(editor, mode)
      deadline = Time.instant + 10.seconds
      while mode.mode_state["audition"]["extract_job"].raw
        fail "Clip extraction timed out" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 5.milliseconds
      end
      mode.mode_state["audition"]["recording"]
    end

    private class CountingStorage < E::TakeStorage
      getter reads = 0

      def page(index : Int32, buffer : Slice(Float32))
        @reads += 1
        super
      end
    end

    # Hold the first disk write open until the simulated device has
    # rendered again. A timeout bounds the test if the pump blocks.
    private class PausedStorage < E::TakeStorage
      getter started = Channel(Nil).new(1)
      getter resume = Channel(Nil).new(1)
      @paused = true

      def write_page(samples : Slice(Float32))
        if @paused
          @paused = false
          @started.send(nil)
          select
          when @resume.receive
          when timeout(5.seconds)
            raise IO::Error.new("The audio pump waited for disk")
          end
        end
        super
      end
    end

    def self.wait_for_write(storage)
      select
      when storage.started.receive
      when timeout(5.seconds)
        fail "Background write did not start"
      end
    end

    def self.await_recording(editor, mode)
      deadline = Time.instant + 5.seconds
      while mode.mode_state["audition"]["recording"]["finishing"].as_bool
        fail "Recording did not finish" if Time.instant > deadline
        editor.frame(1280_f32, 820_f32)
        sleep 1.millisecond
      end
      editor.frame(1280_f32, 820_f32)
    end

    def self.await_measurement(editor, mode)
      deadline = Time.instant + 10.seconds
      while mode.mode_state["audition"]["recording"]["analysis_job"].raw
        fail "Timed out measuring take" if Time.instant > deadline
        editor.frame(1280_f32, 900_f32)
        sleep 5.milliseconds
      end
    end

    def self.await_copy(editor, session, mode)
      deadline = Time.instant + 10.seconds
      loop do
        state = mode.mode_state["audition"]["recording"]
        break unless state["job"].raw || state["importing"].raw
        fail "Take copy import timed out" if Time.instant > deadline
        session.poll if session.refreshing?
        editor.frame(1280_f32, 900_f32)
        sleep 5.milliseconds
      end
    end

    describe E::PatchComparison do
      it "ramps switches and peak matching across blocks without boosting the quiet side" do
        left = E::SoundTake.new(600)
        right = E::SoundTake.new(600)
        left.append(Slice(Float32).new(1200, 0.25_f32))
        right.append(Slice(Float32).new(1200, 0.75_f32))
        pair = E::PatchComparison.new(left, right, 1, 2)
        sample = ->(count : Int32) do
          block = Slice(Float32).new(count * 2)
          pair.render(block, A::SAMPLE_RATE).should eq(count)
          block.last
        end
        sample.call(9).should eq(0.75_f32)
        pair.use_b = false
        sample.call(120).should eq(0.5_f32)
        pair.use_b = true
        sample.call(60).should eq(0.625_f32)
        sample.call(60).should eq(0.75_f32)
        pair.matching = :peaks
        sample.call(120).should be_close(0.5, 0.00001)
        sample.call(120).should be_close(0.25, 0.00001)
        pair.use_b = false
        sample.call(500).should eq(0.25_f32)
        pair.close
        pair.finished?.should be_true
        expect_raises(ArgumentError) { left.source }
        expect_raises(ArgumentError) { right.source }
      ensure
        pair.try(&.close)
      end

      it "nulls identical audio, bounds opposite peaks and ramps out of difference monitoring" do
        left = E::SoundTake.new(1)
        right = E::SoundTake.new(1)
        left.append(Slice[1_f32, 1_f32])
        right.append(Slice[1_f32, -1_f32])
        pair = E::PatchComparison.new(left, right, 1, 2)
        pair.difference = true
        samples = Slice(Float32).new(240)
        pair.render(samples, A::SAMPLE_RATE)
        samples[-2].should eq(0.5_f32)
        samples[-1].should eq(0_f32)
        pair.render(samples, A::SAMPLE_RATE)
        samples[-2].should eq(0_f32)
        samples[-1].should eq(1_f32)
        pair.difference = false
        pair.render(samples, A::SAMPLE_RATE)
        samples[-2].should eq(0.5_f32)
        samples[-1].should eq(0_f32)
        pair.difference = true
        pair.render(samples, A::SAMPLE_RATE)
        samples[-2].should eq(0_f32)
        samples[-1].should eq(1_f32)
      ensure
        pair.try(&.close)
      end

      it "pads the shorter side to the common loop and handles one-frame passages" do
        left = E::SoundTake.new(3)
        right = E::SoundTake.new(1)
        left.append(Slice(Float32).new(6, 0_f32))
        right.append(Slice[0.1_f32, -0.2_f32])
        pair = E::PatchComparison.new(left, right, 1, 2)
        pair.can_match?.should be_false
        samples = Slice(Float32).new(22, 1_f32)
        pair.render(samples[0, 4], A::SAMPLE_RATE)
        pair.render(samples[4..], A::SAMPLE_RATE)
        11.times do |index|
          samples[index * 2].should eq(index % 3 == 0 ? 0.1_f32 : 0_f32)
          samples[index * 2 + 1].should eq(index % 3 == 0 ? -0.2_f32 : 0_f32)
        end
      ensure
        pair.try(&.close)
      end
    end

    describe E::SoundTake do
      it "mixes an editor capture with an independent Kino take while retaining asset provenance" do
        take = E::SoundTake.new(1, asset: "music")
        take.append(Slice[0.5_f32, -0.25_f32])
        other = Kino::Mixer::Take.new(1)
        other.append(Slice[-0.5_f32, 0.75_f32])
        sum = Kino::Mixer::StemSum.new([take.source, other.source])
        pcm = Slice(Float32).new(2)
        sum.render(pcm, A::SAMPLE_RATE).should eq(1)
        pcm.should eq(Slice[0_f32, 0.5_f32])
        take.snapshot[:asset].should eq("music")
      ensure
        take.try(&.release)
        other.try(&.release)
      end

      it "zooms a take in playback order across disk pages without restarting the fades" do
        page = E::TakeStorage::PAGE
        storage = CountingStorage.new
        take = E::SoundTake.new(page * 12, storage: storage)
        take.append(Slice(Float32).new(page * 24) { |i| ((i % 101) - 50).to_f32 / 60_f32 })
        take.crop(A::StreamRegion.new(55, page * 11 + 20))
        take.toggle_reverse
        take.fades(300, 100)
        region = A::StreamRegion.new(page - 8, page + 40)
        wave = take.overview(region: region)
        wave.first.should eq(region.first)
        wave.limit.should eq(region.limit)
        pcm = Slice(Float32).new(96)
        take.source(region).render(pcm, A::SAMPLE_RATE).should eq(48)
        wave.peaks.should eq(Array(Float32).new(48) { |i| {pcm[2 * i].abs, pcm[2 * i + 1].abs}.max.to_f32 })
        before = storage.reads
        take.overview(region: A::StreamRegion.new(10, page * 10 + 5)).peaks.size.should eq(E::SoundWave::BINS)
        (storage.reads - before).should be <= 2
      ensure
        take.try(&.release)
      end

      it "keeps the zoomed sum faithful to phase cancellation and excludes peaks outside the view" do
        tracks = %w[music sfx].map { |bus| E::SoundTake.new(60_000, bus: bus) }
        tracks[0].append(Slice(Float32).new(120_000, 0.5_f32))
        pcm = Slice(Float32).new(120_000, -0.5_f32)
        pcm[200] = 0.5_f32
        pcm[8001] = -0.125_f32
        pcm[110_000] = 0.5_f32
        tracks[1].append(pcm)
        sum = E::StemSum.new(tracks.map(&.source))
        report = E::TakeAnalysis.measure(sum, E::JobProgress.new)
        index = report.sum_peaks || fail "Expected combined peaks"
        wide = index.overview(A::StreamRegion.new(101, 55_000)) { sum }
        wide.peaks.max.should eq(0.375_f32)
        detail = index.overview(A::StreamRegion.new(3998, 4002)) { sum }
        detail.peaks.should eq([0_f32, 0_f32, 0.375_f32, 0_f32])
      ensure
        tracks.try(&.each(&.release))
      end

      it "zooms and pans linked takes without moving the selection or changing playback coordinates" do
        SoundSpec.project do |editor, _, mode|
          tracks = %w[music sfx].map { |bus| E::SoundTake.new(16_000, bus: bus) }
          tracks.each { |track| track.append(Slice(Float32).new(32_000) { |i| (i // 2).to_f32 / 32_000_f32 }) }
          mode.monitor.takes = tracks
          state = -> { mode.mode_state["audition"]["recording"] }
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 900_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          drag = ->(start : Float32, stop : Float32) do
            bounds = find.call("take-waveform").bounds
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width * start, y)
            router.down
            router.move(bounds.x + bounds.width * stop, y)
            router.up
            editor.frame(1280_f32, 900_f32)
          end
          editor.run_command("sound.zoom_take").should be_false
          drag.call(0.25_f32, 0.5_f32)
          first = state.call["selection"]
          router.activate(find.call("zoom-take").entity).should be_true
          state.call["view"].should eq(first)
          editor.run_command("sound.next_stem").should be_true
          editor.run_command("sound.stem_sum").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["view"].should eq(first)
          editor.run_command("sound.pan_take_right").should be_true
          state.call["view"]["first"].as_i.should be_close(6000, 2)
          state.call["selection"].should eq(first)
          drag.call(0.75_f32, 0.25_f32)
          region = state.call["selection"]
          region["first"].as_i.should be_close(7000, 3)
          region["limit"].as_i.should be_close(9001, 3)
          mode.preview_take_selection(output: false)
          output = Slice(Float32).new(10)
          mode.monitor.output_mixer.render(output)
          output.first.should eq(region["first"].as_i.to_f32 / 16_000_f32)
          editor.run_command("sound.zoom_take").should be_true
          editor.run_command("sound.reverse_take").should be_true
          state.call["view"]["first"].should eq(16_000 - region["limit"].as_i)
          editor.run_command("sound.crop_take").should be_true
          state.call["view"].raw.should be_nil
          editor.run_command("sound.undo_take").should be_true
          state.call["view"].should eq(state.call["selection"])
          editor.run_command("sound.undo_take").should be_true
          state.call["view"].should eq(region)
          editor.run_command("sound.pan_take_left").should be_true
          editor.run_command("sound.fit_take").should be_true
          state.call["view"].raw.should be_nil
          state.call["selection"].should eq(region)
          editor.run_command("sound.redo_take").should be_true
        ensure
          router.try(&.close)
        end
      end

      it "measures the exported samples after fades and reversal and locates overflows in output order" do
        take = E::SoundTake.new(48_000)
        pcm = SoundSpec.stereo_tone(1, 997, 0.2, 0.1)
        pcm[0] = 3_f32
        pcm[8000] = 1.1_f32
        pcm[8001] = -1.4_f32
        take.append(pcm)
        take.toggle_reverse
        take.fades(70, 20)
        report = E::TakeAnalysis.measure(take.source, E::JobProgress.new)
        report.peak_frame.should eq(43_999)
        report.clipped_frames.should eq(1)
        io = IO::Memory.new
        take.encode(io, E::JobProgress.new)
        meter = E::SoundLoudness.new
        meter.process(A::Sound.decode(io.to_slice).samples)
        meter.finish
        report.reading.should eq(meter.reading)
      ensure
        take.try(&.release)
      end

      it "matches the selected stem, caps the loudest sibling and restores linked gain with history" do
        SoundSpec.project do |editor, _, mode|
          tracks = [E::SoundTake.new(48_000), E::SoundTake.new(48_000, bus: "music")]
          pcm = SoundSpec.stereo_tone(1, 997, 0.2, 0.2)
          pcm[12001] = 0.8_f32
          tracks.first.append(pcm)
          tracks.last.append(SoundSpec.stereo_tone(1, 997, 0.1, 0.1))
          mode.monitor.takes = tracks
          frame = editor.frame(1280_f32, 900_f32)
          frame.accessibility.any?(&.test_id.==("sound-measure-take")).should be_true
          state = -> { mode.mode_state["audition"]["recording"] }
          editor.run_command("sound.measure_take").should be_true
          editor.run_command("sound.discard_take").should be_false
          editor.run_command("sound.cancel_measurement").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["analysis"].raw.should be_nil
          editor.run_command("sound.measure_take").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["analysis"][1]["integrated_lufs"].as_f.should be_close(-20, 0.05)
          editor.run_command("sound.select_take_peak").should be_true
          state.call["selection"]["first"].as_i.should eq(3600)
          editor.run_command("sound.next_stem").should be_true
          editor.run_command("sound.match_loudness").should be_true
          SoundSpec.await_measurement(editor, mode)
          reports = state.call["analysis"]
          reports[0]["sample_peak_dbfs"].as_f.should be_close(-1, 0.001)
          reports[1]["sample_peak_dbfs"].as_f.should be_close(-19.062, 0.001)
          tracks.first.gain_db.should eq(tracks.last.gain_db)
          editor.run_command("sound.undo_take").should be_true
          state.call["analysis"].raw.should be_nil
          tracks.first.gain_db.should be_nil
          editor.run_command("sound.redo_take").should be_true
          tracks.last.gain_db.not_nil!.should be_close(0.9382, 0.001)
          editor.run_command("sound.crop_take").should be_true
          tracks.last.gain_db.should be_nil
        end
      end

      it "protects linked exports when only the sibling's reconstructed peak exceeds full scale" do
        SoundSpec.project do |editor, _, mode|
          reference = E::SoundTake.new(48_000)
          reference.append(SoundSpec.stereo_tone(1, 997, 0.1, 0.1))
          stem = E::SoundTake.new(48_000, bus: "music")
          pcm = Slice(Float32).new(96_000)
          pcm[8191] = pcm[8193] = 0.875_f32
          stem.append(pcm)
          mode.monitor.takes = [reference, stem]
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.measure_take").should be_true
          SoundSpec.await_measurement(editor, mode)
          state = -> { mode.mode_state["audition"]["recording"] }
          before = state.call["analysis"][1]
          before["clipped_frames"].as_i.should eq(0)
          before["sample_peak_dbfs"].as_f.should be < -1
          before["true_peak_dbtp"].as_f.should be > 0
          editor.run_command("sound.match_loudness").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["analysis"][1]["true_peak_dbtp"].as_f.should be_close(-1, 0.0001)
          reference.gain_db.not_nil!.should be < 0
          editor.run_command("sound.next_stem").should be_true
          editor.run_command("sound.select_true_peak").should be_true
          state.call["selection"]["first"].as_i.should eq(1695)
          io = IO::Memory.new
          stem.encode(io, E::JobProgress.new)
          samples = A::Sound.decode(io.to_slice).samples
          (samples[8191] * 0.77978515625 + samples[8193] * 0.465087890625).should be_close(10.0 ** -0.05, 0.000001)
        end
      end

      it "measures and matches the unclamped sum of exported stems, leaving out the recorded master" do
        SoundSpec.project do |editor, _, mode|
          tracks = [E::SoundTake.new(48_000), E::SoundTake.new(48_000, bus: "music"), E::SoundTake.new(48_000, bus: "sfx")]
          tracks.first.append(Slice(Float32).new(96_000, 0.25_f32))
          pcm = SoundSpec.stereo_tone(1, 997, 0.02, 0.02)
          pcm[8191] = pcm[8193] = 0.6_f32
          tracks[1].append(pcm)
          tracks[2].append(pcm)
          mode.monitor.takes = tracks
          frame = editor.frame(1280_f32, 900_f32)
          frame.accessibility.any?(&.test_id.==("sound-stem-sum")).should be_true
          state = -> { mode.mode_state["audition"]["recording"] }
          editor.run_command("sound.toggle_sum_stem").should be_false
          editor.run_command("sound.stem_sum").should be_true
          editor.run_command("sound.discard_take").should be_false
          SoundSpec.await_measurement(editor, mode)
          state.call["sum_indices"].as_a.map(&.as_i).should eq([1, 2])
          sum = state.call["stem_sum"]
          sum["sample_peak_dbfs"].as_f.should be_close(1.5836, 0.001)
          sum["over_frames"].as_i.should eq(2)
          sum["true_peak_dbtp"].as_f.should be > 3
          editor.run_command("sound.select_take_peak").should be_true
          state.call["selection"]["first"].as_i.should eq(1695)
          mode.preview_take(output: false)
          preview = Slice(Float32).new(9000)
          mode.monitor.output_mixer.render(preview)
          preview[10].should eq(2 * pcm[10])
          preview[8191].should eq(1_f32)
          editor.run_command("sound.match_loudness").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["stem_sum"]["true_peak_dbtp"].as_f.should be_close(-1, 0.0001)
          state.call["stem_sum"]["over_frames"].as_i.should eq(0)
          files = tracks[1..].map do |track|
            io = IO::Memory.new
            track.encode(io, E::JobProgress.new)
            A::Sound.decode(io.to_slice).samples
          end
          meter = E::SoundLoudness.new
          meter.process(Slice(Float32).new(96_000) { |i| files[0][i] + files[1][i] })
          meter.finish
          meter.reading.true_peak_dbtp.not_nil!.should be_close(-1, 0.0001)
          editor.run_command("sound.undo_take").should be_true
          state.call["stem_sum"].raw.should be_nil
          tracks.all?(&.gain_db.nil?).should be_true
        end
      end

      it "chooses contributors, sums opposite polarity in sync and leaves individual playback intact" do
        SoundSpec.project do |editor, _, mode|
          tracks = %w[return music sfx].map { |bus| E::SoundTake.new(4900, bus: bus) }
          tracks[0].append(Slice(Float32).new(9800, 0.5_f32))
          tracks[1].append(Slice(Float32).new(9800, 0.3_f32))
          tracks[2].append(Slice(Float32).new(9800, -0.3_f32))
          mode.monitor.takes = tracks
          editor.frame(1024_f32, 768_f32)
          state = -> { mode.mode_state["audition"]["recording"] }
          editor.run_command("sound.toggle_sum_stem").should be_true
          editor.run_command("sound.stem_sum").should be_true
          editor.run_command("sound.cancel_measurement").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["stem_sum"].raw.should be_nil
          editor.run_command("sound.stem_sum").should be_true
          SoundSpec.await_measurement(editor, mode)
          state.call["stem_sum"]["true_peak_dbtp"].raw.should be_nil
          editor.run_command("sound.select_take_peak").should be_false
          editor.run_command("sound.match_loudness").should be_false
          mode.preview_take(output: false, region: A::StreamRegion.new(4090, 4100), kind: :loop)
          output = Slice(Float32).new(126, 1_f32)
          mode.monitor.output_mixer.render(output)
          output.all?(&.zero?).should be_true
          editor.run_command("sound.stem_sum").should be_true
          mode.monitor.previewing_take?.should be_false
          mode.preview_take(output: false)
          mode.monitor.output_mixer.render(output)
          output.first.should eq(0.5_f32)
          editor.run_command("sound.discard_take").should be_true
          mode.monitor.takes = %w[a b].map do |bus|
            take = E::SoundTake.new(1, bus: bus)
            take.append(Slice[0_f32, 0_f32])
            take
          end
          state.call["sum_indices"].as_a.map(&.as_i).should eq([0, 1])
        end
      end

      it "saves a measured sum and a selected stem excerpt without consuming the edit" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[master music sfx].each do |name|
            mode.choose_item(name)
            editor.run_command("sound.arm_bus").should be_true
          end
          editor.run_command("sound.record_stems").should be_true
          mixer = mode.monitor.mixer
          mixer.gain(mixer.master, 0_f32)
          %w[music sfx].each do |name|
            bus = mode.monitor.buses[name]
            mixer.gain(bus, 1)
            mixer.play(A::Sound.new(Slice(Float32).new(20_000) { |i| i == 9001 ? 0.35_f32 : (i % 97) / 1000_f32 }), bus)
          end
          mixer.render(Slice(Float32).new(20_000))
          editor.run_command("sound.end_take").should be_true
          editor.run_command("sound.reverse_take").should be_true
          editor.run_command("sound.fade_in").should be_true
          editor.run_command("sound.next_stem").should be_true
          editor.run_command("sound.save_sum").should be_false
          editor.run_command("sound.save_take_range").should be_false
          editor.run_command("sound.stem_sum").should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.select_take_peak").should be_true
          state = -> { mode.mode_state["audition"]["recording"] }
          before = state.call
          name = before["name"].as_s
          mode.preview_take(output: false)
          output = Slice(Float32).new(20_000)
          mode.monitor.output_mixer.render(output)
          frame = editor.frame(1280_f32, 900_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-save-sum")).entity).should be_true
          editor.run_command("sound.discard_take").should be_false
          SoundSpec.await_copy(editor, session, mode)
          mode.clip.should eq("sound.#{name}_sum")
          A::Sound.load(session.database.source(mode.clip.not_nil!)).samples.should eq(output)
          state.call["stem_sum"].should eq(before["stem_sum"])
          state.call["selection"].should eq(before["selection"])
          first = before["selection"]["first"].as_i
          limit = before["selection"]["limit"].as_i
          editor.run_command("sound.save_take_range").should be_true
          SoundSpec.await_copy(editor, session, mode)
          mode.clip.should eq("sound.#{name}_sum_#{first}-#{limit}")
          A::Sound.load(session.database.source(mode.clip.not_nil!)).samples.should eq(output[2 * first, 2 * (limit - first)])
          editor.run_command("sound.stem_sum").should be_true
          mode.preview_take_selection(output: false)
          excerpt = Slice(Float32).new(2 * (limit - first))
          mode.monitor.output_mixer.render(excerpt)
          editor.run_command("sound.save_take_range").should be_true
          SoundSpec.await_copy(editor, session, mode)
          mode.clip.should eq("sound.#{name}_2_music_#{first}-#{limit}")
          A::Sound.load(session.database.source(mode.clip.not_nil!)).samples.should eq(excerpt)
          state.call["stems"].should eq(before["stems"])
          editor.run_command("sound.undo_take").should be_true
          state.call["fade_in_ms"].as_i.should eq(0)
        ensure
          router.try(&.close)
        end
      end

      it "can copy a clean passage even when a later block of the sum would clip" do
        tracks = %w[a b].map do |name|
          take = E::SoundTake.new(5000, bus: name)
          samples = Slice(Float32).new(10_000, 0.25_f32)
          samples[9999] = 0.75_f32
          take.append(samples)
          take
        end
        sum = E::StemSum.new(tracks.map(&.source))
        expect_raises(ArgumentError, /clips/) { sum.encode(IO::Memory.new, E::JobProgress.new) }
        selection = A::StreamRegion.new(42, 4999)
        clean = E::StemSum.new(tracks.map(&.source(selection)))
        io = IO::Memory.new
        clean.encode(io, E::JobProgress.new)
        A::Sound.decode(io.to_slice).samples.should eq(Slice(Float32).new(9914, 0.5_f32))
      ensure
        tracks.try(&.each(&.release))
      end

      it "fits a short overloaded sum before export and retains it on cancellation or collision" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[music sfx].each do |name|
            mode.choose_item(name)
            editor.run_command("sound.arm_bus").should be_true
          end
          editor.run_command("sound.record_stems").should be_true
          mixer = mode.monitor.mixer
          %w[music sfx].each do |name|
            bus = mode.monitor.buses[name]
            mixer.gain(bus, 1)
            mixer.play(A::Sound.new(Slice(Float32).new(256, 0.8_f32)), bus)
          end
          mixer.render(Slice(Float32).new(256))
          editor.run_command("sound.end_take").should be_true
          editor.run_command("sound.stem_sum").should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.save_sum").should be_false
          editor.run_command("sound.match_loudness").should be_false
          editor.run_command("sound.fit_sum_peaks").should be_true
          SoundSpec.await_measurement(editor, mode)
          state = -> { mode.mode_state["audition"]["recording"] }
          before = state.call
          before["stem_sum"]["true_peak_dbtp"].as_f.should be_close(-1, 0.0001)
          path = session.project.local_asset_path("audio/#{before["name"]}_sum.wav")
          editor.run_command("sound.save_sum").should be_true
          editor.job_runner.cancel(state.call["job"].as_i64.to_u64).should be_true
          editor.job_runner.wait(5.seconds).should be_true
          File.exists?(path).should be_false
          editor.run_command("sound.save_sum").should be_true
          File.write(path, "other audio")
          editor.job_runner.wait(5.seconds).should be_true
          File.read(path).should eq("other audio")
          state.call.should eq(before)
          editor.run_command("sound.undo_take").should be_true
          mixer.takes.all?(&.gain_db.nil?).should be_true
        end
      end

      it "requires headroom on clipped audio and accepts a custom target after normalization" do
        SoundSpec.project do |editor, _, mode|
          take = E::SoundTake.new(48_000)
          take.append(SoundSpec.stereo_tone(1, 997, 1.2, 1.2))
          mode.monitor.take = take
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1024_f32, 768_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          router.activate(find.call("measure-take")).should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.match_loudness").should be_false
          editor.run_command("sound.normalize_take").should be_true
          router.activate(find.call("measure-take")).should be_true
          SoundSpec.await_measurement(editor, mode)
          ["1", "-23.5"].each do |value|
            router.focus_entity(find.call("take-target")).should be_true
            router.text_command(:select_all)
            router.text_input(value).should be_true
            router.activate(find.call("match-loudness")).should be_true
            take.gain_db.should be_nil if value == "1"
          end
          SoundSpec.await_measurement(editor, mode)
          take.normalize?.should be_false
          state = mode.mode_state["audition"]["recording"]
          state["analysis"][0]["integrated_lufs"].as_f.should be_close(-23.5, 0.001)
          editor.run_command("sound.reset_take_gain").should be_true
          take.output_gain_db.should eq(0)
          editor.run_command("sound.undo_take").should be_true
          editor.run_command("sound.undo_take").should be_true
          take.normalize?.should be_true
        end
      end

      it "matches a full take to target, then refuses short ranges and silence" do
        SoundSpec.project do |editor, _, mode|
          take = E::SoundTake.new(48_000)
          take.append(SoundSpec.stereo_tone(1, 997, 0.1, 0.1))
          mode.monitor.takes = [take]
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.measure_take").should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.match_loudness").should be_true
          SoundSpec.await_measurement(editor, mode)
          io = IO::Memory.new
          take.encode(io, E::JobProgress.new)
          meter = E::SoundLoudness.new
          meter.process(A::Sound.decode(io.to_slice).samples)
          meter.reading.integrated_lufs.not_nil!.should be_close(-16, 0.001)
          editor.run_command("sound.select_take_peak").should be_true
          editor.run_command("sound.crop_take").should be_true
          editor.run_command("sound.measure_take").should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.match_loudness").should be_false
          editor.run_command("sound.discard_take").should be_true
          silent = E::SoundTake.new(48_000)
          silent.append(Slice(Float32).new(96_000))
          mode.monitor.takes = [silent]
          editor.run_command("sound.measure_take").should be_true
          SoundSpec.await_measurement(editor, mode)
          editor.run_command("sound.select_take_peak").should be_false
          editor.run_command("sound.match_loudness").should be_false
        end
      end

      it "keeps rendering during a blocked scratch write and drains all pages before editing" do
        SoundSpec.project do |editor, _, mode|
          storage = PausedStorage.new
          take = E::SoundTake.new(storage: storage)
          mode.monitor.take = take
          mixer = mode.monitor.mixer
          mixer.buffer_recording(pages_per_track: 4)
          take.observe_output(A::PlaybackStats.new(100_u64, 40_u64), reset: true)
          page = E::TakeStorage::PAGE
          samples = Slice(Float32).new(6 * page + 8) { |i| ((i % 67) - 33) / 40_f32 }
          mixer.play(A::Sound.new(samples))
          mixer.render(Slice(Float32).new(2 * page + 2))
          SoundSpec.wait_for_write(storage)
          mixer.render(Slice(Float32).new(4 * page + 6))
          take.frames.should eq(samples.size // 2)
          take.observe_output(A::PlaybackStats.new(200_u64, 45_u64))
          editor.run_command("sound.end_take").should be_true
          state = mode.mode_state["audition"]["recording"]
          state["finishing"].as_bool.should be_true
          state["pending_pages"].as_i.should eq(3)
          state["capacity_pages"].as_i.should eq(4)
          state["underrun_frames"].as_i.should eq(5)
          editor.run_command("sound.save_take").should be_false
          editor.run_command("sound.reverse_take").should be_false
          storage.resume.send(nil)
          SoundSpec.await_recording(editor, mode)
          take.storage_error.should be_nil
          drained = mode.mode_state["audition"]["recording"]
          drained["pending_pages"].as_i.should eq(0)
          drained["peak_pending_pages"].as_i.should eq(3)
          copy = Slice(Float32).new(samples.size)
          take.source.render(copy, A::SAMPLE_RATE).should eq(samples.size // 2)
          copy.should eq(samples)
          editor.run_command("sound.discard_take").should be_true
        ensure
          storage.try(&.resume.close)
        end
      end

      it "stops linked live tracks on queue saturation without overwriting the stalled page" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 820_f32)
          storage = PausedStorage.new
          master = E::SoundTake.new
          stem = E::SoundTake.new(bus: "music", storage: storage)
          mode.monitor.takes = [master, stem]
          mixer = mode.monitor.mixer
          mixer.buffer_recording(pages_per_track: 1)
          page = E::TakeStorage::PAGE
          samples = Slice(Float32).new(4 * page + 2) { |i| i < page * 2 ? 0.25_f32 : 0.75_f32 }
          mixer.gain(mode.monitor.buses["music"], 1)
          mixer.play(A::Sound.new(samples), mode.monitor.buses["music"])
          mixer.render(Slice(Float32).new(page * 2 + 2))
          SoundSpec.wait_for_write(storage)
          mixer.render(Slice(Float32).new(page * 2))
          master.active?.should be_false
          storage.resume.send(nil)
          SoundSpec.await_recording(editor, mode)
          mixer.takes.each do |track|
            track.frames.should eq(2 * page)
            track.storage_error.to_s.should contain("could not keep up")
            copy = Slice(Float32).new(page * 4)
            track.source.render(copy, A::SAMPLE_RATE)
            copy.should eq(samples[0, page * 4])
          end
        ensure
          storage.try(&.resume.close)
        end
      end

      it "keeps queued pages readable if the background write fails after end take" do
        SoundSpec.project do |editor, _, mode|
          storage = PausedStorage.new(File.tempname("unavailable"))
          take = E::SoundTake.new(storage: storage)
          mode.monitor.take = take
          mixer = mode.monitor.mixer
          mixer.buffer_recording
          samples = Slice(Float32).new(E::TakeStorage::PAGE * 4 + 12) { |i| i.even? ? 0.25_f32 : -0.125_f32 }
          mixer.play(A::Sound.new(samples))
          mixer.render(Slice(Float32).new(samples.size))
          SoundSpec.wait_for_write(storage)
          editor.run_command("sound.end_take").should be_true
          storage.resume.send(nil)
          SoundSpec.await_recording(editor, mode)
          take.storage_error.should_not be_nil
          recovered = IO::Memory.new
          take.encode(recovered, E::JobProgress.new)
          A::Sound.decode(recovered.to_slice).samples.should eq(samples)
        ensure
          storage.try(&.resume.close)
        end
      end

      it "records beyond the PCM preload ceiling and imports a streamable WAV through the Sound editor" do
        SoundSpec.project do |editor, session, mode|
          editor.run_command("sound.record_mix").should be_true
          take = mode.monitor.mixer.takes.first
          second = Slice(Float32).new(A::SAMPLE_RATE * 2)
          60.times { take.append(second) }
          take.active?.should be_true
          take.append(Slice[0.75_f32, -0.375_f32])
          editor.run_command("sound.end_take").should be_true
          state = mode.mode_state["audition"]["recording"]
          state["frames"].as_i.should eq(2_880_001)
          state["max_frames"].as_i.should eq(A::SAMPLE_RATE * 60 * 30)
          take.overview.peaks.last.should eq(0.75_f32)
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 30.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Long take import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          mode.clip.should eq("sound.#{state["name"]}")
          editor.run_command("sound.waveform").should be_true
          wave = SoundSpec.await_wave(editor, mode)
          wave["frames"].as_i.should eq(2_880_001)
          mode.select_region(2_879_999, 2_880_001)
          editor.run_command("sound.edit_clip").should be_true
          SoundSpec.await_extract(editor, mode)
          frames = Slice(Float32).new(4)
          mode.monitor.mixer.takes.first.source.render(frames, A::SAMPLE_RATE).should eq(2)
          frames.should eq(Slice[0_f32, 0_f32, 0.75_f32, -0.375_f32])
        end
      end

      it "reads both directions across page boundaries and removes scratch audio on discard or workspace close" do
        dir = File.tempname("take-pages")
        Dir.mkdir_p(dir)
        page = E::TakeStorage::PAGE
        samples = Slice(Float32).new(4 * page + 18) { |i| ((i % 71) - 35) / 40_f32 }
        SoundSpec.project do |editor, _, mode|
          2.times do |pass|
            take = E::SoundTake.new(samples.size // 2, storage: E::TakeStorage.new(dir))
            mode.monitor.take = take
            take.append(samples[0, 38])
            take.append(samples[38..])
            Dir.children(dir).size.should eq(1)
            take.crop(A::StreamRegion.new(page - 6, 2 * page + 5))
            direct = take.source
            take.toggle_reverse
            reverse = take.source
            a = Slice(Float32).new(2 * (page + 11))
            b = Slice(Float32).new(a.size)
            direct.render(a[0, 24], A::SAMPLE_RATE)
            reverse.render(b[0, 24], A::SAMPLE_RATE)
            direct.render(a[24..], A::SAMPLE_RATE)
            reverse.render(b[24..], A::SAMPLE_RATE)
            a.should eq(samples[2 * (page - 6), a.size])
            (page + 11).times { |i| b[2 * i, 2].should eq(a[a.size - 2 * i - 2, 2]) }
            if pass == 0
              editor.run_command("sound.discard_take").should be_true
              Dir.children(dir).should be_empty
            end
          end
          editor.run_command("workspace.mode.scenes")
        end
        Dir.children(dir).should be_empty
      ensure
        FileUtils.rm_rf(dir) if dir
      end

      it "stops every stem at the last recoverable frame on scratch storage failure" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 820_f32)
          page = E::TakeStorage::PAGE
          master = E::SoundTake.new
          stem = E::SoundTake.new(bus: "music", storage: E::TakeStorage.new(File.tempname("missing-dir")))
          mode.monitor.takes = [master, stem]
          mixer = mode.monitor.mixer
          mixer.gain(mode.monitor.buses["music"], 1)
          samples = Slice(Float32).new((page + 10) * 2, 0.25_f32)
          samples[page * 2] = 0.9_f32
          mixer.play(A::Sound.new(samples), mode.monitor.buses["music"])
          mixer.render(Slice(Float32).new(samples.size))
          mixer.takes.each do |take|
            take.active?.should be_false
            take.storage_error.should_not be_nil
            take.frames.should eq(page)
            take.peak.should be_close(0.25, 0.0001)
            out_frames = Slice(Float32).new(samples.size)
            take.source.render(out_frames, A::SAMPLE_RATE).should eq(page)
            out_frames[0, page * 2].should eq(samples[0, page * 2])
          end
          mode.mode_state["audition"]["recording"]["storage_error"].as_s.should_not be_empty
          editor.run_command("sound.discard_take").should be_true
        end
      end

      it "previews a range in output order with the original fade envelope" do
        take = E::SoundTake.new(97)
        take.append(Slice(Float32).new(194) { |i| i / 200_f32 })
        take.toggle_reverse
        take.fades(1, 1)
        full = Slice(Float32).new(194)
        take.source.render(full, A::SAMPLE_RATE)
        part = take.source(A::StreamRegion.new(12, 33))
        part.frames.should eq(21)
        output = Slice(Float32).new(100)
        part.render(output[0, 6], A::SAMPLE_RATE).should eq(3)
        part.render(output[6..], A::SAMPLE_RATE).should eq(18)
        part.finished?.should be_true
        output[0, 42].should eq(full[24, 42])
        expect_raises(ArgumentError) { take.source(A::StreamRegion.new(1, 98)) }
      end

      it "repeats exactly the edited range across arbitrary render blocks and wraps the heard position" do
        take = E::SoundTake.new(100)
        take.append(Slice(Float32).new(200) { |i| i / 200_f32 })
        take.toggle_reverse
        take.fades(1, 1)
        full = Slice(Float32).new(200)
        take.source.render(full, A::SAMPLE_RATE)
        monitor = E::SoundMonitor.new
        monitor.take = take
        monitor.preview_take(region: A::StreamRegion.new(31, 38), kind: :loop)
        monitor.take_position.should eq(31)
        output = Slice(Float32).new(104)
        monitor.output_mixer.render(output[0, 10])
        monitor.output_mixer.render(output[10..])
        52.times { |i| output[i * 2, 2].should eq(full[(31 + i % 7) * 2, 2]) }
        monitor.take_position.should eq(34)
        monitor.stop
        monitor.take_position.should be_nil
        take.source.frames.should eq(100)
      ensure
        monitor.try(&.close)
        take.try(&.release)
      end

      it "wraps a disk-backed loop in the middle of a buffer without losing a sample" do
        frames = E::TakeStorage::PAGE * 3
        take = E::SoundTake.new(frames)
        pcm = Slice(Float32).new(frames * 2) { |i| (i % 97) / 100_f32 }
        take.append(pcm)
        first = 89
        length = frames - first - 211
        preview = E::TakePreview.new(take.source(A::StreamRegion.new(first, first + length)), :loop)
        output = Slice(Float32).new(frames * 4)
        preview.render(output, A::SAMPLE_RATE).should eq(frames * 2)
        2.times { |i| output[i * length * 2, length * 2].should eq(pcm[first * 2, length * 2]) }
        output[length * 4..].should eq(pcm[first * 2, (frames - length) * 4])
        preview.finished?.should be_false
      ensure
        take.try(&.release)
      end

      it "reads a short loop crossing a page boundary only once" do
        storage = CountingStorage.new
        edge = E::TakeStorage::PAGE
        take = E::SoundTake.new(edge * 3, storage: storage)
        pcm = Slice(Float32).new(edge * 6)
        pcm[edge * 2 - 2] = 0.25_f32
        pcm[edge * 2 + 1] = -0.5_f32
        take.append(pcm)
        preview = E::TakePreview.new(take.source(A::StreamRegion.new(edge - 1, edge + 1)), :loop)
        output = Slice(Float32).new(4100)
        2.times { |i| preview.render(output[i * 2050, 2050], A::SAMPLE_RATE).should eq(1025) }
        storage.reads.should eq(2)
        output[0, 4].should eq(Slice[0.25_f32, 0_f32, 0_f32, -0.5_f32])
        output[2050, 4].should eq(Slice[0_f32, -0.5_f32, 0.25_f32, 0_f32])
        preview.finished?.should be_false
      ensure
        take.try(&.release)
      end

      it "keeps an exact match and bounds the search on reversed and tiny ranges" do
        take = E::SoundTake.new(4000)
        take.append(Slice(Float32).new(8000) { |i| ::Math.sin((i // 2) * 2 * ::Math::PI / 1000).to_f32 })
        take.toggle_reverse
        span = A::StreamRegion.new(80, 3050)
        match = E::TakeLoop.match_end([take], span)
        match.first.should eq(80)
        match.limit.should eq(3080)
        E::TakeLoop.match_end([take], match).should eq(match)
        tiny = A::StreamRegion.new(8, 9)
        E::TakeLoop.match_end([take], tiny).should eq(tiny)
      ensure
        take.try(&.release)
      end

      it "auditions just the tail and head across one join without playing the middle or adding a gap" do
        take = E::SoundTake.new(60_000)
        take.append(Slice(Float32).new(120_000) { |i| i / 120_000_f32 })
        preview = E::TakePreview.new(take.source(A::StreamRegion.new(100, 59_900)), :join)
        preview.position(0_i64).should eq(35_900)
        preview.position(23_999_i64).should eq(59_899)
        preview.position(24_000_i64).should eq(100)
        output = Slice(Float32).new(98_000)
        preview.render(output, A::SAMPLE_RATE).should eq(48_000)
        output[47_998, 4].should eq(Slice[119798 / 120_000_f32, 119799 / 120_000_f32, 200 / 120_000_f32, 201 / 120_000_f32])
        preview.finished?.should be_true
        preview.render(output, A::SAMPLE_RATE).should eq(0)
        short = E::TakePreview.new(take.source(A::StreamRegion.new(10, 11)), :join)
        short.render(output, A::SAMPLE_RATE).should eq(2)
        output[0, 2].should eq(output[2, 2])
      ensure
        take.try(&.release)
      end

      it "matches a common loop end using both channels of every stem, with selection undo and crop" do
        SoundSpec.project do |editor, _, mode|
          tracks = [E::SoundTake.new(4300), E::SoundTake.new(4300, bus: "music")]
          tracks[0].append(Slice(Float32).new(8600, 0.1_f32))
          # Only the right channel on the second stem has a discontinuity.
          tracks[1].append(Slice(Float32).new(8600) { |i| i.even? ? 0_f32 : ::Math.sin((i // 2) * 2 * ::Math::PI / 1000).to_f32 })
          mode.monitor.takes = tracks
          frame = editor.frame(1280_f32, 900_f32)
          %w[loop-take preview-join match-loop].each do |id|
            frame.accessibility.any?(&.test_id.==("sound-#{id}")).should be_true
          end
          editor.run_command("sound.match_loop").should be_true
          state = -> { mode.mode_state["audition"]["recording"] }
          state.call["selection"]["first"].as_i.should eq(0)
          state.call["selection"]["limit"].as_i.should eq(4000)
          editor.run_command("sound.undo_take").should be_true
          state.call["selection"].raw.should be_nil
          editor.run_command("sound.redo_take").should be_true
          mode.preview_take(output: false, kind: :loop, region: A::StreamRegion.new(0, 4000))
          state.call["preview_kind"].as_s.should eq("loop")
          editor.run_command("sound.crop_take").should be_true
          tracks.map(&.range).should eq([{0, 4000}, {0, 4000}])
          state.call["preview_kind"].raw.should be_nil
        end
      end

      it "crossfades a fixed length loop from preceding audio before normalization, preview and export" do
        take = E::SoundTake.new(12)
        pcm = Slice(Float32).new(24)
        pcm[6] = 0.75_f32
        pcm[7] = -0.375_f32
        pcm[18] = 0.5_f32
        pcm[21] = 0.25_f32
        pcm[22] = 1_f32
        take.append(pcm)
        original = take.edit
        take.fades(5, 5)
        # Output frames 5..7 blend source frames 9..11 into 1..3.
        span = A::StreamRegion.new(4, 12)
        take.apply_blend(take.prepare_blend(span, 3))
        take.range.should eq({4, 12})
        take.range_peak.should eq(0.75_f32)
        take.overview(8).peaks.last.should eq(0.75_f32)
        take.fade_in_ms.should eq(0)
        take.fade_out_ms.should eq(0)
        clip = Slice(Float32).new(16)
        take.source.render(clip, A::SAMPLE_RATE).should eq(8)
        clip[10..].should eq(Slice[0.5_f32, 0_f32, 0_f32, 0.125_f32, 0.75_f32, -0.375_f32])
        take.toggle_normalize
        take.toggle_reverse
        part = take.source(A::StreamRegion.new(0, 3))
        io = IO::Memory.new
        take.encode(io, E::JobProgress.new)
        saved = A::Sound.decode(io.to_slice)
        saved.frames.should eq(8)
        saved.samples[0].should be_close(0.89125, 0.00001)
        take.restore(original)
        take.range.should eq({0, 12})
        part.render(clip, A::SAMPLE_RATE).should eq(3)
        clip[0, 6].should eq(saved.samples[0, 6])
      ensure
        take.try(&.release)
      end

      it "reads a half-second crossfade once from separated disk windows and exports the same join" do
        storage = CountingStorage.new
        take = E::SoundTake.new(144_000, storage: storage)
        pcm = Slice(Float32).new(288_000) { |i| i.even? ? i / 288_000_f32 : -0.25_f32 }
        take.append(pcm)
        span = A::StreamRegion.new(24_000, 120_000)
        take.blend_limit(span).should eq(24_000)
        take.apply_blend(take.prepare_blend(span, 24_000))
        storage.reads.should eq(7)
        preview = E::TakePreview.new(take.source, :join)
        audio = Slice(Float32).new(96_000)
        preview.render(audio, A::SAMPLE_RATE).should eq(48_000)
        audio[47_998, 4].should eq(pcm[47_998, 4])
        audio[1].should eq(-0.25_f32)
        audio[24_001].should eq(-0.25_f32)
        io = IO::Memory.new
        take.encode(io, E::JobProgress.new)
        saved = A::Sound.decode(io.to_slice)
        saved.frames.should eq(96_000)
        saved.samples[144_000, 48_000].should eq(audio[0, 48_000])
        saved.samples[0, 48_000].should eq(audio[48_000, 48_000])
      ensure
        take.try(&.release)
      end

      it "keeps reversed crossfades inside prior crop boundaries" do
        take = E::SoundTake.new(32)
        pcm = Slice(Float32).new(64) { |i| i / 64_f32 }
        take.append(pcm)
        take.crop(A::StreamRegion.new(3, 25))
        take.toggle_reverse
        span = A::StreamRegion.new(0, 16)
        expect_raises(ArgumentError) { take.prepare_blend(span, 7) }
        take.apply_blend(take.prepare_blend(span, 6))
        take.range.should eq({9, 25})
        output = Slice(Float32).new(32)
        take.source.render(output, A::SAMPLE_RATE)
        output[0, 2].should eq(pcm[16, 2])
        output[10, 22].should eq(Slice(Float32).new(22) { |i| pcm[(19 - i // 2) * 2 + i % 2] })
        take.toggle_reverse
        take.source.render(output, A::SAMPLE_RATE)
        output[0, 2].should eq(pcm[18, 2])
        output[30, 2].should eq(pcm[16, 2])
      ensure
        take.try(&.release)
      end

      it "sets a frame-exact crossfade in the editor, borrowing audio after the selection" do
        SoundSpec.project do |editor, _, mode|
          take = E::SoundTake.new(1200)
          pcm = Slice(Float32).new(2400) { |i| i / 2400_f32 }
          take.append(pcm)
          mode.monitor.take = take
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1024_f32, 768_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          change = ->(field : String, value : String) do
            router.focus_entity(find.call(field)).should be_true
            router.text_command(:select_all)
            router.text_input(value).should be_true
          end
          router.activate(find.call("take-frames")).should be_true
          change.call("take-out", "1000")
          router.activate(find.call("set-take-range")).should be_true
          editor.run_command("sound.overlap_loop").should be_false
          router.activate(find.call("blend-loop")).should be_true
          change.call("take-blend", "201")
          router.activate(find.call("apply-blend")).should be_true
          take.crossfade.should be_nil
          change.call("take-blend", "96")
          router.activate(find.call("apply-blend")).should be_true
          take.crossfade.should eq({frames: 96, edge: "start"})
          take.range.should eq({0, 1000})
          pair = Slice(Float32).new(2)
          take.source.render(pair, A::SAMPLE_RATE)
          pair.should eq(pcm[2000, 2])
          editor.run_command("sound.undo_take").should be_true
          mode.mode_state["audition"]["recording"]["selection"]["limit"].as_i.should eq(1000)
          editor.run_command("sound.crossfade_loop").should be_true
          take.crossfade.should eq({frames: 200, edge: "start"})
          editor.run_command("sound.trim_take").should be_true
          take.crossfade.should be_nil
          editor.run_command("sound.undo_take").should be_true
          take.crossfade.should eq({frames: 200, edge: "start"})
        ensure
          router.try(&.close)
        end
      end

      it "overlaps whole stems together with a single undo and keeps edits bounded" do
        SoundSpec.project do |editor, _, mode|
          tracks = [E::SoundTake.new(4000), E::SoundTake.new(4000, bus: "music")]
          tracks.each_with_index do |track, index|
            pcm = Slice(Float32).new(8000, 0.2_f32)
            pcm[958] = 0.75_f32 / (index + 1)
            pcm[7998] = 1_f32
            track.append(pcm)
          end
          mode.monitor.takes = tracks
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.normalize_take").should be_true
          editor.run_command("sound.crossfade_loop").should be_false
          editor.run_command("sound.overlap_loop").should be_true
          state = -> { mode.mode_state["audition"]["recording"] }
          state.call["crossfade"]["frames"].as_i.should eq(480)
          state.call["crossfade"]["edge"].as_s.should eq("end")
          tracks.each_with_index do |track, index|
            track.range.should eq({480, 4000})
            pair = Slice(Float32).new(2)
            track.source(A::StreamRegion.new(3519, 3520)).render(pair, A::SAMPLE_RATE)
            pair[0].should be_close(0.89125 / (index + 1), 0.00001)
          end
          editor.run_command("sound.overlap_loop").should be_false
          editor.run_command("sound.undo_take").should be_true
          tracks.map(&.range).should eq([{0, 4000}, {0, 4000}])
          state.call["crossfade"].raw.should be_nil
          editor.run_command("sound.redo_take").should be_true
          tracks.map(&.range_peak).should eq([0.75_f32, 0.375_f32])
          editor.run_command("sound.reverse_take").should be_true
          state.call["crossfade"]["edge"].as_s.should eq("start")
        end
      end

      it "drags a take range independently of the pinned clip and undoes linked crops in playback order" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[music sfx].each do |bus|
            mode.choose_item(bus)
            editor.run_command("sound.arm_bus")
          end
          editor.run_command("sound.record_stems").should be_true
          tracks = mode.monitor.mixer.takes
          tracks.each_with_index do |track, index|
            pcm = Slice(Float32).new(8192)
            pcm[0] = 1_f32
            pcm[6000] = 0.5_f32 / (index + 1)
            track.append(pcm)
          end
          editor.run_command("sound.end_take")
          editor.run_command("sound.reverse_take")
          editor.run_command("sound.normalize_take")
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 900_f32)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-take-waveform")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + bounds.width * 0.5_f32, y)
          router.down
          router.move(bounds.x + bounds.width * 0.125_f32, y)
          router.up
          editor.frame(1280_f32, 900_f32)
          region = mode.mode_state["audition"]["recording"]["selection"]
          region["first"].as_i.should be_close(512, 1)
          region["limit"].as_i.should be_close(2049, 1)
          mode.mode_state["audition"]["region"].raw.should be_nil
          editor.run_command("sound.next_stem").should be_true
          mode.preview_take_selection(output: false)
          output = Slice(Float32).new(4096)
          mode.monitor.output_mixer.render(output)
          output.max.should be_close(0.22281, 0.0001)
          editor.run_command("sound.crop_take").should be_true
          mode.monitor.previewing_take?.should be_false
          expected = {4096 - region["limit"].as_i, 4096 - region["first"].as_i}
          tracks.map(&.range).should eq([expected, expected])
          tracks[1].source.render(output, A::SAMPLE_RATE).should eq(expected[1] - expected[0])
          output.max.should be_close(0.445625, 0.0001)
          editor.run_command("sound.undo_take").should be_true
          tracks.map(&.range).should eq([{0, 4096}, {0, 4096}])
          mode.mode_state["audition"]["recording"]["selection"].should eq(region)
          editor.run_command("sound.redo_take").should be_true
          tracks.map(&.range).should eq([expected, expected])
          editor.run_command("sound.undo_take").should be_true
          editor.run_command("sound.fade_in").should be_true
          editor.run_command("sound.redo_take").should be_false
          editor.run_command("sound.discard_take").should be_true
          editor.run_command("sound.record_mix")
          mode.monitor.mixer.render(Slice(Float32).new(20))
          editor.run_command("sound.end_take")
          editor.run_command("sound.undo_take").should be_false
          editor.run_command("sound.crop_take").should be_false
        ensure
          router.try(&.close)
        end
      end

      it "sets exact frame bounds and saves only the cropped samples of a clip copy" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)
          mode.select_region(100, 1900)
          editor.run_command("sound.edit_clip")
          state = SoundSpec.await_extract(editor, mode)
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1024_f32, 768_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          change = ->(field : String, value : String) do
            router.focus_entity(find.call(field)).should be_true
            router.text_command(:select_all)
            router.text_input(value).should be_true
          end
          router.activate(find.call("take-frames")).should be_true
          change.call("take-out", "1801")
          router.activate(find.call("set-take-range")).should be_true
          editor.run_command("sound.crop_take").should be_false
          change.call("take-in", "97")
          change.call("take-out", "418")
          router.activate(find.call("set-take-range")).should be_true
          editor.run_command("sound.reverse_take").should be_true
          selection = mode.mode_state["audition"]["recording"]["selection"]
          selection["first"].as_i.should eq(1382)
          selection["limit"].as_i.should eq(1703)
          router.activate(find.call("crop-take")).should be_true
          take = mode.monitor.mixer.takes.first
          take.range.should eq({97, 418})
          mode.mode_state["audition"]["region"]["first"].as_i.should eq(100)
          source = A::Sound.load(session.database.source("tap")).samples
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Cropped take import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1024_f32, 768_f32)
            sleep 5.milliseconds
          end
          saved = A::Sound.load(session.database.source("sound.#{state["name"]}")).samples
          saved.size.should eq(642)
          321.times { |i| saved[i * 2, 2].should eq(source[(517 - i) * 2, 2]) }
        ensure
          router.try(&.close)
        end
      end

      it "keeps trim margins inside a crop and excludes peaks across partial block edges" do
        take = E::SoundTake.new(3000)
        samples = Slice(Float32).new(6000)
        samples[240] = 1_f32
        samples[2049] = -0.5_f32
        samples[5400] = 1_f32
        take.append(samples)
        take.crop(A::StreamRegion.new(121, 2700))
        take.range_peak.should eq(0.5_f32)
        take.toggle_trim
        take.range.should eq({544, 1505})
        take.overview.peaks.max.should eq(0.5_f32)
        take.crop(A::StreamRegion.new(481, 961))
        take.range.should eq({1025, 1505})
        take.toggle_trim
        take.range.should eq({1025, 1505})
        take.overview.peaks.max.should eq(0)
      end

      it "extracts exact frames from sequential audio and reverses frames without swapping channels" do
        wav = A::Recording.new(48_000, 2)
        wav.append(Slice[0.9_f32, 0.9_f32, 0.25_f32, -0.25_f32, 0.5_f32, 0.125_f32, 0.8_f32, 0.8_f32])
        io = IO::Memory.new
        wav.write_wav(io, bits: 32)
        source = Garnet::Content::MemorySource.new(io.to_slice)
        progress = E::JobProgress.new
        take = E::SoundWave.extract(source, "voice", A::StreamRegion.new(1, 3), progress)
        take.frames.should eq(2)
        take.peak.should eq(0.5_f32)
        original = take.source
        take.toggle_reverse
        buffer = Slice(Float32).new(4)
        take.source.render(buffer, A::SAMPLE_RATE).should eq(2)
        buffer.should eq(Slice[0.5_f32, 0.125_f32, 0.25_f32, -0.25_f32])
        original.render(buffer, A::SAMPLE_RATE).should eq(2)
        buffer.should eq(Slice[0.25_f32, -0.25_f32, 0.5_f32, 0.125_f32])
        expect_raises(ArgumentError, "Selection past end of clip") do
          E::SoundWave.extract(source, "voice", A::StreamRegion.new(3, 5), progress)
        end
        expect_raises(ArgumentError, "Select up to 30 minutes to edit") do
          E::SoundWave.extract(source, "voice", A::StreamRegion.new(0, E::SoundTake::LIMIT + 1), progress)
        end
      end

      it "renders overlapping fades in output order across uneven blocks and restores the original" do
        take = E::SoundTake.new(97)
        samples = Slice(Float32).new(194) { |i| i.even? ? 0.5_f32 : -0.25_f32 }
        take.append(samples)
        take.fades(1, 2)
        stream = take.source
        output = Slice(Float32).new(194)
        stream.render(output[0, 42], A::SAMPLE_RATE).should eq(21)
        stream.render(output[42..], A::SAMPLE_RATE).should eq(76)
        stream.finished?.should be_true
        output.first.should eq(0)
        output[48].should eq(0.1875_f32)
        output[97].should eq(-0.125_f32)
        output.last.should eq(0)
        take.fades(0, 0)
        take.source.render(output, A::SAMPLE_RATE)
        output.should eq(samples)
      end

      it "edits a late region in a long stream, previews dry and saves the same samples without modifying the source" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          mode.open_asset("long")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)
          original = File.join(session.database.root, "audio/long.wav")
          bytes = File.read(original)
          mode.select_region(2_880_000, 2_881_024)
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-edit-clip")).entity).should be_true
          state = SoundSpec.await_extract(editor, mode)
          state["asset"].should eq("long")
          state["origin"]["first"].should eq(2_880_000)
          state["frames"].should eq(1024)
          editor.run_command("sound.reverse_take").should be_true
          editor.run_command("sound.fade_out").should be_true
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-fade-in")).entity).should be_true
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          choice = frame.accessibility.find! { |item| item.label == "10 ms" }
          router.activate(choice.entity).should be_true
          state = mode.mode_state["audition"]["recording"]
          state["fade_in_ms"].should eq(10)
          state["fade_out_ms"].should eq(5)
          state["reversed"].should eq(true)
          mode.monitor.mixer.gain(mode.monitor.mixer.master, 0_f32)
          mode.preview_take(output: false)
          preview = Slice(Float32).new(2048)
          mode.monitor.output_mixer.render(preview)
          preview[0].should eq(0)
          preview[480].should be_close(0.125, 0.0001)
          preview[1024].should be_close(0.25, 0.0001)
          preview.last.should eq(0)
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Clip import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          mode.monitor.previewing_take?.should be_false
          mode.clip.should eq("sound.#{state["name"]}")
          A::Sound.load(session.database.source(mode.clip.not_nil!)).samples.should eq(preview)
          File.read(original).should eq(bytes)
        ensure
          router.try(&.close)
        end
      end

      it "drops superseded extractions and protects existing takes" do
        SoundSpec.project do |editor, _, mode|
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)
          editor.run_command("sound.edit_clip").should be_true
          mode.select_region(10, 100)
          editor.job_runner.wait(5.seconds).should be_true
          mode.monitor.mixer.take.should be_nil
          editor.run_command("sound.edit_clip").should be_true
          SoundSpec.await_extract(editor, mode)["frames"].should eq(90)
          editor.run_command("sound.record_mix")
          editor.run_command("sound.edit_clip")
          mode.monitor.mixer.take.not_nil!.frames.should eq(90)
          mode.preview_take(output: false)
          mode.layer(output: false)
          mode.monitor.previewing_take?.should be_false
          mode.monitor.mixer.voice_count.should eq(1)
          editor.run_command("sound.discard_take")
          mode.monitor.mixer.take.should be_nil
        end
      end

      it "caps a partial block and trims stereo silence with handles before normalizing both channels together" do
        take = E::SoundTake.new(2100)
        block = Slice(Float32).new(5000)
        block[2000] = 0.5_f32
        block[2001] = -0.25_f32
        block[4200] = 1_f32
        take.append(block)
        take.full?.should be_true
        take.active?.should be_false
        take.frames.should eq(2100)
        take.peak.should eq(0.5_f32)
        take.toggle_trim
        take.range.should eq({520, 1481})
        take.toggle_normalize
        io = IO::Memory.new
        take.encode(io, E::JobProgress.new)
        clip = A::Sound.decode(io.to_slice)
        clip.frames.should eq(961)
        clip.samples[960].should be_close(0.89125, 0.00001)
        clip.samples[961].should be_close(-0.445625, 0.00001)
        take.toggle_trim
        take.range.should eq({0, 2100})
      end

      it "leaves silent recordings intact without producing nonfinite gain" do
        take = E::SoundTake.new(64)
        take.append(Slice(Float32).new(128))
        take.toggle_trim
        take.toggle_normalize
        io = IO::Memory.new
        take.encode(io, E::JobProgress.new)
        A::Sound.decode(io.to_slice).samples.should eq(Slice(Float32).new(128))
      end

      it "captures master, pre and post stems from one performance and imports aligned WAVs together" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1400_f32, 960_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          click.call("arm:master")
          click.call("arm:music")
          mode.choose_item("sfx")
          editor.run_command("sound.arm_bus_pre").should be_true
          mode.mode_state["audition"]["armed_buses"].as_h.keys.should eq(%w[master music sfx])
          click.call("record-stems")
          monitor = mode.monitor
          mixer = monitor.mixer
          mixer.gain(monitor.buses["music"], 0.5)
          mixer.gain(monitor.buses["sfx"], 0)
          mixer.gain(mixer.master, 0.5)
          mixer.play(A::Sound.new(Slice(Float32).new(128, 0.5_f32)), monitor.buses["music"])
          mixer.play(A::Sound.new(Slice(Float32).new(64, -0.25_f32)), monitor.buses["sfx"], at: mixer.sample_clock + 64)
          output = Slice(Float32).new(256)
          mixer.render(output[0, 80])
          mixer.render(output[80..])
          editor.run_command("sound.end_take").should be_true
          stems = mode.mode_state["audition"]["recording"]["stems"].as_a
          stems.map(&.["frames"].as_i).should eq([128, 128, 128])
          stems.last["pre_fader"].should eq(true)
          output.first.should eq(0.125_f32)
          output.last.should eq(0)
          editor.run_command("sound.next_stem").should be_true
          mode.preview_take(output: false)
          preview = Slice(Float32).new(256)
          monitor.output_mixer.render(preview)
          preview.first.should eq(0.25_f32)
          preview.last.should eq(0)
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Stem import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1400_f32, 960_f32)
            sleep 5.milliseconds
          end
          saved = stems.map { |stem| A::Sound.load(session.database.source(stem["id"].as_s)).samples }
          saved[0].should eq(output)
          saved[1].should eq(preview)
          saved[2].should eq(Slice(Float32).new(256) { |i| 128 <= i < 192 ? -0.25_f32 : 0_f32 })
          mode.clip.should eq(stems[1]["id"].as_s)
        ensure
          router.try(&.close)
        end
      end

      it "trims to the union of active frames and normalizes, reverses and fades stems together" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[music sfx].each do |bus|
            mode.choose_item(bus)
            editor.run_command("sound.arm_bus")
          end
          editor.run_command("sound.record_stems").should be_true
          mixer = mode.monitor.mixer
          %w[music sfx].each_with_index do |bus, index|
            route = mode.monitor.buses[bus]
            mixer.gain(route, 1)
            mixer.play(A::Sound.new(Slice(Float32).new(2, 0.5_f32 / (index + 1))), route, at: 1000_u64 + index * 1000)
          end
          mixer.render(Slice(Float32).new(6000))
          editor.run_command("sound.end_take")
          %w[trim_take normalize_take reverse_take fade_in].each { |action| editor.run_command("sound.#{action}").should be_true }
          tracks = mixer.takes
          tracks.map(&.range).should eq([{520, 2481}, {520, 2481}])
          tracks.map(&.fade_in_ms).should eq([5, 5])
          levels = tracks.map do |track|
            buffer = Slice(Float32).new(3922)
            track.source.render(buffer, A::SAMPLE_RATE).should eq(1961)
            buffer
          end
          levels[0][1480 * 2].should be_close(0.89125, 0.0001)
          levels[1][480 * 2].should be_close(0.445625, 0.0001)
        end
      end

      it "retains every stem on cancellation or a late name conflict and never overwrites files" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[music sfx].each do |bus|
            mode.choose_item(bus)
            editor.run_command("sound.arm_bus").should be_true
          end
          editor.run_command("sound.record_stems").should be_true
          mode.monitor.mixer.render(Slice(Float32).new(80))
          editor.run_command("sound.end_take")
          state = mode.mode_state["audition"]["recording"]
          paths = state["stems"].as_a.map { |stem| session.project.local_asset_path(stem["path"].as_s) }
          editor.run_command("sound.save_take").should be_true
          job = mode.mode_state["audition"]["recording"]["job"].as_i64.to_u64
          editor.job_runner.cancel(job)
          editor.job_runner.wait(5.seconds).should be_true
          paths.none? { |path| File.exists?(path) }.should be_true
          editor.run_command("sound.save_take").should be_true
          File.write(paths.last, "existing")
          editor.job_runner.wait(5.seconds).should be_true
          File.read(paths.last).should eq("existing")
          File.exists?(paths.first).should be_false
          mode.mode_state["audition"]["recording"].should eq(state)
          editor.run_command("sound.discard_take").should be_true
          editor.run_command("sound.record_mix").should be_true
        end
      end

      it "limits armed tracks, allows position changes at capacity and clears them across mixers" do
        SoundSpec.project(second_mixer: true) do |editor, session, mode|
          mode.open_asset("mix")
          names = Array.new(9) { |index| "bus#{index}" }
          session.document("mix").document.apply_json(names.map { |name| JSON.parse({op: "add_bus", name: name}.to_json) })
          editor.frame(1280_f32, 900_f32)
          names.each do |name|
            mode.choose_item(name)
            editor.run_command("sound.arm_bus")
          end
          armed = mode.mode_state["audition"]["armed_buses"].as_h
          armed.keys.should eq(names.first(8))
          mode.choose_item(names.first)
          editor.run_command("sound.arm_bus_pre").should be_true
          mode.mode_state["audition"]["armed_buses"][names.first].should eq(true)
          mode.open_asset("second")
          editor.frame(1280_f32, 900_f32)
          mode.mode_state["audition"]["armed_buses"].as_h.should be_empty
        end
      end

      it "disarms the whole set if a source disappears before recording begins" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          %w[master sfx].each do |bus|
            mode.choose_item(bus)
            editor.run_command("sound.arm_bus").should be_true
          end
          editor.run_command("sound.record_stems").should be_true
          session.document("mix").document.apply_json(JSON.parse(%([{"op":"remove_bus","bus":"sfx"}])).as_a)
          editor.frame(1280_f32, 900_f32)
          mode.monitor.mixer.take.should be_nil
          mode.mode_state["audition"]["armed_buses"].as_h.keys.should eq(["master"])
          editor.run_command("sound.clear_arms").should be_true
          mode.mode_state["audition"]["armed_buses"].as_h.should be_empty
        end
      end

      it "records a bus from the inspector while monitoring the full mix and saves just that stem" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          mode.choose_item("music")
          frame = editor.frame(1280_f32, 900_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-record-bus")).entity).should be_true
          mode.choose_item("sfx")
          editor.frame(1280_f32, 900_f32)
          monitor = mode.monitor
          mixer = monitor.mixer
          music = monitor.buses["music"]
          mixer.play(A::Sound.new(Slice(Float32).new(256) { |i| i.even? ? 0.5_f32 : -0.25_f32 }), music)
          mixer.play(A::Sound.new(Slice(Float32).new(256, 0.25_f32)), monitor.buses["sfx"])
          mixer.gain(monitor.buses["sfx"], 1)
          mixer.gain(mixer.master, 0.5)
          mixer.gain(music, 0.5)
          output = Slice(Float32).new(256)
          mixer.render(output[0, 128])
          mixer.gain(music, 0)
          mixer.render(output[128..])
          output.first.should eq(0.25_f32)
          output.last.should eq(0.125_f32)
          editor.run_command("sound.end_take").should be_true
          mixer.render(output)
          state = mode.mode_state["audition"]["recording"]
          state["bus"].should eq("music")
          state["pre_fader"].should eq(false)
          state["frames"].should eq(128)
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Stem import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1280_f32, 900_f32)
            sleep 5.milliseconds
          end
          saved = A::Sound.load(session.database.source("sound.#{state["name"]}"))
          saved.samples[0, 128].should eq(Slice(Float32).new(128) { |i| i.even? ? 0.25_f32 : -0.125_f32 })
          saved.samples[128..].should eq(Slice(Float32).new(128))
        ensure
          router.try(&.close)
        end
      end

      it "disarms on a mixer switch even if the destination has the same bus name" do
        SoundSpec.project(second_mixer: true) do |editor, _, mode|
          mode.open_asset("mix")
          mode.choose_item("music")
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.record_bus").should be_true
          mode.open_asset("second")
          editor.frame(1280_f32, 900_f32)
          mode.monitor.mixer.take.should be_nil
          mode.choose_item("music")
          editor.run_command("sound.record_bus").should be_true
          mode.monitor.mixer.render(Slice(Float32).new(80))
          mode.open_asset("mix")
          editor.frame(1280_f32, 900_f32)
          state = mode.mode_state["audition"]["recording"]
          state["active"].should eq(false)
          state["frames"].should eq(40)
          state["bus"].should eq("music")
        end
      end

      it "reconnects an armed pre-fader bus after a rebuild and disarms when it disappears" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          mode.choose_item("music")
          editor.frame(1280_f32, 900_f32)
          doc = session.document("mix").document
          editor.run_command("sound.record_bus_pre").should be_true
          doc.apply_json(JSON.parse(%([{"op":"add_bus","name":"fx"}])).as_a)
          editor.frame(1280_f32, 900_f32)
          monitor = mode.monitor
          monitor.play_clip(A::Sound.new(Slice(Float32).new(256, 0.5_f32)), "song", "music")
          monitor.mixer.gain(monitor.buses["music"], 0)
          output = Slice(Float32).new(256)
          monitor.mixer.render(output)
          output.max.should eq(0)
          editor.run_command("sound.end_take").should be_true
          state = mode.mode_state["audition"]["recording"]
          state["pre_fader"].should eq(true)
          state["peak"].as_f.should be_close(0.5, 1e-6)
          editor.run_command("sound.discard_take").should be_true
          editor.run_command("sound.record_bus").should be_true
          doc.apply_json(JSON.parse(%([{"op":"remove_bus","bus":"music"}])).as_a)
          editor.frame(1280_f32, 900_f32)
          mode.monitor.mixer.take.should be_nil
          editor.run_command("sound.record_mix").should be_true
        end
      end

      it "records post-fader output from the transport, ends without stopping playback and imports a reusable clip" do
        SoundSpec.project do |editor, session, mode|
          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-record-mix")).entity).should be_true
          monitor = mode.monitor
          mixer = monitor.mixer
          monitor.play_clip(A::Sound.new(Slice(Float32).new(16384, 0.5_f32)), "tone", "music")
          mixer.gain(monitor.buses["music"], 0.5_f32)
          mixer.gain(mixer.master, 0.5_f32)
          samples = Slice(Float32).new(256)
          mixer.render(samples[0, 128])
          mixer.gain(mixer.master, 1_f32)
          mixer.render(samples[128..])
          samples.first.should be_close(0.125, 0.00001)
          samples.last.should be_close(0.25, 0.00001)
          editor.run_command("sound.end_take").should be_true
          mixer.render(Slice(Float32).new(128))
          mixer.voice_count.should eq(1)
          snapshot = mode.mode_state["audition"]["recording"]
          snapshot["frames"].should eq(128)
          name = snapshot["name"].as_s
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Take import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          mode.clip.should eq("sound.#{name}")
          A::Sound.load(session.database.source("sound.#{name}")).samples.should eq(samples)
        ensure
          router.try(&.close)
        end
      end

      it "preserves a take across a rack rebuild and a cancelled export without leaving a file" do
        SoundSpec.project do |editor, session, mode|
          editor.run_command("sound.record_mix")
          mode.monitor.mixer.render(Slice(Float32).new(256))
          doc = session.document("mix").document
          doc.apply_json([JSON.parse(%({"op":"add_effect","bus":"music","effect":{"type":"volume","params":{"gain":0.5}}}))])
          editor.frame(1280_f32, 820_f32)
          snapshot = mode.mode_state["audition"]["recording"]
          snapshot["active"].should eq(false)
          snapshot["frames"].should eq(128)
          session.document("mix").save
          editor.run_command("sound.save_take").should be_true
          job = mode.mode_state["audition"]["recording"]["job"].as_i64.to_u64
          editor.job_runner.cancel(job).should be_true
          editor.frame(1280_f32, 820_f32)
          mode.mode_state["audition"]["recording"].should eq(snapshot)
          File.exists?(session.project.local_asset_path("audio/#{snapshot["name"]}.wav")).should be_false
        end
      end

      it "disarms on Stop and keeps a finished take when the output name is already in use" do
        SoundSpec.project do |editor, session, mode|
          editor.run_command("sound.record_mix").should be_true
          editor.run_command("sound.stop")
          mode.monitor.mixer.take.should be_nil
          editor.run_command("sound.record_mix").should be_true
          mode.monitor.mixer.render(Slice(Float32).new(512))
          editor.run_command("sound.stop")
          editor.run_command("sound.trim_take").should be_true
          editor.run_command("sound.normalize_take").should be_true
          snapshot = mode.mode_state["audition"]["recording"]
          path = session.project.local_asset_path("audio/#{snapshot["name"]}.wav")
          File.write(path, "existing")
          editor.run_command("sound.save_take")
          File.read(path).should eq("existing")
          mode.mode_state["audition"]["recording"].should eq(snapshot)
          editor.run_command("sound.discard_take").should be_true
          mode.monitor.mixer.take.should be_nil
        end
      end
    end

    def self.stereo_tone(seconds, hz, left, right)
      Slice(Float32).new(A::SAMPLE_RATE * 2 * seconds) do |i|
        amplitude = i.even? ? left : right
        (amplitude * ::Math.sin(2 * ::Math::PI * hz * (i // 2) / A::SAMPLE_RATE)).to_f32
      end
    end

    describe E::SoundLoudness do
      it "flushes intersample peaks at stop without padding the measured programme" do
        probe = E::SoundAnalyzer.new("master")
        probe.process(Slice[0_f32, -0.875_f32], A::SAMPLE_RATE)
        probe.process(Slice[0_f32, -0.875_f32], A::SAMPLE_RATE)
        probe.finish
        report = probe.loudness
        # Central pair of the second Annex 2 phase, with zero extension.
        expected = 0.875 * (0.465087890625 + 0.77978515625)
        report.true_peak_dbtp.not_nil!.should be_close(20 * ::Math.log10(expected), 1e-8)
        report.true_peak_frame.should eq(0)
        report.frames.should eq(2)
        report.integrated_lufs.should be_nil
        probe.finish
        probe.loudness.should eq(report)
        probe.process(Slice[0_f32, 0_f32], A::SAMPLE_RATE)
        probe.finish
        probe.loudness.true_peak_dbtp.should be_nil
        probe.loudness.true_peak_frame.should be_nil
      end

      it "matches FFmpeg ebur128 true peak for a phase-shifted 12 kHz tone" do
        meter = E::SoundLoudness.new
        pcm = Slice(Float32).new(96_000) do |i|
          frame = i // 2
          envelope = {frame, 47_999 - frame, 1200}.min / 1200
          i.even? ? 0_f32 : (1.12 * envelope * ::Math.sin(::Math::PI * (frame + 0.5) / 2)).to_f32
        end
        meter.process(pcm)
        meter.finish
        meter.reading.sample_peak_dbfs.not_nil!.should be_close(-2.026, 0.001)
        meter.reading.true_peak_dbtp.not_nil!.should be_close(1.0, 0.05)
      end

      it "keeps stereo interpolation independent and retains isolated sample peaks" do
        meter = E::SoundLoudness.new
        meter.process(Slice[0.75_f32, 0_f32, 0_f32, -0.75_f32])
        meter.finish
        meter.reading.true_peak_dbtp.should eq(meter.reading.sample_peak_dbfs)
        meter.reading.true_peak_frame.should eq(0)
        meter.reset
        meter.process(Slice[Float32::INFINITY, Float32::NAN])
        meter.finish
        meter.reading.true_peak_dbtp.should be_nil
      end

      it "measures stereo power continuously, regardless of render and display boundaries" do
        tone = SoundSpec.stereo_tone(4, 997, 0.1, -0.1)
        meter = E::SoundLoudness.new
        meter.process(tone[0, 38_398])
        meter.reading.momentary_lufs.should be_nil
        meter.reading.integrated_lufs.should be_nil
        meter.process(tone[38_398, 2])
        meter.reading.momentary_lufs.not_nil!.should be_close(-20, 0.05)
        meter.reading.short_term_lufs.should be_nil
        index = 38_400
        while index < tone.size
          size = {514, tone.size - index}.min
          meter.process(tone[index, size])
          index += size
        end
        report = meter.reading
        report.frames.should eq(192_000)
        report.short_term_lufs.not_nil!.should be_close(-20, 0.05)
        report.integrated_lufs.not_nil!.should be_close(-20, 0.05)
        report.sample_peak_dbfs.not_nil!.should be_close(-20, 0.001)
        whole = E::SoundLoudness.new
        whole.process(tone)
        whole.reading.should eq(report)
      end

      it "matches FFmpeg ebur128 on a gated program, with quiet and bass-heavy sections" do
        meter = E::SoundLoudness.new
        meter.process(SoundSpec.stereo_tone(2, 997, 0.1, 0.1))
        meter.process(SoundSpec.stereo_tone(5, 997, 0.001, 0.001))
        meter.process(SoundSpec.stereo_tone(3, 100, 0.02, 0.01))
        report = meter.reading
        report.integrated_lufs.not_nil!.should be_close(-20.3, 0.06)
        report.short_term_lufs.not_nil!.should be_close(-37.8, 0.06)
        report.momentary_lufs.not_nil!.should be_close(-37.8, 0.06)
        meter.reset
        meter.process(SoundSpec.stereo_tone(4, 8000, 0.03, 0.04))
        meter.reading.integrated_lufs.not_nil!.should be_close(-25.7, 0.06)
      end

      it "keeps silence and the absolute loudness gate distinct and drops stale history" do
        meter = E::SoundLoudness.new(max_blocks: 5)
        meter.process(Slice(Float32).new(300_000))
        meter.reading.momentary_lufs.should be_nil
        meter.reading.sample_peak_dbfs.should be_nil
        meter.process(SoundSpec.stereo_tone(1, 997, 0.00001, 0.00001))
        meter.reading.momentary_lufs.not_nil!.should be_close(-100, 0.05)
        meter.reading.integrated_lufs.should be_nil
        meter.process(SoundSpec.stereo_tone(1, 997, 0.1, 0.1))
        meter.reading.integrated_lufs.not_nil!.should be_close(-20, 0.05)
        meter.process(SoundSpec.stereo_tone(1, 997, 0.01, 0.01))
        meter.reading.integrated_lufs.not_nil!.should be_close(-40, 0.05)
        meter.reading.rolling.should be_true
        meter.reset
        meter.reading.frames.should eq(0)
        meter.reading.rolling.should be_false
        meter.reading.integrated_lufs.should be_nil
      end
    end

    describe E::SoundAnalyzer do
      it "preserves the post-fader bus and MCP readings from a standalone Kino analyzer" do
        probe = E::SoundAnalyzer.new("music", post_fader: true)
        kino = Kino::DSP::StereoAnalyzer.new
        signal = SoundSpec.stereo_tone(1, 997, 0.1, -0.1)
        probe.process(signal, A::SAMPLE_RATE)
        kino.process(signal, A::SAMPLE_RATE)
        kino.measure
        report = probe.snapshot
        report[:bus].should eq("music")
        report[:stage].should eq("post_fader")
        report[:loudness].should eq(kino.loudness.snapshot)
        report[:left].should eq(kino.left.snapshot)
        report[:right].should eq(kino.right.snapshot)
        report[:correlation].not_nil!.should be_close(-1.0, 1e-6)
      end

      it "reads stereo processor segments and rejects incompatible channel layouts without changing the meters" do
        probe = E::SoundAnalyzer.new("master")
        audio = Slice(Float32).new(32, 0.5_f32)
        probe.process_segment(audio, A::SAMPLE_RATE, 0, 2)
        expect_raises(ArgumentError, /stereo/) { probe.process_segment(audio, A::SAMPLE_RATE, 16, 1) }
        expect_raises(ArgumentError, /stereo/) { probe.process(audio[0, 3], A::SAMPLE_RATE, 2) }
        probe.measure
        probe.frames.should eq(16)
        probe.loudness.frames.should eq(16)
      end

      it "holds the displayed loudness during freeze, starts clean on replay and resets independently of the FFT" do
        probe = E::SoundAnalyzer.new("master")
        signal = SoundSpec.stereo_tone(1, 997, 0.1, 0.1)
        probe.process(signal, A::SAMPLE_RATE)
        probe.toggle_freeze
        held = probe.loudness
        probe.process(signal, A::SAMPLE_RATE)
        probe.loudness.should eq(held)
        probe.finish
        probe.toggle_freeze
        probe.loudness.frames.should eq(96_000)
        probe.process(signal[0, 4800], A::SAMPLE_RATE)
        probe.loudness.frames.should eq(2400)
        probe.loudness.integrated_lufs.should be_nil
        probe.measure
        probe.reset_loudness
        probe.loudness.frames.should eq(0)
        probe.frames.should eq(2400)
      end

      it "switches to the actual post-fader bus, follows resets and detaches cleanly" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix")
          mode.choose_item("music")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.analyzer").should be_true
          monitor = mode.monitor
          mixer = monitor.mixer
          bus = monitor.buses["music"]
          mixer.gain(bus, 0.5_f32)
          tone = A::Sound.new(SoundSpec.stereo_tone(1, 997, 0.1, 0.1))
          output = Slice(Float32).new(96_000)
          mixer.play(tone, bus)
          mixer.render(output)
          pre = mode.mode_state["audition"]["analyzer"]
          pre["loudness"]["integrated_lufs"].as_f.should be_close(-20, 0.05)
          pre["loudness"]["short_term_lufs"].raw.should be_nil
          pre["loudness"]["true_peak_dbtp"].as_f.should be_close(-20, 0.3)
          before = output.dup
          editor.run_command("sound.analyzer_stage").should be_true
          mixer.effects(bus).should be_empty
          probe = monitor.analyzer.not_nil!
          probe.loudness.frames.should eq(0)
          mixer.play(tone, bus)
          mixer.render(output)
          output.should eq(before)
          state = mode.mode_state["audition"]["analyzer"]
          state["stage"].should eq("post_fader")
          state["loudness"]["integrated_lufs"].as_f.should be_close(-26.02, 0.05)
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.any?(&.test_id.==("sound-loudness-reset")).should be_true
          editor.run_command("sound.loudness_reset").should be_true
          probe.loudness.frames.should eq(0)
          editor.run_command("sound.analyzer_next").should be_true
          monitor.analyzer.not_nil!.post_fader?.should be_true
          mixer.render(output)
          probe.loudness.frames.should eq(0)
          session.document("mix").document.apply_json([JSON.parse(%({"op":"remove_bus","bus":"music"}))])
          editor.frame(1280_f32, 820_f32)
          mode.monitor.analyzer.not_nil!.post_fader?.should be_true
          editor.run_command("sound.analyzer").should be_true
          mode.monitor.analyzer.should be_nil
        end
      end

      it "measures stereo tones without summing opposite polarities or changing samples" do
        size = E::SoundAnalyzer::SIZE
        probe = E::SoundAnalyzer.new("master")
        tone = Slice(Float32).new(size * 2) do |i|
          value = Math.sin(2 * Math::PI * 64 * (i // 2) / size).to_f32
          i.even? ? value : -0.5_f32 * value
        end
        original = tone.dup
        probe.process(tone[0, 146], A::SAMPLE_RATE)
        probe.measure
        probe.frames.should eq(73)
        probe.process(tone[146..], A::SAMPLE_RATE)
        probe.process(tone[0, 134], A::SAMPLE_RATE)
        probe.measure
        tone.should eq(original)
        probe.frames.should eq(size)
        probe.left.dominant.should eq(750.0)
        probe.right.dominant.should eq(750.0)
        probe.left.peak.should be_close(0, 0.001)
        probe.right.peak.should be_close(-6.0206, 0.001)
        probe.left.rms.should be_close(-3.0103, 0.001)
        probe.correlation.not_nil!.should be_close(-1.0, 0.00001)
        probe.toggle_freeze
        silence = Slice(Float32).new(size * 3)
        probe.process(silence, A::SAMPLE_RATE)
        probe.measure
        probe.left.dominant.should eq(750.0)
        probe.toggle_freeze
        probe.measure
        probe.left.dominant.should be_nil
        probe.correlation.should be_nil
        probe.left.hold.max.should be_close(0, 0.001)
        probe.clear_peaks
        probe.left.hold.max.should eq(E::SoundAnalyzer::FLOOR)
        JSON.parse(probe.snapshot.to_json)["right"]["dominant_hz"].raw.should be_nil
      end

      it "keeps stopped readings and starts a short replay without trailing samples from the previous run" do
        probe = E::SoundAnalyzer.new("master")
        probe.process(Slice(Float32).new(8192, 0.75_f32), A::SAMPLE_RATE)
        probe.finish
        probe.frames.should eq(4096)
        probe.left.rms.should be_close(-2.499, 0.001)
        probe.process(Slice(Float32).new(512, 0_f32), A::SAMPLE_RATE)
        probe.measure
        probe.frames.should eq(256)
        probe.left.rms.should eq(E::SoundAnalyzer::FLOOR)
        probe.correlation.should be_nil
      end

      it "taps the end of the active rack without changing routing, samples or saved inserts" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_effect","bus":"music","effect":{"type":"volume","params":{"gain":0.5,"smoothing_seconds":0}}},
             {"op":"set_gain","bus":"music","gain":0.25}]
            JSON
          before = doc.tree.to_json
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-analyzer")).entity).should be_true
          monitor = mode.monitor
          master = monitor.buses["master"]
          music = monitor.buses["music"]
          monitor.analyzer.not_nil!.bus.should eq("master")
          editor.run_command("sound.analyzer_next").should be_true
          monitor.mixer.effects(master).should be_empty
          monitor.mixer.effects(music).size.should eq(2)
          source = A::Sound.new(Slice(Float32).new(8192, 0.5_f32))
          monitor.mixer.play(source, music)
          block = Slice(Float32).new(8192)
          monitor.mixer.render(block)
          block.first.should be_close(0.0625, 0.00001)
          report = mode.mode_state["audition"]["analyzer"]
          report["bus"].should eq("music")
          report["left"]["rms_dbfs"].as_f.should be_close(-12.0412, 0.001)
          report["correlation"].as_f.should eq(1)
          report["left"]["dominant_hz"].raw.should be_nil
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-spectrum")).bounds
          router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
          router.down
          router.up
          mode.mode_state["audition"]["analyzer"]["cursor"].as_i.should be > 0
          editor.run_command("sound.analyzer_freeze").should be_true
          editor.run_command("sound.analyzer_clear").should be_true
          monitor.analyzer.not_nil!.frozen?.should be_true
          editor.run_command("sound.analyzer").should be_true
          monitor.mixer.effects(music).size.should eq(1)
          monitor.mixer.play(source, music)
          plain = Slice(Float32).new(block.size)
          monitor.mixer.render(plain)
          plain.should eq(block)
          doc.tree.to_json.should eq(before)
          mode.mode_state["audition"]["analyzer"].raw.should be_nil
        end
      end

      it "reconnects after a rack rebuild and releases the probe when Sound closes" do
        SoundSpec.project do |editor, session, mode|
          editor.run_command("sound.analyzer")
          editor.run_command("sound.analyzer_next")
          session.document("mix").document.apply_json([JSON.parse(%({"op":"remove_bus","bus":"music"}))])
          editor.frame(900_f32, 600_f32)
          mode.monitor.analyzer.not_nil!.bus.should eq("master")
          editor.run_command("workspace.mode.scenes")
          mode.monitor.analyzer.should be_nil
          mode.monitor.mixer.effects(mode.monitor.mixer.master).should be_empty
        end
      end
    end

    describe E::SoundMode do
      it "keeps complete one-second clips and reports the failed asset when decoding fails" do
        path = File.tempname("clip-probe", ".wav")
        E::SoundMode.short_clip(path, 48_000, true, 0).should be_nil
        E::SoundMode.short_clip(path, 48_000, false, 8).should be_nil
        wav = A::Recording.new(48_000, 1)
        wav.append(Slice(Float32).new(48_000, 0.25_f32))
        wav.write_wav(path)
        clip = E::SoundMode.short_clip(path, 48_000, false, 7).should_not be_nil
        clip.frames.should eq(48_000)
        wav.append(Slice[0.5_f32])
        wav.write_wav(path)
        E::SoundMode.short_clip(path, 48_000, false, 7).should be_nil
        File.write(path, "damaged")
        error = expect_raises(A::Error) { E::SoundMode.short_clip(path, 48_000, false, 0) }
        error.message.to_s.should contain(File.basename(path))
      ensure
        File.delete?(path) if path
      end

      it "zooms into a selection, keeps absolute frame positions and discards superseded scans" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("tap")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)
          mode.select_region(1024, 1536)
          editor.run_command("sound.zoom_region")
          view = SoundSpec.await_wave(editor, mode)["view"]
          view["first"].as_i.should eq(1024)
          view["limit"].as_i.should eq(1536)
          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-waveform")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + bounds.width * 0.25_f32, y)
          router.down
          router.move(bounds.x + bounds.width * 0.75_f32, y)
          router.up
          editor.frame(1280_f32, 820_f32)
          selection = mode.mode_state["audition"]["region"]
          selection["first"].as_i.should be_close(1152, 1)
          selection["limit"].as_i.should be_close(1409, 1)
          editor.run_command("sound.zoom_region")
          editor.run_command("sound.show_clip")
          restored = SoundSpec.await_wave(editor, mode)["view"]
          restored["first"].as_i.should eq(0)
          restored["limit"].as_i.should eq(2048)
          mode.mode_state["audition"]["region"].should eq(selection)
        end
      end

      it "uses the same resampled frames for seekable and sequential waveforms and edits" do
        path = File.tempname("resampled", ".wav")
        wav = A::Recording.new(44_100, 1)
        wav.append(Slice(Float32).new(12_000) { |i| ((i % 103) - 51).to_f32 / 64 })
        io = IO::Memory.new
        wav.write_wav(io, bits: 32)
        File.write(path, io.to_slice)
        file = Garnet::Content::FileSource.new(path)
        memory = Garnet::Content::MemorySource.new(io.to_slice)
        region = A::StreamRegion.new(5001, 10_001)
        overview = E::SoundWave.scan(file, path, region: region)
        overview.should eq(E::SoundWave.scan(memory, path, region: region))
        overview.first.should eq(5001)
        overview.limit.should eq(10_001)
        overview.source_rate.should eq(44_100)
        overview.channels.should eq(1)
        progress = E::JobProgress.new
        left = E::SoundWave.extract(file, "voice", region, progress)
        right = E::SoundWave.extract(memory, "voice", region, progress)
        progress.read.first.should eq(1.0)
        left.origin.should eq(region)
        left.asset.should eq("voice")
        left.peak.should eq(overview.peak)
        from_file = Slice(Float32).new(10_000)
        from_memory = Slice(Float32).new(10_000)
        left.source.render(from_file, A::SAMPLE_RATE).should eq(5000)
        right.source.render(from_memory, A::SAMPLE_RATE).should eq(5000)
        from_file.should eq(from_memory)
      ensure
        left.try(&.release)
        right.try(&.release)
        File.delete?(path) if path
      end

      it "measures the selected frames without including adjacent peaks" do
        wav = A::Recording.new(48_000, 1)
        wav.append(Slice[0.9_f32, 0.2_f32, -0.3_f32, 0.8_f32])
        file = IO::Memory.new
        wav.write_wav(file)
        source = Garnet::Content::MemorySource.new(file.to_slice)
        wave = E::SoundWave.scan(source, "test", region: A::StreamRegion.new(1, 3))
        wave.frames.should eq(2)
        wave.peak.should be_close(0.3, 0.001)
        wave.rms.should be_close(0.25495, 0.001)
        wave.peaks.first.should be_close(2 / 3, 0.001)
        wave.peaks.last.should eq(1)
        expect_raises(ArgumentError, "Selection past end of clip") do
          E::SoundWave.scan(source, "test", region: A::StreamRegion.new(2, 5))
        end
      end

      it "streams beyond the decoded limit, analyzes off-thread and loops a non-destructive region" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          mode.open_asset("long").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.audition(output: false)
          mode.monitor.tracks.first.name.should eq("long.wav")
          wave = SoundSpec.await_wave(editor, mode)
          wave["frames"].as_i64.should eq(2 * (61 * 24_000 + 1))
          path = File.join(session.database.root, "audio/long.wav")
          source = Garnet::Content::FileSource.new(path)
          importer = Garnet::Content::Importer.default?("sound") || fail "Missing sound importer"
          importer.thumbnail(source, importer.default_settings).should_not be_nil
          wave["source_rate"].as_i.should eq(24_000)
          wave["channels"].as_i.should eq(1)
          wave["peak"].as_f.should be_close(0.75, 0.001)
          wave["rms"].as_f.should be_close(0.25, 0.001)
          expect_raises(ArgumentError) { mode.select_region(0, wave["frames"].as_i64 + 1) }
          mode.select_region(2_880_000, 2_880_016)
          mode.audition(output: false)
          buffer = Slice(Float32).new(64, 0_f32)
          mode.monitor.mixer.render(buffer)
          buffer[0].should be > 0
          buffer[32].should eq(0)
          mode.mode_state["audition"]["waveform"]["position"].as_i64.should eq(2_880_016)
          editor.run_command("sound.loop")
          mode.audition(output: false)
          mode.monitor.mixer.render(buffer)
          buffer[32].should be > 0
          mode.mode_state["audition"]["waveform"]["position"].as_i64.should eq(2_880_000)
          editor.run_command("sound.clear_region")
          mode.mode_state["audition"]["region"].raw.should be_nil
          session.document("mix").dirty?.should be_false

          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-waveform")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + bounds.width * 0.75_f32, y)
          router.down
          router.move(bounds.x + bounds.width * 0.25_f32, y)
          router.up
          editor.frame(1280_f32, 820_f32).accessibility.any? { |entry| entry.test_id == "sound-play-region" }.should be_true
          selection = mode.mode_state["audition"]["region"]
          selection["first"].as_i64.should be_close(wave["frames"].as_i64 * 0.25, 5000)
          selection["limit"].as_i64.should be_close(wave["frames"].as_i64 * 0.75, 5000)
        end
      end

      it "drops a cancelled analysis when the pinned clip changes" do
        SoundSpec.project(long_clip: true) do |editor, _, mode|
          mode.open_asset("long")
          editor.run_command("sound.waveform")
          mode.mode_state["audition"]["wave_job"].raw.should_not be_nil
          mode.open_asset("tap")
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)["frames"].as_i.should eq(2048)
        end
      end

      it "edits the playable graph through its canvas, preserves layout and rejects feedback atomically" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch pitch]).should be_true
          editor.frame(1280_f32, 820_f32)
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.any? { |item| item.test_id == "sound-slider:patch:pitch" }.should be_true
          file = session.document("patch")
          graph = mode.patch_editor || fail "Missing patch canvas"
          graph.select_items(["amp"])
          editor.frame(1280_f32, 820_f32)
          mode.selected.should eq("amp")
          JSON.parse(mode.attachment_sources.last.capture.text)["edges"].as_a.size.should eq(3)
          graph.open_search(query: "clip")
          clip = graph.accept_search || fail "Missing clip type"
          editor.frame(1280_f32, 820_f32)
          mode.selected.should eq(clip)
          file.document.tree["nodes"][clip]["properties"]["clip"].should eq("tap.wav")
          graph.emit([Garnet::UIGraph::MoveNodes.new([clip], 100.0, 48.0)] of Garnet::UIGraph::Operation)
          before = file.document.tree
          expect_raises(D::Error) do
            file.document.apply_json(JSON.parse(<<-JSON).as_a)
              [{"op":"set_duration","seconds":2},{"op":"disconnect","to":["tone","frequency"]},
               {"op":"connect","from":["amp","out"],"to":["tone","frequency"]}]
              JSON
          end
          file.document.tree.should eq(before)
          editor.run_command("workspace.undo")
          editor.frame(1040_f32, 740_f32)
          file.document.tree["nodes"][clip]["position"].should_not eq(before["nodes"][clip]["position"])
          editor.run_command("workspace.redo")
          editor.frame(1040_f32, 740_f32)
          mode.save
          JSON.parse(File.read(file.path)).should eq(before)
          mode.open_asset("bank").should be_true
          editor.frame(1040_f32, 740_f32)
          mode.patch_editor.should be_nil
        end
      end

      it "inserts a router on just one trigger wire, navigates its targets and scopes the selected step" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          doc = session.document("patch").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","id":"parallel","type":"envelope","position":[480,350]},
             {"op":"connect","from":["strike","out"],"to":["parallel","trigger"]}]
            JSON
          before = doc.tree
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          editor.frame(1380_f32, 1100_f32)
          graph = mode.mode_state["audition"]["patch_graph"]
          graph["route_inputs"]["shape"].should eq(["trigger"])
          graph["route_inputs"]["tone"]?.should be_nil
          editor.run_command("sound.patch_route").should be_true
          click.call("patch-insert:trigger_sequence")
          after = doc.tree
          id = "shape_trigger_route"
          after["nodes"][id]["type"].should eq("trigger_sequence")
          after["nodes"][id]["properties"]["steps"].should eq(2)
          after["edges"].as_a.should contain(JSON.parse(%({"from":["strike","out"],"to":["parallel","trigger"]})))
          after["edges"].as_a.should contain(JSON.parse(%({"from":["strike","out"],"to":["#{id}","trigger"]})))
          after["edges"].as_a.should contain(JSON.parse(%({"from":["#{id}","a"],"to":["shape","trigger"]})))
          frame = editor.frame(1380_f32, 1100_f32)
          mode.selected.should eq(id)
          ids = frame.accessibility.map(&.test_id)
          ids.should contain("sound-route-probe:b")
          ids.should contain("sound-route-probe:done")
          ids.should_not contain("sound-route-probe:c")
          editor.run_command("workspace.undo").should be_true
          doc.tree.should eq(before)
          editor.run_command("workspace.redo").should be_true
          doc.tree.should eq(after)
          editor.frame(1380_f32, 1100_f32)
          mode.choose_item(id)
          click.call("route-probe:b")
          mode.audition(output: false)
          pcm = Slice(Float32).new(256)
          mode.monitor.mixer.render(pcm)
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          scope = mode.mode_state["audition"]["patch_scope"]
          scope["target"].should eq("#{id}.b")
          scope["pinned"].should eq(true)
          scope["view"]["hits"].should eq(1)
          click.call("route-target:a:shape.trigger")
          mode.selected.should eq("shape")
          doc.tree.should eq(after)
        ensure
          router.try(&.close)
        end
      end

      it "offers only free, acyclic trigger targets and keeps wired steps visible when shortening a cycle" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          doc = session.document("patch").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"insert_router","node":"shape","name":"trigger","id":"upstream","type":"trigger_sequence"},
             {"op":"insert_router","node":"shape","name":"trigger","id":"downstream","type":"trigger_shuffle"},
             {"op":"set_subpatch","name":"chime","value":{"patch":#{E::PatchGraph.starter.to_json}}},
             {"op":"add_node","type":"patch:chime","id":"bell","position":[0,500]},
             {"op":"connect","from":["bell","out"],"to":["shape","attack"]},
             {"op":"add_render_preset","name":"Saved","value":{"frames":4096,"stream_all":false,
               "parameters":{},"curves":{},"hits":{"bell.strike":[1200]}}},
             {"op":"add_node","id":"tail","type":"envelope","position":[480,360]}]
            JSON
          before = doc.tree
          editor.frame(1280_f32, 820_f32)
          mode.choose_item("downstream")
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          # At this height Wire is at the bottom. Opening it must reveal
          # the destinations without a separate scroll.
          click.call("route-wire:b")
          ids = editor.frame(1280_f32, 820_f32).accessibility.map(&.test_id)
          ids.should contain("sound-route-connect:tail.trigger")
          ids.should_not contain("sound-route-connect:bell.strike")
          ids.should_not contain("sound-route-connect:upstream.reset")
          ids.should_not contain("sound-route-connect:downstream.reset")
          ids.should_not contain("sound-route-connect:shape.trigger")
          ids.should_not contain("sound-route-connect:tail.attack")
          click.call("route-connect:tail.trigger")
          doc.tree["edges"].as_a.should contain(JSON.parse(%({"from":["downstream","b"],"to":["tail","trigger"]})))
          editor.frame(1280_f32, 820_f32)
          doc.apply_json([JSON.parse(%({"op":"set_property","node":"downstream","name":"steps","value":1}))])
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.map(&.test_id).should contain("sound-route-target:b:tail.trigger")
          frame.accessibility.map(&.test_id).should_not contain("sound-route-wire:b")
          editor.run_command("workspace.undo").should be_true
          editor.run_command("workspace.undo").should be_true
          doc.tree.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "preserves named event ports and rejects invalid router insertions atomically" do
        doc = E::SoundDocument.new("soundpatch", E::PatchGraph.starter)
        schema = E::SoundDocumentType.new("soundpatch").operations_schema(D::Registry.new)
        variants = schema["items"]["oneOf"].as_a
        op = variants.find! { |item| item["properties"]["op"]["const"] == "insert_router" }
        op["properties"]["type"]["enum"].as_a.map(&.as_s).sort.should eq(%w[trigger_branch trigger_sequence trigger_shuffle])
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"insert_router","node":"shape","name":"trigger","type":"trigger_branch","id":"branch"},
           {"op":"insert_router","node":"shape","name":"trigger","type":"trigger_shuffle","id":"shuffle"}]
          JSON
        before = doc.tree
        before["edges"].as_a.should contain(JSON.parse(%({"from":["branch","yes"],"to":["shuffle","trigger"]})))
        before["nodes"]["branch"]["properties"]["condition"].should eq(1)
        rev = doc.revision
        [{"tone", "frequency", "trigger_branch", "bad"}, {"shuffle", "reset", "trigger_sequence", "missing"},
         {"shape", "trigger", "threshold", "wrong"}, {"shape", "trigger", "trigger_branch", "pitch"}].each do |node, name, type, id|
          expect_raises(D::Error) do
            doc.apply_json([JSON.parse(%({"op":"set_duration","seconds":9})),
                            JSON.parse({op: "insert_router", node: node, name: name, type: type, id: id}.to_json)])
          end
          doc.tree.should eq(before)
          doc.revision.should eq(rev)
        end
      end

      it "auditions and saves an entire trigger chain in Sound" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          doc = session.document("patch").document
          schema = E::PatchGraph.schema

          ops = %w[threshold trigger_branch trigger_shuffle trigger_sequence].map_with_index do |kind, i|
            schema["output_ports"][kind]["out"].should eq("signal")
            JSON.parse({op: "add_node", type: kind, id: "r#{i}", position: [230 * i, 450]}.to_json)
          end
          schema["output_ports"]["trigger_shuffle"]["a"].should eq("trigger")
          schema["output_ports"]["trigger_sequence"]["done"].should eq("trigger")
          schema["output_ports"]["trigger_branch"]["yes"].should eq("trigger")
          schema["output_ports"]["threshold"]["rise"].should eq("trigger")
          ops.concat(JSON.parse(<<-JSON).as_a)
            [{"op":"map_input","node":"r0","name":"signal","source":"pitch","id":"convert","output_min":0,"output_max":1},
             {"op":"connect","from":["r0","out"],"to":["r1","condition"]},
             {"op":"connect","from":["strike","out"],"to":["r1","trigger"]},
             {"op":"connect","from":["r1","yes"],"to":["r2","trigger"]},
             {"op":"connect","from":["r2","done"],"to":["r3","trigger"]},
             {"op":"connect","from":["r3","done"],"to":["output","finish"]}]
            JSON
          doc.apply_json(ops)
          E::PatchGraph.check(doc.tree)
          patch = A::SoundPatch.from_json(doc.tree.to_json)
          info = E::PatchFootprint.new(patch)
          info.scope_ports["r3"].should contain("done")

          editor.frame(1380_f32, 1100_f32)
          mode.choose_item("r2")
          editor.frame(1380_f32, 1100_f32)
          mode.select_patch_probe("patch", "r2", "done")
          mode.save
          saved = A::SoundPatch.from_json(File.read(session.document("patch").path))
          source = A::PatchSource.new(saved)
          mode.audition(output: false)
          mode.preview_patch_parameter("pitch", 1200.0)
          source.parameter("pitch", 1200.0, 240)
          17.times do |i|
            if i > 0
              mode.fire_patch_trigger("strike", output: false)
              source.trigger("strike")
            end
            a = Slice(Float32).new(512)
            b = Slice(Float32).new(512)
            mode.monitor.mixer.render(a)
            source.render(b, 48000)
            a.should eq(b)
          end
          mode.monitor.patch_trigger_state("r2.done").try(&.[:count]).should eq(4)
          source.finished?.should be_true
        end
      end

      it "maps a shared parameter in the inspector and matches saved game audio through undo and redo" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          file = session.document("patch")
          doc = file.document
          original = doc.tree
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          editor.frame(1380_f32, 1100_f32)
          editor.run_command("sound.patch_map").should be_true
          ids = editor.frame(1380_f32, 1100_f32).accessibility.map(&.test_id)
          ids.should contain("sound-patch-input:gain")
          ids.should_not contain("sound-patch-input:finish")
          ids.should_not contain("sound-patch-input:signal")
          router.focus_entity(find.call("input:At minimum")).should be_true
          router.text_command(:select_all)
          router.text_input("0.75").should be_true
          router.focus_entity(find.call("input:At maximum")).should be_true
          router.text_command(:select_all)
          router.text_input("0").should be_true
          router.activate(find.call("patch-apply-map")).should be_true
          mapped = doc.tree
          node = mapped["nodes"]["output_gain_map"]
          node["type"].should eq("map_range")
          node["properties"].should eq(JSON.parse(%({"input_min":60,"input_max":1200,"output_min":0.75,"output_max":0,"curve":1})))
          mapped["edges"].as_a.size.should eq(original["edges"].as_a.size + 2)
          editor.frame(1380_f32, 1100_f32)
          mode.choose_item("output_gain_map")
          chart = editor.frame(1380_f32, 1100_f32).accessibility.find!(&.test_id.==("sound-map-curve"))
          chart.label.to_s.should contain("630.0 → 0.375")
          editor.run_command("workspace.undo").should be_true
          doc.tree.should eq(original)
          editor.run_command("workspace.redo").should be_true
          doc.tree.should eq(mapped)
          editor.frame(1380_f32, 1100_f32)
          mode.save
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          samples = Slice(Float32).new(2048)
          mode.monitor.mixer.render(samples)
          samples.should eq(game.render(1024))
          samples.any? { |v| !v.zero? }.should be_true
          mode.preview_patch_parameter("pitch", 1200.0)
          game.output.patch_parameter(cue, "pitch", 1200.0, frames: 240)
          mode.monitor.mixer.render(samples)
          samples.should eq(game.render(1024))
          samples[-512..].all?(&.zero?).should be_true
        end
      end

      it "maps a disconnected control, exposes the ranges to agents and rejects invalid mappings atomically" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          doc = session.document("patch").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","type":"parameter","id":"speed","position":[0,450],"properties":{"minimum":-1,"maximum":1,"value":0}}]
            JSON
          editor.frame(1380_f32, 1100_f32)
          graph = mode.mode_state["audition"]["patch_graph"]
          graph["map_sources"]["speed"].should eq(JSON.parse(%({"minimum":-1,"maximum":1,"value":0})))
          graph["map_inputs"]["output"].should eq(["gain"])
          ops = E::SoundDocumentType.new("soundpatch").operations_schema(D::Registry.new)["items"]["oneOf"].as_a
          op = ops.find! { |item| item["properties"]["op"]["const"] == "map_input" }
          op["properties"]["curve"]["maximum"].should eq(8)
          mapping = JSON.parse(%({"op":"map_input","node":"output","name":"gain","id":"volume","source":"speed","output_min":0,"output_max":1,"curve":2}))
          before = doc.tree
          revision = doc.revision
          [%({"name":"finish"}), %({"name":"signal"}), %({"source":"tone"}), %({"source":"missing"}),
           %({"id":"pitch"}), %({"curve":0}), %({"output_min":-1}), %({"output_max":2}), %({"output_min":"0"})].each do |edits|
            invalid = JSON::Any.new(mapping.as_h.merge(JSON.parse(edits).as_h))
            expect_raises(D::Error) do
              doc.apply_json([JSON.parse(%({"op":"set_duration","seconds":3})), invalid])
            end
            doc.tree.should eq(before)
            doc.revision.should eq(revision)
          end
          doc.apply_json([mapping])
          source = A::PatchSource.new(A::SoundPatch.from_json(doc.tree))
          trace = source.probe("volume")
          source.render(Slice(Float32).new(2), 48000)
          trace[0][0].should eq(0.25)
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["output","gain"]}))])
          doc.tree["nodes"]["output"].should eq(before["nodes"]["output"])
        end
      end

      it "changes mapping source and previews the selected parameter's default before wiring" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse(%({"op":"add_node","type":"parameter","id":"speed","position":[0,450],"properties":{"value":0.5}}))])
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          router.activate(find.call("patch-map")).should be_true
          router.activate(find.call("patch-map-prev")).should be_true
          router.focus_entity(find.call("input:Response curve")).should be_true
          router.text_command(:select_all)
          router.text_input("2").should be_true
          router.activate(find.call("patch-apply-map")).should be_true
          doc.tree["nodes"]["output_gain_map"]["properties"]["curve"].should eq(2)
          doc.tree["edges"].as_a.any? { |edge| edge["from"][0] == "speed" && edge["to"][0] == "output_gain_map" }.should be_true
        end
      end

      it "protects saved child automation when mapping an instance to a shared control" do
        doc = E::SoundDocument.new("soundpatch", E::PatchGraph.starter)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_subpatch","name":"chime","value":{"patch":#{E::PatchGraph.starter.to_json}}},
           {"op":"add_node","type":"patch:chime","id":"bell","position":[450,200],"properties":{"pitch":330}},
           {"op":"disconnect","to":["amp","b"]},
           {"op":"connect","from":["bell","out"],"to":["amp","b"]},
           {"op":"add_render_preset","name":"Rise","value":{"frames":4096,"stream_all":false,
             "parameters":{"pitch":400},"hits":{"bell.strike":[1200]},
             "curves":{"bell.pitch":[{"frame":900,"value":620,"step":false}]}}}]
          JSON
        before = doc.tree
        mapping = JSON.parse(%({"op":"map_input","node":"bell","name":"pitch","id":"transpose","source":"pitch","output_min":120,"output_max":1000}))
        expect_raises(D::Error, /Rise.*bell.pitch/) { doc.apply_json([mapping]) }
        doc.tree.should eq(before)
        preset = before["render_presets"]["Rise"].clone
        preset["curves"].as_h.clear
        doc.apply_json([JSON.parse({op: "update_render_preset", name: "Rise", value: preset}.to_json), mapping])
        doc.tree["render_presets"]["Rise"].should eq(preset)
        doc.tree["subpatches"].should eq(before["subpatches"])
        doc.tree["nodes"]["bell"].should eq(before["nodes"]["bell"])
        patch = A::SoundPatch.from_json(doc.tree)
        E::PatchRenderPreset.parse(preset).check(patch)
        source = A::PatchSource.new(patch)
        trace = source.probe("transpose")
        source.parameter("pitch", 630)
        source.render(Slice(Float32).new(2), 48000)
        trace[0][0].should eq(560)
      end

      it "exposes a patch input in one undo step and drives it identically in the editor and game" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          file = session.document("patch")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_property","node":"output","name":"gain","value":0.65},
             {"op":"add_node","type":"noise","id":"output_gain","position":[220,400]}]
            JSON
          original = doc.tree
          router = Garnet::UI::Router.new
          editor.frame(1380_f32, 1100_f32)
          editor.run_command("sound.patch_expose").should be_true
          frame = editor.frame(1380_f32, 1100_f32)
          router.present(frame)
          ids = frame.accessibility.map(&.test_id)
          ids.should contain("sound-patch-input:gain")
          ids.should contain("sound-patch-input:finish")
          ids.should_not contain("sound-patch-input:signal")
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-create-control")).entity).should be_true
          created = doc.tree
          control = created["nodes"]["output_gain_2"]
          control["type"].should eq("parameter")
          control["properties"].should eq(JSON.parse(%({"value":0.65,"minimum":0,"maximum":1})))
          edge = created["edges"].as_a.find! { |item| item["from"][0] == "output_gain_2" }
          edge["to"].should eq(["output", "gain"])
          frame = editor.frame(1380_f32, 1100_f32)
          frame.accessibility.map(&.test_id).should contain("sound-slider:patch:output_gain_2")
          editor.run_command("workspace.undo").should be_true
          doc.tree.should eq(original)
          editor.run_command("workspace.redo").should be_true
          doc.tree.should eq(created)
          editor.frame(1380_f32, 1100_f32)
          mode.save
          baseline = A::Headless.new
          baseline.output.play_patch(A::SoundPatch.from_json(original))
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          samples = Slice(Float32).new(2048)
          mode.monitor.mixer.render(samples)
          samples.should eq(baseline.render(1024))
          samples.should eq(game.render(1024))
          mode.preview_patch_parameter("output_gain_2", 0.0)
          game.output.patch_parameter(cue, "output_gain_2", 0.0, frames: 240)
          mode.monitor.mixer.render(samples)
          samples.should eq(game.render(1024))
          samples[-512..].all?(&.zero?).should be_true
        end
      end

      it "exposes a patch input with a custom gameplay ID from the inspector" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          router.activate(find.call("patch-expose")).should be_true
          router.activate(find.call("patch-input:finish")).should be_true
          router.focus_entity(find.call("input:Gameplay ID")).should be_true
          router.text_command(:select_all)
          router.text_input("silence").should be_true
          router.activate(find.call("patch-create-control")).should be_true
          doc = session.document("patch").document
          doc.tree["nodes"]["silence"]["type"].should eq("trigger")
          editor.frame(1380_f32, 1100_f32)
          mode.choose_item("silence")
          editor.run_command("sound.patch_expose").should be_false
        end
      end

      it "exposes a patch input with its original implicit trigger behavior and rejects invalid edits atomically" do
        SoundSpec.project do |_, session, _|
          doc = session.document("patch").document
          original = doc.tree
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["shape","trigger"]},
             {"op":"expose_input","node":"shape","name":"trigger","id":"hit"},
             {"op":"expose_input","node":"output","name":"finish","id":"cut"}]
            JSON
          nodes = doc.tree["nodes"]
          nodes["hit"]["properties"]["on_play"].should eq(1)
          nodes["cut"]["properties"]["on_play"].should eq(0)
          baseline = A::Headless.new
          baseline.output.play_patch(A::SoundPatch.from_json(original))
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(doc.tree))
          game.render(1024).should eq(baseline.render(1024))
          game.output.patch_trigger(cue, "cut")
          game.render(1024).all?(&.zero?).should be_true
          before = doc.tree
          revision = doc.revision
          [{"tone", "frequency", "taken"}, {"pitch", "value", "fixed"}, {"output", "gain", "hit"},
           {"shape", "misspelled", "unknown"}, {"shape", "attack", "bad.id"}].each do |node, name, id|
            expect_raises(D::Error) do
              doc.apply_json([JSON.parse({op: "set_duration", seconds: 3}.to_json),
                              JSON.parse({op: "expose_input", node: node, name: name, id: id}.to_json)])
            end
            doc.tree.should eq(before)
            doc.revision.should eq(revision)
          end
        end
      end

      it "exposes a patch input on a subpatch using its instance override, port limits and trigger defaults" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          child = E::PatchGraph.starter
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_subpatch","name":"chime","value":{"patch":#{child.to_json}}},
             {"op":"add_node","type":"patch:chime","id":"bell","position":[450,200],"properties":{"pitch":330}},
             {"op":"disconnect","to":["output","signal"]},
             {"op":"connect","from":["bell","out"],"to":["output","signal"]},
             {"op":"add_render_preset","name":"Rise","value":{"frames":4096,"stream_all":false,
               "parameters":{"bell.pitch":400},"hits":{"bell.strike":[1200]},
               "curves":{"bell.pitch":[{"frame":900,"value":620,"step":false}]}}}]
            JSON
          before = doc.tree
          editor.frame(1280_f32, 900_f32)
          available = -> { mode.mode_state["audition"]["patch_graph"]["free_inputs"] }
          available.call["bell"].as_a.map(&.as_s).sort.should eq(%w[pitch strike])
          type = E::SoundDocumentType.new("soundpatch")
          ops = type.operations_schema(D::Registry.new)["items"]["oneOf"].as_a
          op = ops.find! { |item| item["properties"]["op"]["const"] == "expose_input" }
          op["required"].as_a.map(&.as_s).should eq(%w[op node name id])
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"expose_input","node":"bell","name":"pitch","id":"tuning"},
             {"op":"expose_input","node":"bell","name":"strike","id":"start"}]
            JSON
          editor.frame(1280_f32, 900_f32)
          available.call["bell"]?.should be_nil
          nodes = doc.tree["nodes"]
          nodes["tuning"]["properties"].should eq(JSON.parse(%({"value":330,"minimum":60,"maximum":1200})))
          nodes["start"]["properties"]["on_play"].should eq(1)
          nodes["tuning"]["position"].should_not eq(nodes["start"]["position"])
          doc.tree["subpatches"].should eq(before["subpatches"])
          preset = doc.tree["render_presets"]["Rise"]
          preset["parameters"]["tuning"].should eq(400)
          preset["hits"]["start"].should eq([1200])
          preset["curves"]["tuning"][0]["frame"].should eq(900)
          previous = A::Headless.new
          previous.output.play_patch(A::SoundPatch.from_json(before), preset: "Rise")
          updated = A::Headless.new
          updated.output.play_patch(A::SoundPatch.from_json(doc.tree), preset: "Rise")
          updated.render(4096).should eq(previous.render(4096))
          baseline = A::Headless.new
          baseline.output.play_patch(A::SoundPatch.from_json(before))
          mode.audition(output: false)
          samples = Slice(Float32).new(4096)
          mode.monitor.mixer.render(samples)
          samples.any? { |sample| sample != 0 }.should be_true
          samples.should eq(baseline.render(2048))
        end
      end

      it "profiles a full 128-node signal chain without changing game samples or keeping unbounded history" do
        tree = E::PatchGraph.starter
        nodes = tree["nodes"].as_h
        edges = tree["edges"].as_a
        edges.pop
        previous = "amp"
        (A::SoundPatch::LIMIT - nodes.size).times do |index|
          id = "stage_#{index}"
          nodes[id] = JSON.parse({type: "multiply", position: [index * 200, 300], properties: {b: 0.999}}.to_json)
          edges << JSON.parse({from: [previous, "out"], to: [id, "a"]}.to_json)
          previous = id
        end
        edges << JSON.parse({from: [previous, "out"], to: ["output", "signal"]}.to_json)
        patch = A::SoundPatch.from_json(tree)
        graph = E::PatchFootprint.new(patch)
        graph.active.should eq(128)
        graph.expanded.should eq(128)
        graph.operations["multiply"].should eq(123)
        game = A::Headless.new
        game.output.play_patch(patch)
        monitor = E::SoundMonitor.new
        monitor.play_patch(patch, {} of String => A::Sound, {} of String => Float64)
        pcm = Slice(Float32).new(64)
        100.times do
          monitor.mixer.render(pcm)
          pcm.should eq(game.render(32))
        end
        profile = monitor.patch_profile || fail "Expected a profile"
        profile.blocks.should eq(100)
        profile.frames.should eq(3200)
        profile.history.size.should eq(E::PatchProfile::HISTORY)
        profile.history.first.first.should eq(128)
        profile.history.last.first.should eq(3168)
        profile.elapsed_ms.should be >= 0
        profile.worst.should_not be_nil
      ensure
        monitor.try(&.close)
        game.try(&.close)
      end

      it "trims a patch clip on its waveform and matches the streamed game through loop release" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          file = session.document("patch")
          path = File.join(File.dirname(file.path), "tap.wav")
          before = File.read(path)
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"clip","id":"key","position":[0,420],"properties":{"clip":"tap.wav"}},
             {"op":"add_node","type":"trigger","id":"lift","position":[0,620]},
             {"op":"connect","from":["lift","out"],"to":["key","release"]},
             {"op":"connect","from":["key","out"],"to":["output","signal"]},
             {"op":"connect","from":["key","finished"],"to":["output","finish"]},
             {"op":"set_duration","seconds":0}]
            JSON
          mode.reveal_reference(%w[patch key]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_waveform").should be_true
          SoundSpec.await_wave(editor, mode)
          mode.select_region(128, 1920)
          frame = editor.frame(1280_f32, 900_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-trim")).entity).should be_true
          trimmed = file.document.tree
          trimmed["nodes"]["key"]["properties"]["start_time"].as_f.should eq(128 / 48000)
          editor.frame(1280_f32, 900_f32)
          mode.select_region(0, 256)
          editor.run_command("sound.patch_loop_region").should be_false
          mode.select_region(384, 896)
          editor.run_command("sound.patch_loop_region").should be_true
          looped = file.document.tree
          looped["nodes"]["key"]["properties"]["loop"].should eq(1)
          editor.run_command("workspace.undo")
          file.document.tree.should eq(trimmed)
          editor.run_command("workspace.redo")
          file.document.tree.should eq(looped)
          editor.frame(1280_f32, 900_f32)
          ranges = mode.mode_state["audition"]["patch_clips"]["region"]
          ranges["first"].should eq(128)
          ranges["limit"].should eq(1920)
          ranges["loop_first"].should eq(384)
          ranges["loop_limit"].should eq(896)
          editor.run_command("sound.patch_reset_region").should be_true
          file.document.tree["nodes"]["key"]["properties"]["loop_end"].should eq(0)
          editor.run_command("workspace.undo")
          file.document.tree.should eq(looped)
          editor.frame(1280_f32, 900_f32)
          mode.save
          File.read(path).should eq(before)
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)), streams: {"tap.wav" => A::MusicStream.new(path)})
          mode.audition(output: false)
          pcm = Slice(Float32).new(2048)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          mode.fire_patch_trigger("lift", output: false)
          game.output.patch_trigger(cue, "lift")
          2.times do
            mode.monitor.mixer.render(pcm)
            pcm.should eq(game.render(1024))
          end
          mode.monitor.sweep
          events = mode.mode_state["audition"]["patch_triggers"]
          events["key.looped"]["last_frame"].should eq(768)
          events["key.finished"]["last_frame"].should eq(2304)
          game.events.first.as(A::CueFinished).kind.finished?.should be_true
          file.dirty?.should be_false
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "only applies regions from the selected node's source and resets excluded loop points" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","type":"clip","id":"sample","position":[0,420],"properties":{"clip":"tap.wav","loop":1,"loop_start":0.01,"loop_end":0.03}},
             {"op":"add_node","type":"clip","id":"other","position":[250,420],"properties":{"clip":"long.wav"}}]
            JSON
          mode.reveal_reference(%w[patch sample]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_waveform").should be_true
          SoundSpec.await_wave(editor, mode)
          mode.select_region(64, 400)
          mode.choose_item("other")
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_trim").should be_false
          editor.run_command("sound.patch_loop_region").should be_false
          mode.choose_item("sample")
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_trim").should be_true
          props = file.document.tree["nodes"]["sample"]["properties"]
          props["loop_start"].should eq(0)
          props["loop_end"].should eq(0)
          props["loop"].should eq(1)
          editor.run_command("workspace.undo")
          file.document.tree["nodes"]["sample"]["properties"]["loop_end"].should eq(0.03)
        end
      end

      it "converts a chime into a held note, previews its stages and releases it on the same sample as the game" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          file = session.document("patch")
          original = file.document.tree.to_json
          frame = editor.frame(1280_f32, 1000_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-adsr")).entity).should be_true
          converted = file.document.tree
          converted["nodes"]["shape"]["type"].should eq("adsr")
          converted["nodes"]["shape"]["properties"].should eq(JSON.parse(original)["nodes"]["shape"]["properties"])
          converted["nodes"]["note_off"]["type"].should eq("trigger")
          converted["duration"].should eq(1.0)
          editor.run_command("workspace.undo")
          file.document.tree.to_json.should eq(original)
          editor.frame(1280_f32, 1000_f32)
          editor.run_command("sound.patch_adsr")
          file.document.tree.should eq(converted)
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},
             {"op":"set_property","node":"shape","name":"decay","value":0.01},
             {"op":"set_property","node":"shape","name":"release","value":0.02},
             {"op":"set_property","node":"shape","name":"release_curve","value":2},
             {"op":"connect","from":["shape","finished"],"to":["output","finish"]}]
            JSON
          frame = editor.frame(1280_f32, 1000_f32)
          frame.accessibility.find!(&.test_id.==("sound-adsr-curve")).label.to_s.should contain("65%")
          E::PatchGraph.schema["output_ports"]["adsr"]["finished"].should eq("trigger")
          mode.save
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          pcm = Slice(Float32).new(4096)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(2048))
          frame = editor.frame(1280_f32, 1000_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-fire:note_off")).entity).should be_true
          game.output.patch_trigger(cue, "note_off")
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(2048))
          mode.monitor.sweep
          events = mode.mode_state["audition"]["patch_triggers"]
          events["shape.peak"]["last_frame"].should eq(960)
          events["shape.sustained"]["last_frame"].should eq(1440)
          events["shape.finished"]["last_frame"].should eq(3008)
          game.events.first.as(A::CueFinished).kind.finished?.should be_true
          mode.monitor.patch_source.should be_nil
          file.dirty?.should be_false
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "preserves implicit one-shot timing when converting a bare Envelope" do
        tree = E::PatchGraph.starter
        tree["nodes"]["shape"].as_h.delete("properties")
        before = A::SoundPatch.from_json(tree).nodes.find!(&.id.==("shape"))
        E::PatchGraph.apply(tree, JSON.parse(%({"op":"convert_to_adsr","node":"shape"})))
        after = A::SoundPatch.from_json(tree).nodes.find!(&.id.==("shape"))
        after.values.first(2).should eq(before.values.first(2))
      end

      it "keeps existing triggers when converting and rejects a second conversion atomically" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse({op: "add_node", type: "trigger", id: "note_off", position: [0, 400]}.to_json)])
          editor.frame(1280_f32, 1000_f32)
          editor.run_command("sound.patch_adsr")
          converted = doc.tree.to_json
          patch = A::SoundPatch.from_json(doc.tree)
          patch.program.select(&.live_trigger?).map(&.id).sort.should eq(%w[note_off_2 strike])
          doc.tree["nodes"]["note_off"]["type"].should eq("trigger")
          expect_raises(D::Error) do
            doc.apply_json([JSON.parse({op: "convert_to_adsr", node: "shape"}.to_json)])
          end
          doc.tree.to_json.should eq(converted)
          editor.run_command("workspace.undo")
          doc.tree["nodes"]["shape"]["type"].should eq("envelope")
          doc.tree["nodes"]["note_off_2"]?.should be_nil
        end
      end

      it "wires completion events through the inspector and ends a saved clip chain on the game sample" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"clip","id":"intro","position":[0,450],"properties":{"clip":"tap.wav","speed":2}},
             {"op":"add_node","type":"clip","id":"tail","position":[240,450],"properties":{"clip":"tap.wav"}},
             {"op":"add_node","type":"add","id":"sum","position":[500,450]},
             {"op":"connect","from":["intro","out"],"to":["sum","a"]},
             {"op":"connect","from":["tail","out"],"to":["sum","b"]},
             {"op":"connect","from":["intro","finished"],"to":["tail","trigger"]},
             {"op":"connect","from":["sum","out"],"to":["output","signal"]},
             {"op":"connect","from":["tail","finished"],"to":["output","finish"]},
             {"op":"set_duration","seconds":0}]
            JSON
          schema = E::PatchGraph.schema
          schema["outputs"]["clip"].should eq("signal")
          schema["output_ports"]["clip"].as_h.keys.sort.should eq(%w[finished looped out stopped])
          schema["output_ports"]["clip"]["finished"].should eq("trigger")
          editor.frame(1280_f32, 1000_f32)
          mode.choose_item("tail")
          frame = editor.frame(1280_f32, 1000_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          link = frame.accessibility.find!(&.test_id.==("sound-source:trigger"))
          link.label.to_s.should contain("intro.finished")
          router.activate(link.entity).should be_true
          editor.frame(1280_f32, 1000_f32)
          mode.selected.should eq("intro")
          mode.save
          game = A::Headless.new
          path = File.join(File.dirname(file.path), "tap.wav")
          game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)), streams: {"tap.wav" => A::MusicStream.new(path)})
          mode.audition(output: false)
          pcm = Slice(Float32).new(1024)
          7.times do
            mode.monitor.mixer.render(pcm)
            (pcm == game.render(512)).should be_true
          end
          mode.monitor.sweep
          state = mode.mode_state["audition"]
          state["patch_triggers"]["intro.finished"]["last_frame"].should eq(1024)
          state["patch_triggers"]["tail.finished"]["last_frame"].should eq(3072)
          state["patch_profile"]["frames"].should eq(3072)
          mode.monitor.patch_source.should be_nil
          game.events.first.as(A::CueFinished).kind.finished?.should be_true
          file.dirty?.should be_false
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "auditions a long patch stream with a short hit and switches loading without editing the graph" do
        SoundSpec.project(long_clip: true, varied: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"clip","id":"bed","position":[0,500],"properties":{"clip":"long.wav","speed":4}},
             {"op":"add_node","type":"clip","id":"hit","position":[0,700],"properties":{"clip":"tap.wav","loop":1,"speed":0.75}},
             {"op":"add_node","type":"clip","id":"unused","position":[0,900],"properties":{"clip":"missing.wav"}},
             {"op":"add_node","type":"add","id":"sum","position":[500,550]},
             {"op":"connect","from":["strike","out"],"to":["hit","trigger"]},
             {"op":"connect","from":["bed","out"],"to":["sum","a"]},
             {"op":"connect","from":["hit","out"],"to":["sum","b"]},
             {"op":"connect","from":["sum","out"],"to":["output","signal"]},
             {"op":"set_duration","seconds":0}]
            JSON
          frame = editor.frame(1280_f32, 880_f32)
          mode.save
          before = file.document.revision
          game = A::Headless.new
          files = {"long.wav" => A::MusicStream.new(File.join(File.dirname(file.path), "long.wav")),
                   "tap.wav" => A::MusicStream.new(File.join(File.dirname(file.path), "tap.wav"))}
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)), streams: files)
          mode.audition(output: false)
          mode.monitor.patch_source.should_not be_nil
          pcm = Slice(Float32).new(8192)
          2.times do
            mode.monitor.mixer.render(pcm)
            (pcm == game.render(4096)).should be_true
          end
          state = mode.mode_state["audition"]
          state["patch_clips"]["loading"].should eq("auto")
          state["patch_clips"]["preloaded"].as_a.map(&.as_s).should eq(["tap.wav"])
          state["patch_clips"]["streams"].as_a.map(&.as_s).should eq(["long.wav"])
          state["pattern"]["streams"].as_a.should be_empty
          state["patch_profile"]["clip_bytes"].should eq(16384)
          state["patch_profile"]["stream_count"].should eq(1)
          state["patch_profile"]["stream_buffer_bytes"].should eq(32768)
          router = Garnet::UI::Router.new
          router.present(frame)
          item = frame.accessibility.find!(&.test_id.==("sound-patch-stream"))
          router.activate(item.entity).should be_true
          mode.monitor.patch_source.should be_nil
          game.output.stop(cue)
          game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)), streams: files)
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          (pcm == game.render(4096)).should be_true
          editor.run_command("sound.stop")
          state = mode.mode_state["audition"]
          state["patch_clips"]["loading"].should eq("stream")
          state["patch_clips"]["preloaded"].as_a.should be_empty
          state["patch_profile"]["clip_count"].should eq(0)
          state["patch_profile"]["stream_count"].should eq(2)
          state["patch_profile"]["stream_buffer_bytes"].should eq(65536)
          editor.run_command("sound.patch_auto").should be_true
          mode.mode_state["audition"]["patch_clips"]["loading"].should eq("auto")
          editor.run_command("sound.patch_stream").should be_true
          mode.open_asset("bank").should be_true
          mode.mode_state["audition"]["patch_clips"].raw.should be_nil
          mode.mode_state["audition"]["pattern"]["loading"].should eq("auto")
          file.document.revision.should eq(before)
          file.dirty?.should be_false
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "keeps per-node stream memory in the report when a patch ends inside its first block" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["amp","a"]},
             {"op":"disconnect","to":["amp","b"]},
             {"op":"add_node","type":"clip","id":"one","position":[0,500],"properties":{"clip":"tap.wav"}},
             {"op":"add_node","type":"clip","id":"two","position":[0,700],"properties":{"clip":"tap.wav"}},
             {"op":"connect","from":["one","out"],"to":["amp","a"]},
             {"op":"connect","from":["two","out"],"to":["amp","b"]},
             {"op":"set_duration","seconds":0.001}]
            JSON
          editor.frame(1280_f32, 880_f32)
          editor.run_command("sound.patch_stream").should be_true
          mode.audition(output: false)
          source = mode.monitor.patch_source || fail "Expected a streamed patch"
          mode.monitor.mixer.render(Slice(Float32).new(256))
          mode.monitor.sweep
          source.stream_buffer_bytes.should eq(0)
          state = mode.mode_state["audition"]
          state["patch_clips"]["streams"].as_a.map(&.as_s).should eq(["tap.wav"])
          profile = state["patch_profile"]
          profile["frames"].should eq(48)
          profile["stream_count"].should eq(2)
          profile["stream_buffer_bytes"].should eq(65536)
          editor.run_command("sound.patch_auto").should be_true
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(256))
          profile = mode.mode_state["audition"]["patch_profile"]
          profile["clip_count"].should eq(1)
          profile["stream_count"].should eq(0)
          profile["stream_buffer_bytes"].should eq(0)
        end
      end

      it "weights render time by frame count and counts shared clip memory once" do
        patch = A::SoundPatch.from_json(<<-JSON)
          {"format":"garnet-sound-patch-v1","version":1,"nodes":{
           "a":{"type":"clip","properties":{"clip":"a.wav"}},
           "b":{"type":"clip","properties":{"clip":"b.wav"}},
           "sum":{"type":"add"},"out":{"type":"output"}},
           "edges":[{"from":["a","out"],"to":["sum","a"]},{"from":["b","out"],"to":["sum","b"]},
                    {"from":["sum","out"],"to":["out","signal"]}]}
          JSON
        clip = A::Sound.new(Slice(Float32).new(480, 0.1_f32))
        profile = E::PatchProfile.new(48_000, patch, {"a.wav" => clip, "b.wav" => clip, "unused.wav" => clip})
        profile.clip_bytes.should eq(1920)
        profile.clip_count.should eq(1)
        profile.record(0_i64, 48, 2.0)
        profile.record(48_i64, 432, 3.0)
        profile.record(480_i64, 0, 1.0)
        profile.mean_load.should eq(0.5)
        profile.over_budget.should eq(1)
        profile.worst.try(&.load).should eq(2.0)
        profile.worst.try(&.first).should eq(0)
        profile.device_counts.should be_nil
        profile.device = A::PlaybackStats.new(1024_u64, 36_u64)
        profile.reset
        profile.device = A::PlaybackStats.new(2048_u64, 40_u64)
        profile.device_counts.should eq({consumed_frames: 1024_u64, underrun_frames: 4_u64})
        profile.over_budget.should eq(0)
      end

      it "aligns a wrapped reference after a finish pulse advances only the event ring" do
        doc = E::SoundDocument.new("soundpatch", E::PatchGraph.starter)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","type":"trigger","id":"end_note","position":[0,500]},
           {"op":"connect","from":["end_note","out"],"to":["output","finish"]}]
          JSON
        source = A::PatchSource.new(A::SoundPatch.from_json(doc.tree))
        scope = E::PatchScope.new
        scope.select("end_note", ["out"])
        scope.toggle_reference
        scope.select("output", ["out"])
        2.times { scope.next_window }
        scope.attach(source)
        source.trigger("end_note", at_frame: 24000_i64)
        source.render(Slice(Float32).new(48000), 48000).should eq(24000)
        scope.comparison.try(&.view.frames).should eq(24000)
        source.render(Slice(Float32).new(2), 48000).should eq(0)
        scope.view.try(&.first).should eq(0)
        shared = scope.comparison || raise "Missing comparison"
        shared.view.first.should eq(1)
        shared.view.frames.should eq(23999)
        shared.view.hits.should eq(0)
        scope.scrub(0.0)
        scope.reference_cursor.should be_nil
        scope.step(1)
        scope.reference_cursor.try(&.[:frame]).should eq(1)
      end

      it "snaps the shared cursor to a single reference hit inside a wide column" do
        source = A::PatchSource.new(A::SoundPatch.from_json(E::PatchGraph.starter))
        scope = E::PatchScope.new
        scope.select("strike", ["out"])
        scope.toggle_reference
        scope.select("tone", ["out"])
        scope.attach(source)
        source.trigger("strike", at_frame: 10_i64)
        source.render(Slice(Float32).new(2400), 48000)
        scope.scrub(1.1 / 192, reference: true)
        scope.cursor.try(&.[:frame]).should eq(10)
        scope.reference_cursor.try(&.[:left]).should eq(1.0)
      end

      it "measures differences on both stereo channels and skips matching samples" do
        a = A::PatchProbe.new("left", false, 4)
        b = A::PatchProbe.new("right", false, 4)
        4.times do |i|
          a.record(i.to_i64, 48000, 0.25, 0.0)
          b.record(i.to_i64, 48000, 0.25, i == 2 ? -0.5 : 0.0)
        end
        diff = E::PatchScope::Comparison.new(a, b, 0_i64, 4)
        diff.peak.should eq(0.5)
        diff.peak_frame.should eq(2)
        diff.rms.should eq(Math.sqrt(0.25 / 8))
        E::PatchScope::Comparison.new(a, b, 0_i64, 2).peak_frame.should be_nil
      end

      it "compares scope signals on the same frames and holds both across freeze, zoom and stop" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch amp]).should be_true
          editor.frame(1280_f32, 900_f32)
          doc = session.document("patch").document
          before = doc.revision
          editor.run_command("sound.patch_scope").should be_true
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 900_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-scope-reference")).entity).should be_true
          mode.choose_item("output")
          mode.audition(output: false)
          pcm = Slice(Float32).new(4096)
          mode.monitor.mixer.render(pcm)
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          frame = editor.frame(1280_f32, 900_f32)
          frame.accessibility.map(&.test_id).should contain("sound-patch-reference-trace")
          current = state.call
          current["reference"].should eq("amp")
          current["target"].should eq("output")
          delta = current["comparison"]
          delta["view"]["first"].should eq(848)
          delta["view"]["frames"].should eq(1200)
          samples = (848...2048).map { |i| pcm[i * 2].to_f64 * 4 }
          delta["peak"].as_f.should be_close(samples.max_of(&.abs), 0.00001)
          delta["rms"].as_f.should be_close(Math.sqrt(samples.sum { |v| v * v } / samples.size), 0.00001)
          editor.run_command("sound.patch_scope_difference").should be_true
          frozen = state.call
          frozen["cursor"]["frame"].should eq(delta["peak_frame"])
          frozen["reference_cursor"]["left"].as_f.should be_close(frozen["cursor"]["left"].as_f * 5, 0.00001)
          mode.monitor.mixer.render(pcm)
          state.call.should eq(frozen)
          editor.run_command("sound.patch_scope_window").should be_true
          state.call["comparison"]["view"]["first"].should eq(0)
          editor.run_command("sound.patch_scope_freeze").should be_true
          mode.monitor.mixer.render(pcm)
          state.call["comparison"]["view"]["first"].should eq(4096)
          editor.run_command("sound.stop").should be_true
          state.call["comparison"]["view"]["first"].should eq(4096)
          editor.run_command("sound.patch_scope_reference").should be_true
          state.call["comparison"].raw.should be_nil
          state.call["view"]["first"].should eq(4096)
          doc.revision.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "compares trigger arrivals on exact frames and drops a disconnected reference" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse(%({"op":"insert_router","node":"shape","name":"trigger","id":"alt","type":"trigger_sequence"}))])
          editor.frame(1280_f32, 900_f32)
          mode.select_patch_probe("patch", "alt", "a")
          editor.run_command("sound.patch_scope_reference").should be_true
          mode.select_patch_probe("patch", "alt", "b")
          mode.audition(output: false)
          pcm = Slice(Float32).new(64)
          mode.monitor.mixer.render(pcm)
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["reference"].should eq("alt.a")
          delta = state.call["comparison"]
          delta["view"]["last_hit"].should eq(0)
          delta["both"].should eq(0)
          delta["only_current"].should eq(1)
          delta["only_reference"].should eq(1)
          editor.run_command("sound.patch_scope_difference").should be_true
          state.call["cursor"]["frame"].should eq(0)
          mode.select_patch_probe("patch", "tone")
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          state.call["comparison"]["view"]["last_hit"].should eq(64)
          state.call["comparison"]["peak"].raw.should be_nil
          editor.run_command("sound.patch_scope_difference").should be_false
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["shape","trigger"]}))])
          editor.frame(1280_f32, 900_f32)
          state.call["reference"].raw.should be_nil
          state.call["comparison"].raw.should be_nil
        end
      end

      it "inspects the spectrum of a pinned oscillator around the scope cursor and clears stale readings" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch tone]).should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse(%({"op":"set_property","node":"pitch","name":"value","value":375}))])
          before = doc.revision
          editor.frame(1380_f32, 1200_f32)
          editor.run_command("sound.patch_scope").should be_true
          editor.run_command("sound.patch_scope_pin").should be_true
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(26_000))
          mode.preview_patch_parameter("pitch", 750.0)
          mode.monitor.mixer.render(Slice(Float32).new(26_000))
          mode.choose_item("output")
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["spectrum"]?.try(&.raw).should be_nil
          editor.run_command("sound.patch_scope_window").should be_true
          editor.run_command("sound.patch_scope_spectrum").should be_true
          spectrum = state.call["spectrum"]
          spectrum["frames"].should eq(4096)
          spectrum["first"].should eq(26_000 - 4096)
          spectrum["left"]["dominant_hz"].should eq(750.0)
          spectrum["right"]["dominant_hz"].should eq(750.0)
          spectrum["correlation"].as_f.should be_close(1, 0.00001)
          bus = E::SoundAnalyzer.new("reference")
          trace = mode.monitor.monitored_patch.not_nil!.probe.not_nil!
          bus.process(Slice(Float32).new(8192) { |i| trace[trace.size - 4096 + i // 2][i % 2].to_f32 }, A::SAMPLE_RATE)
          bus.measure
          spectrum["left"]["dominant_dbfs"].as_f.should be_close(bus.left.peak, 0.001)
          spectrum["right"]["rms_dbfs"].as_f.should be_close(bus.right.rms, 0.001)
          mode.monitor.analyzer.should be_nil
          frame = editor.frame(1380_f32, 1200_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-patch-spectrum")).bounds
          router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
          router.down
          router.up
          state.call["spectrum"]["cursor"].as_i.should be > 0
          state.call["status"].should eq("live")
          editor.run_command("sound.patch_scope_clear_peaks").should be_true
          state.call["spectrum"]["cursor"].raw.should be_nil
          state.call["spectrum"]["left"]["hold_dbfs"].as_a.map(&.as_f).max.should eq(E::SoundAnalyzer::FLOOR)
          editor.run_command("sound.patch_scope_next").should be_true
          state.call["cursor"]["frame"].should eq(2000)
          state.call["spectrum"]["first"].should eq(2000)
          state.call["spectrum"]["left"]["dominant_hz"].should eq(375.0)
          mode.monitor.mixer.render(Slice(Float32).new(256))
          state.call["spectrum"]["first"].should eq(2000)
          2.times { editor.run_command("sound.patch_scope_window").should be_true }
          state.call["spectrum"]["frames"].should eq(240)
          editor.run_command("sound.stop")
          state.call["spectrum"]["first"].should eq(2000)
          editor.run_command("sound.patch_scope_pin").should be_true
          state.call["spectrum"].raw.should be_nil
          mode.choose_item("strike")
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(512))
          state.call["spectrum"].raw.should be_nil
          editor.run_command("sound.patch_scope_spectrum").should be_false
          doc.revision.should eq(before)
        end
      end

      it "limits visible scope statistics to the displayed range when inspecting older samples" do
        trace = Garnet::Audio::PatchProbe.new("test", false, 480)
        480.times { |i| trace.record(i.to_i64, 48_000, i.to_f64, -i.to_f64) }
        view = E::PatchScope::View.new(trace, 5, 0)
        view.last.should eq({239.0, -239.0})
        view.low.should eq(-239)
        view.high.should eq(239)
      end

      it "pins an instance signal from Scope and locates its owner without losing a frozen trace" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1380_f32, 1100_f32)
          end
          click.call("subpatch:bell")
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"connect","from":["bell","out"],"to":["output","signal"]},
             {"op":"set_property","node":"bell","name":"pitch","value":330}]
            JSON
          editor.frame(1380_f32, 1100_f32)
          mode.choose_item("bell")
          revision = doc.revision
          click.call("patch-scope")
          editor.run_command("sound.patch_scope_inside").should be_true
          click.call("patch-scope-node:bell.pitch")
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["pinned"].should eq(true)
          state.call["target"].should eq("bell.pitch")
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(256))
          editor.run_command("sound.patch_scope_previous").should be_true
          frozen = state.call
          frozen["cursor"]["left"].should eq(330)
          mode.choose_item("output")
          state.call.should eq(frozen)
          editor.run_command("sound.patch_scope_locate").should be_true
          mode.selected.should eq("bell")
          state.call.should eq(frozen)
          click.call("patch-scope-pin")
          state.call["pinned"].should eq(false)
          state.call["target"].should eq("bell")
          doc.revision.should eq(revision)
          editor.run_command("sound.patch_scope_inside").should be_true
          click.call("patch-scope-page")
          click.call("patch-scope-node:bell.output")
          state.call["target"].should eq("bell.output")
          mode.choose_item("output")
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"connect","from":["amp","out"],"to":["output","signal"]}]
            JSON
          editor.frame(1380_f32, 1100_f32)
          state.call["target"].should eq("output")
          state.call["pinned"].should eq(false)
          editor.run_command("sound.patch_scope_inside").should be_false
        end
      end

      it "pins an event over MCP, rejects stale probes and clears only the samples after a signal edit" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_adsr").should be_true
          editor.frame(1280_f32, 900_f32)
          mode.choose_item("tone")
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          mode.mode_state["audition"]["patch_graph"]["scope_ports"]["shape"].as_a.should contain("peak")
          tool = editor.mcp_tools.find!(&.name.==("select_sound_patch_probe"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          select_probe = ->(document : String, id : String, port : String) do
            tool.run.call(JSON.parse({document: document, id: id, port: port}.to_json).as_h, deliver)
          end
          select_probe.call("patch", "shape", "peak")
          replies.last.structured.should eq(state.call)
          mode.selected.should eq("tone")
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(2400))
          before = state.call
          before["view"]["last_hit"].should eq(960)
          expect_raises(ArgumentError, /open patch/) { select_probe.call("other", "shape", "out") }
          expect_raises(ArgumentError, /active/) { select_probe.call("patch", "shape", "bad") }
          expect_raises(ArgumentError, /active/) { select_probe.call("patch", "missing", "out") }
          select_probe.call("patch", "shape", "peak")
          state.call.should eq(before)
          doc = session.document("patch").document
          doc.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.5}))])
          editor.frame(1280_f32, 900_f32)
          state.call["view"].raw.should be_nil
          state.call["target"].should eq("shape.peak")
          editor.run_command("sound.patch_scope_pin").should be_true
          state.call["target"].should eq("tone")
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["tone","frequency"]}))])
          expect_raises(ArgumentError, /active/) { select_probe.call("patch", "pitch", "out") }
        end
      end

      it "follows the selected patch signal, freezes, zooms and keeps the trace after Stop" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse({op: "add_node", type: "noise", id: "spare", position: [800, 300]}.to_json)])
          before = doc.revision
          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-scope")).entity).should be_true
          mode.choose_item("pitch")
          mode.audition(output: false)
          pcm = Slice(Float32).new(960)
          mode.monitor.mixer.render(pcm)
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["view"]["last"].should eq([440.0, 440.0])
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.map(&.test_id).should contain("sound-patch-trace")
          editor.run_command("sound.patch_scope_freeze").should be_true
          mode.preview_patch_parameter("pitch", 880.0)
          mode.monitor.mixer.render(pcm)
          state.call["view"]["last"].should eq([440.0, 440.0])
          editor.run_command("sound.patch_scope_freeze").should be_true
          mode.monitor.mixer.render(pcm)
          state.call["view"]["first"].should eq(960)
          state.call["view"]["last"].should eq([880.0, 880.0])
          mode.choose_item("spare")
          mode.monitor.monitored_patch.not_nil!.probe.should be_nil
          state.call["view"].raw.should be_nil
          mode.choose_item("strike")
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          state.call["view"]["hits"].should eq(1)
          state.call["view"]["last_hit"].should eq(1440)
          editor.run_command("sound.stop").should be_true
          editor.run_command("sound.patch_scope_window").should be_true
          state.call["status"].should eq("held")
          state.call["window_ms"].should eq(100)
          state.call["view"]["first"].should eq(1440)
          doc.revision.should eq(before)
          mode.open_asset("mix").should be_true
          state.call.raw.should be_nil
          editor.run_command("sound.patch_scope").should be_false
        ensure
          router.try(&.close)
        end
      end

      it "scrubs a frozen patch scope at sample resolution without stopping playback" do
        SoundSpec.project do |editor, _, mode|
          mode.reveal_reference(%w[patch output]).should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.patch_scope").should be_true
          mode.audition(output: false)
          samples = Slice(Float32).new(48_000)
          mode.monitor.mixer.render(samples)
          frame = editor.frame(1280_f32, 960_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-patch-trace")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + bounds.width * 0.25_f32, y)
          router.down
          router.move(bounds.x + bounds.width * 0.5_f32, y)
          router.up
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["status"].should eq("frozen")
          at = state.call["cursor"]["frame"].as_i
          at.should be_close(23_400, 1)
          state.call["cursor"]["left"].as_f.should be_close(samples[at * 2], 0.000001)
          mode.monitor.mixer.render(Slice(Float32).new(1024))
          mode.monitor.monitored_patch.not_nil!.frame.should eq(24_512)
          editor.run_command("sound.patch_scope_previous").should be_true
          state.call["cursor"]["frame"].should eq(at - 1)
          editor.run_command("sound.patch_scope_next").should be_true
          state.call["cursor"]["frame"].should eq(at)
          3.times { editor.run_command("sound.patch_scope_window").should be_true }
          state.call["view"]["frames"].should eq(240)
          state.call["view"]["first"].as_i.should eq(at - 120)
          editor.run_command("sound.patch_scope_freeze").should be_true
          state.call["cursor"].raw.should be_nil
          mode.monitor.mixer.render(Slice(Float32).new(256))
          state.call["view"]["first"].should eq(24_512)
          editor.run_command("sound.stop")
          held = editor.frame(1280_f32, 960_f32)
          held.accessibility.map(&.test_id).should_not contain("sound-patch-scope-freeze")
          editor.run_command("sound.patch_scope_freeze").should be_false
          editor.run_command("sound.patch_scope_peak").should be_true
          state.call["cursor"]["left"].as_f.abs.should be_close({state.call["view"]["minimum"].as_f.abs, state.call["view"]["maximum"].as_f.abs}.max, 0.000001)
        ensure
          router.try(&.close)
        end
      end

      it "steps between individual patch scope hits across window boundaries" do
        SoundSpec.project do |editor, _, mode|
          mode.reveal_reference(%w[patch strike]).should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.patch_scope").should be_true
          mode.audition(output: false)
          source = mode.monitor.monitored_patch.not_nil!
          source.trigger("strike", at_frame: 77_i64)
          source.trigger("strike", at_frame: 78_i64)
          mode.monitor.mixer.render(Slice(Float32).new(6400))
          state = -> { mode.mode_state["audition"]["patch_scope"] }
          state.call["view"]["hits"].should eq(0)
          editor.run_command("sound.patch_scope_peak").should be_false
          editor.run_command("sound.patch_scope_previous").should be_true
          state.call["cursor"]["frame"].should eq(78)
          state.call["view"]["first"].should eq(0)
          editor.run_command("sound.patch_scope_previous").should be_true
          state.call["cursor"]["frame"].should eq(77)
          editor.run_command("sound.patch_scope_next").should be_true
          state.call["cursor"]["frame"].should eq(78)
          frame = editor.frame(1280_f32, 960_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-patch-trace")).bounds
          # Frames 77 and 78 share column 12. Click near its leading edge.
          router.move(bounds.x + bounds.width * (12.1_f32 / 192), bounds.y + bounds.height / 2)
          router.down
          router.up
          state.call["cursor"]["frame"].should eq(77)
          mode.choose_item("shape")
          state.call["cursor"].raw.should be_nil
          state.call["status"].should eq("live")
        ensure
          router.try(&.close)
        end
      end

      it "switches the patch scope to a single-sample envelope event and invalidates it on an edit" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_adsr").should be_true
          editor.frame(1280_f32, 900_f32)
          mode.choose_item("shape")
          editor.run_command("sound.patch_scope").should be_true
          editor.run_command("sound.patch_scope_port").should be_true
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(2400))
          scope = mode.mode_state["audition"]["patch_scope"]
          scope["port"].should eq("peak")
          scope["view"]["hits"].should eq(1)
          scope["view"]["last_hit"].should eq(960)
          trace = mode.monitor.monitored_patch.not_nil!.probe.not_nil!
          E::PatchScope::View.new(trace, 25).columns.count(&.high_l.positive?).should eq(1)
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.5}))])
          editor.frame(1280_f32, 900_f32)
          mode.mode_state["audition"]["patch_scope"]["view"].raw.should be_nil
          mode.monitor.monitored_patch.should be_nil
        end
      end

      it "scopes a patch preview from its first sample without changing dry or mixed audio" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.choose_item("output")
          editor.run_command("sound.patch_scope").should be_true
          [false, true].each do |mixed|
            mode.preview_patch_render(output: false, mix: mixed)
            pcm = Slice(Float32).new(3200)
            mode.monitor.output_mixer.render(pcm)
            view = mode.mode_state["audition"]["patch_scope"]["view"]
            view["first"].should eq(400)
            view["frames"].should eq(1200)
            view["last"][0].as_f.should be_close(pcm[-2], 0.000001)
            view["maximum"].as_f.should be_close(pcm[800..].max, 0.000001)
            editor.run_command("sound.stop").should be_true
          end
          mode.audition(output: false)
          editor.run_command("sound.patch_scope").should be_true
          mode.monitor.monitored_patch.not_nil!.probe.should be_nil
        end
      end

      it "locates disconnected nodes and resets measurements without restarting a patch" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json([JSON.parse({op: "add_node", type: "noise", id: "spare", position: [800, 300]}.to_json)])
          editor.frame(1280_f32, 820_f32)
          before = file.document.revision
          editor.run_command("sound.patch_profile")
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.any? { |item| item.test_id == "sound-patch-load" }.should be_true
          graph = mode.mode_state["audition"]["patch_graph"]
          graph["active"].should eq(6)
          graph["expanded"].should eq(7)
          graph["disconnected"].as_a.map(&.as_s).should eq(["spare"])
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-locate:spare")).entity).should be_true
          editor.frame(1280_f32, 820_f32)
          mode.selected.should eq("spare")
          mode.audition(output: false)
          pcm = Slice(Float32).new(256)
          mode.monitor.mixer.render(pcm)
          mode.mode_state["audition"]["patch_profile"]["frames"].should eq(128)
          editor.run_command("sound.patch_reset_profile")
          mode.mode_state["audition"]["patch_profile"]["worst"].raw.should be_nil
          mode.monitor.mixer.render(pcm)
          editor.run_command("sound.stop")
          data = mode.mode_state["audition"]["patch_profile"]
          data["history"][0]["first"].should eq(128)
          data["frames"].should eq(128)
          file.document.revision.should eq(before)
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.mode_state["audition"]["patch_graph"]["active"].should eq(6)
          mode.open_asset("mix").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.mode_state["audition"]["patch_profile"].raw.should be_nil
          mode.mode_state["audition"]["patch_graph"].raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "uses a source patch twice, keeps overrides across a refresh and undoes it in one step" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1380_f32, 1100_f32)
          end
          click.call("subpatch:bell")
          mode.selected.should eq("bell")
          click.call("subpatch:bell")
          mode.selected.should eq("bell_2")
          tree = file.document.tree
          tree["subpatches"].as_h.size.should eq(1)
          tree["subpatches"]["bell"]["patch"]["nodes"]["sample"]["properties"]["clip"].should eq("tap.wav")
          selection = JSON.parse(mode.attachment_sources.last.capture.text)
          selection["definition"]["source"].should eq(session.database.entry("bell").guid)
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"add","id":"sum","position":[500,550]},
             {"op":"connect","from":["bell","out"],"to":["sum","a"]},
             {"op":"connect","from":["bell_2","out"],"to":["sum","b"]},
             {"op":"connect","from":["sum","out"],"to":["output","signal"]},
             {"op":"connect","from":["strike","out"],"to":["bell","strike"]},
             {"op":"set_property","node":"bell_2","name":"pitch","value":330}]
            JSON
          frame = editor.frame(1380_f32, 1100_f32)
          graph = mode.mode_state["audition"]["patch_graph"]
          graph["instances"]["bell"].should eq(6)
          graph["instances"]["bell_2"].should eq(6)
          graph["active"].should eq(15)
          graph["expanded"].should eq(19)
          frame.accessibility.any? { |item| item.test_id == "sound-patch-fire:bell_2.strike" }.should be_true
          frame.accessibility.any? { |item| item.test_id == "sound-patch-fire:bell.strike" }.should be_false
          mode.save
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          pcm = Slice(Float32).new(2048)
          mode.monitor.mixer.render(pcm)
          pcm.max.should be > 0.01
          pcm.should eq(game.render(1024))
          mode.preview_patch_parameter("bell.pitch", 500.0)
          game.output.patch_parameter(cue, "bell.pitch", 500.0, frames: 240)
          click.call("patch-fire:bell_2.strike")
          game.output.patch_trigger(cue, "bell_2.strike")
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          file.dirty?.should be_false

          before = file.document.tree
          source = session.document("bell")
          source.document.apply_json([JSON.parse({op: "set_property", node: "pitch", name: "value", value: 550}.to_json)])
          editor.run_command("sound.patch_refresh")
          file.document.tree.should eq(before)
          source.save
          click.call("patch-refresh")
          mode.monitor.patch_source.should be_nil
          program = A::SoundPatch.from_json(file.document.tree).program
          program.find!(&.id.==("bell.pitch")).values.first.should eq(550)
          program.find!(&.id.==("bell_2.pitch")).values.first.should eq(330)
          editor.run_command("workspace.undo")
          file.document.tree.should eq(before)
          editor.frame(1380_f32, 1100_f32)
          click.call("patch-reset:pitch")
          A::SoundPatch.from_json(file.document.tree).program.find!(&.id.==("bell_2.pitch")).values.first.should eq(440)
          click.call("patch-open-source")
          mode.mode_state["document"].should eq("bell")
        ensure
          game.try(&.close)
        end
      end

      it "auditions a nested clip relative to the parent and removes an unused definition without deleting its source" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          source = session.document("bell")
          source.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"connect","from":["sample","out"],"to":["output","signal"]}]
            JSON
          source.save
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.use_subpatch("bell")
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["output","signal"]},
             {"op":"connect","from":["bell","out"],"to":["output","signal"]}]
            JSON
          end_frame = editor.frame(1280_f32, 820_f32)
          end_frame.accessibility.any? { |item| item.test_id == "sound-patch-forget:bell" }.should be_false
          mode.audition(output: false)
          pcm = Slice(Float32).new(128)
          mode.monitor.mixer.render(pcm)
          pcm.first.should be_close(0.008, 0.0001)
          file.document.apply_json([JSON.parse({op: "remove_node", id: "bell"}.to_json)])
          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-forget:bell")).entity).should be_true
          editor.frame(1280_f32, 820_f32)
          file.document.tree["subpatches"].as_h.should be_empty
          File.exists?(source.path).should be_true
          editor.run_command("workspace.undo")
          file.document.tree["subpatches"].as_h.has_key?("bell").should be_true
        end
      end

      it "protects connected instances from incompatible refresh, removal and circular source links" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.use_subpatch("bell")
          editor.frame(1280_f32, 820_f32)
          file = session.document("patch")
          file.document.apply_json([JSON.parse({op: "connect", from: ["strike", "out"], to: ["bell", "strike"]}.to_json)])
          editor.frame(1280_f32, 820_f32)
          mode.save
          source = session.document("bell")
          source.document.apply_json([JSON.parse({op: "remove_node", id: "strike"}.to_json)])
          source.save
          before = file.document.tree
          editor.run_command("sound.patch_refresh")
          file.document.tree.should eq(before)
          expect_raises(D::Error) { file.document.apply_json([JSON.parse({op: "remove_subpatch", name: "bell"}.to_json)]) }
          file.document.tree.should eq(before)
          mode.open_asset("bell").should be_true
          editor.frame(1280_f32, 820_f32)
          mode.use_subpatch("patch")
          source.document.tree["subpatches"]?.should be_nil
        end
      end

      it "stops patch playback at the frozen end even with a later trigger" do
        patch = A::SoundPatch.from_json(E::PatchGraph.starter)
        voice = A::PatchSource.new(patch)
        changes = [E::PatchPerformance::Change.new(12_i64, "strike", nil)]
        sequence = E::PatchSequence.new(voice, 4, changes)
        pcm = Slice(Float32).new(32, 2_f32)
        sequence.render(pcm, A::SAMPLE_RATE).should eq(4)
        pcm[8..].all? { |sample| sample == 2_f32 }.should be_true
        sequence.finished?.should be_true
      ensure
        sequence.try(&.close)
      end

      it "bounds performance history and refuses incomplete replays" do
        patch = A::SoundPatch.from_json(E::PatchGraph.starter)
        clock = E::PatchProfile.new(A::SAMPLE_RATE, patch, {} of String => A::Sound)
        history = E::PatchPerformance.new(clock, {} of String => Float64, false)
        clock.record(0_i64, 10, 0.1)
        E::PatchPerformance::MAX_CHANGES.times { history.remember("strike") }
        history.ready?.should be_true
        history.remember("strike")
        history.ready?.should be_false
        history.changes.size.should eq(E::PatchPerformance::MAX_CHANGES)
        history.problem.to_s.should contain("changes")
        long = E::PatchPerformance.new(clock, {} of String => Float64, false)
        clock.record(10_i64, E::SoundTake::LIMIT - 10, 0.1)
        long.ready?.should be_true
        clock.record(E::SoundTake::LIMIT.to_i64, 1, 0.1)
        long.ready?.should be_false
        long.problem.to_s.should contain("minutes")
      end

      it "plays patch presets through the project mix and records the same samples as the game" do
        SoundSpec.project do |editor, session, mode|
          mix = session.document("mix").document
          mix.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"sfx","gain":0.5},
             {"op":"add_effect","bus":"sfx","effect":{"type":"volume","params":{"gain":0.5,"smoothing_seconds":0}}}]
            JSON
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          preset = JSON.parse(<<-JSON)
            {"frames":6107,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[2190]},
             "curves":{"pitch":[{"frame":0,"value":440,"step":true},{"frame":37,"value":220,"step":false},
             {"frame":2057,"value":660,"step":true},{"frame":4000,"value":880,"step":false}]}}
            JSON
          file.document.apply_json([JSON.parse({op: "add_render_preset", name: "Jump", value: preset}.to_json)])
          editor.frame(1280_f32, 960_f32)
          mode.preview_patch_parameter("pitch", 110.0)
          mode.preview_render_preset(output: false)
          dry = Slice(Float32).new(12214)
          mode.monitor.output_mixer.render(dry)
          editor.run_command("sound.stop")
          mode.monitor.mixer.render(Slice(Float32).new(6000))
          editor.run_command("sound.record_mix").should be_true
          editor.run_command("sound.preview_preset").should be_false
          mode.preview_render_preset(output: false, mix: true)
          mode.monitor.output_mixer.should be(mode.monitor.mixer)
          state = -> { mode.mode_state["audition"] }
          state.call["patch_preview"]["bus"].should eq("sfx")
          state.call["patch_preview"]["position"].should eq(0)
          pcm = Slice(Float32).new(dry.size)
          mode.monitor.output_mixer.render(pcm[0, 202])
          state.call["patch_preview"]["position"].should eq(101)
          editor.run_command("sound.mix_preset").should be_false
          mode.preview_render_preset(output: false, mix: true)
          mode.monitor.output_mixer.render(pcm[202..])
          mode.monitor.sweep
          state.call["patch_preview"].raw.should be_nil
          state.call["patch_profile"]["frames"].should eq(6107)
          state.call["patch_triggers"]["strike"]["last_frame"].should eq(2190)
          state.call["patch_parameters"]["pitch"].should eq(110)
          editor.run_command("sound.end_take").should be_true
          game = A::Headless.new(A::Output.new(mixer_config: A::MixerConfig.from_json(mix.tree)))
          game.output.play_patch(A::SoundPatch.from_json(file.document.tree), preset: "Jump")
          (pcm == game.render(6107)).should be_true
          pcm.max.should be_close(dry.max * 0.25, 0.00001)
          take = mode.monitor.mixer.take || fail "Missing mix"
          take.frames.should eq(6107)
          recorded = Slice(Float32).new(pcm.size)
          take.source.render(recorded, A::SAMPLE_RATE)
          (recorded == pcm).should be_true
        ensure
          game.try(&.close)
        end
      end

      it "replays an interrupted live ramp into armed stems without changing the original performance" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("mix").should be_true
          mode.choose_item("sfx")
          editor.run_command("sound.arm_bus_pre").should be_true
          mode.choose_item("master")
          editor.run_command("sound.arm_bus").should be_true
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.audition(output: false)
          original = Slice(Float32).new(2048)
          monitor = mode.monitor
          monitor.mixer.render(original[0, 128])
          mode.preview_patch_parameter("pitch", 660.0)
          monitor.mixer.render(original[128, 122])
          mode.preview_patch_parameter("pitch", 330.0)
          monitor.mixer.render(original[250..])
          editor.run_command("sound.stop")
          original.max.should be > 0
          performance = mode.mode_state["audition"]["last_play"]
          monitor.mixer.gain(monitor.buses["sfx"], 0.5)
          editor.run_command("sound.record_stems").should be_true
          frame = editor.frame(1280_f32, 960_f32)
          frame.accessibility.find!(&.test_id.==("sound-mix-last-play"))
          frame.accessibility.any?(&.test_id.==("sound-preview-last-play")).should be_false
          mode.preview_last_play(output: false, mix: true)
          mixed = Slice(Float32).new(original.size)
          monitor.mixer.render(mixed)
          editor.run_command("sound.end_take").should be_true
          monitor.mixer.takes.size.should eq(2)
          monitor.mixer.takes.each do |take|
            buffer = Slice(Float32).new(original.size)
            take.source.render(buffer, A::SAMPLE_RATE)
            (buffer == (take.bus ? original : mixed)).should be_true
          end
          mixed.max.should be_close(original.max * 0.5, 0.00001)
          mode.mode_state["audition"]["last_play"].should eq(performance)
        end
      end

      it "previews an automated patch preset immediately and matches a dry render across buffer sizes" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          preset = JSON.parse(<<-JSON)
            {"frames":6107,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[2190]},
             "curves":{"pitch":[{"frame":0,"value":440,"step":true},{"frame":37,"value":220,"step":false},
             {"frame":2057,"value":660,"step":true},{"frame":4000,"value":880,"step":false}]}}
            JSON
          file.document.apply_json([JSON.parse({op: "add_render_preset", name: "Jump", value: preset}.to_json)])
          frame = editor.frame(1280_f32, 960_f32)
          frame.accessibility.find!(&.test_id.==("sound-preview-render"))
          revision = file.document.revision
          mode.preview_patch_parameter("pitch", 110.0)
          mode.monitor.mixer.gain(mode.monitor.mixer.master, 0_f32)
          mode.preview_render_preset(output: false)
          state = -> { mode.mode_state["audition"] }
          state.call["patch_preview"]["preset"].should eq("Jump")
          state.call["patch_preview"]["bus"].raw.should be_nil
          state.call["patch_preview"]["position"].should eq(0)
          state.call["patch_parameters"]["pitch"].should eq(110)
          state.call["patch_render_job"].raw.should be_nil
          state.call["recording"].raw.should be_nil
          mode.monitor.previewing_take?.should be_false
          editor.run_command("sound.record_mix").should be_false
          output = Slice(Float32).new(13_000)
          dry = mode.monitor.output_mixer
          dry.render(output[0, 74])
          state.call["patch_preview"]["position"].should eq(37)
          mode.preview_patch_parameter("pitch", 220.0)
          dry.render(output[74, 4040])
          dry.render(output[4114..])
          state.call["patch_preview"]["position"].should eq(6107)
          output[12214..].all?(&.zero?).should be_true
          output.max.should be > 0
          mode.preview_render_preset(output: false)
          replay = Slice(Float32).new(2048)
          mode.monitor.output_mixer.render(replay)
          replay.should eq(output[0, 2048])
          editor.run_command("sound.stop")
          state.call["patch_preview"].raw.should be_nil
          mode.monitor.output_mixer.should be(mode.monitor.mixer)
          editor.run_command("sound.render_preset").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected rendered take"
          pcm = Slice(Float32).new(12214)
          take.source.render(pcm, A::SAMPLE_RATE).should eq(6107)
          pcm.should eq(output[0, 12214])
          editor.run_command("sound.reverse_take").should be_true
          mode.preview_take(output: false)
          mode.monitor.previewing_take?.should be_true
          mode.preview_render_preset(output: false)
          mode.monitor.previewing_take?.should be_false
          mode.monitor.output_mixer.render(replay)
          replay.should eq(output[0, 2048])
          mode.monitor.mixer.take.should be(take)
          take.reversed?.should be_true
          editor.run_command("sound.render_preset").should be_false
          editor.run_command("sound.undo_take").should be_true
          take.reversed?.should be_false
          mode.preview_take(output: false)
          state.call["patch_preview"].raw.should be_nil
          mode.monitor.output_mixer.render(replay)
          replay.should eq(output[0, 2048])
          file.document.revision.should eq(revision)
        end
      end

      it "previews timed streaming patch clips and protects armed recordings" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"clip","id":"hit","position":[0,500],"properties":{"clip":"tap.wav"}},
             {"op":"connect","from":["strike","out"],"to":["hit","trigger"]},
             {"op":"connect","from":["hit","out"],"to":["output","signal"]}]
            JSON
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_stream").should be_true
          mode.preview_patch_render("0.125", {"strike" => "0.03, 0.09"}, output: false)
          dry = mode.monitor.output_mixer
          mode.preview_patch_render("0.01", {"strike" => "1"}, output: false)
          mode.monitor.output_mixer.should be(dry)
          pcm = Slice(Float32).new(12000)
          dry.render(pcm[0, 3612])
          dry.render(pcm[3612..])
          game = A::Headless.new
          path = File.join(File.dirname(file.path), "tap.wav")
          cue = game.output.play_patch(A::SoundPatch.from_json(file.document.tree), streams: {"tap.wav" => A::MusicStream.new(path)})
          game.output.patch_trigger(cue, "strike", at_frame: 1440_i64)
          game.output.patch_trigger(cue, "strike", at_frame: 4320_i64)
          pcm.should eq(game.render(6000))
          editor.run_command("sound.stop")
          editor.run_command("sound.record_mix").should be_true
          editor.run_command("sound.preview_render").should be_false
          mode.preview_patch_render(output: false)
          mode.monitor.patch_preview.should be_nil
          mode.monitor.mixer.take.try(&.active?).should be_true
          mode.preview_patch_render("0.125", {"strike" => "0.03, 0.09"}, output: false, mix: true)
          mixed = Slice(Float32).new(pcm.size)
          mode.monitor.mixer.render(mixed)
          (mixed == pcm).should be_true
          mode.mode_state["audition"]["patch_profile"]["stream_count"].should eq(1)
          mode.monitor.mixer.take.try(&.frames).should eq(6000)
        ensure
          game.try(&.close)
        end
      end

      it "previews patch options through an early finish and leaves the recovered performance intact" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_adsr").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},
             {"op":"set_property","node":"shape","name":"release","value":0.02},
             {"op":"connect","from":["shape","finished"],"to":["output","finish"]}]
            JSON
          editor.frame(1280_f32, 900_f32)
          mode.audition(output: false)
          live = Slice(Float32).new(5000)
          mode.monitor.mixer.render(live[0, 862])
          mode.preview_patch_parameter("pitch", 880.0)
          mode.monitor.mixer.render(live[862..])
          state = -> { mode.mode_state["audition"] }
          performance = state.call["last_play"]
          mode.preview_patch_render("5", {"note_off" => "0.25"}, output: false)
          state.call["patch_preview"]["kind"].should eq("options")
          state.call["patch_preview"]["frames"].should eq(240_000)
          out_pcm = Slice(Float32).new(30_000)
          mode.monitor.output_mixer.render(out_pcm)
          state.call["patch_preview"]["frames"].should eq(12_960)
          out_pcm[25_920..].all?(&.zero?).should be_true
          mode.preview_last_play(output: false)
          state.call["patch_preview"]["kind"].should eq("last_play")
          mode.monitor.output_mixer.render(out_pcm)
          out_pcm[0, 5000].should eq(live)
          out_pcm[5000..].all?(&.zero?).should be_true
          state.call["last_play"].should eq(performance)
          mode.open_asset("mix").should be_true
          state.call["patch_preview"].raw.should be_nil
          state.call["recording"].raw.should be_nil
        end
      end

      it "recalls Sound render presets across assets and renders a saved variation without touching a live voice" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          click = ->(id : String) { router.activate(find.call(id)).should be_true }
          type = ->(label : String, text : String) do
            router.focus_entity(find.call("input:#{label}")).should be_true
            router.text_command(:select_all)
            router.text_input(text).should be_true
          end
          click.call("render-options")
          mode.preview_patch_parameter("pitch", 330.0)
          type.call("Maximum seconds", "0.125")
          type.call("Key frame", "2481")
          type.call("Key value", "660")
          click.call("add-render-key")
          type.call("Fire strike at", "0.03125, 0.0625")
          click.call("render-presets")
          type.call("Render preset name", "Rise")
          click.call("save-render-preset")
          stored = file.document.tree["render_presets"]["Rise"]
          stored["frames"].should eq(6000)
          stored["hits"]["strike"].should eq([1500, 3000])
          stored["curves"]["pitch"][0]["frame"].should eq(2481)
          stored["parameters"]["pitch"].should eq(330.0)
          file.save
          reopened = E::SoundDocumentType.new("soundpatch").open(D::Registry.new, File.read(file.path))
          reopened.tree["render_presets"]["Rise"].should eq(stored)
          mode.open_asset("mix").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.preview_patch_parameter("pitch", 110.0)
          mode.audition(output: false)
          live = mode.monitor.patch_source || fail "Expected active patch"
          editor.run_command("sound.render_preset").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          mode.monitor.patch_source.should be(live)
          mode.mode_state["audition"]["patch_parameters"]["pitch"].should eq(110.0)
          reference = Slice(Float32).new(12_000)
          mode.monitor.mixer.take.not_nil!.source.render(reference, A::SAMPLE_RATE).should eq(6000)
          editor.run_command("sound.discard_take")
          editor.run_command("sound.load_render_preset").should be_true
          mode.mode_state["audition"]["patch_parameters"]["pitch"].should eq(330.0)
          mode.mode_state["audition"]["patch_automation"].should eq(stored["curves"])
          mode.mode_state["audition"]["patch_hits"]["strike"]["frames"].should eq([1500, 3000])
          file.dirty?.should be_false
          editor.run_command("sound.render_patch").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          output = Slice(Float32).new(12_000)
          mode.monitor.mixer.take.not_nil!.source.render(output, A::SAMPLE_RATE).should eq(6000)
          output.should eq(reference)
          editor.run_command("sound.discard_take")
          click.call("delete-render-preset")
          editor.run_command("sound.render_preset").should be_false
          editor.run_command("workspace.undo").should be_true
          file.document.tree["render_presets"]["Rise"].should eq(stored)
        ensure
          router.try(&.close)
        end
      end

      it "cycles and updates render presets independently with undo and schema discovery" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          type = E::SoundDocumentType.new("soundpatch")
          registry = D::Registry.new
          schema = type.operations_schema(registry)["items"]["oneOf"].as_a
          ops = schema.map(&.["properties"])
          add = ops.find! { |item| item["op"]["const"] == "add_render_preset" }
          add["value"].should eq(type.document_schema(registry)["properties"]["render_presets"]["additionalProperties"])
          %w[Rise Fall].each do |name|
            preset = {frames: 9000, parameters: {"pitch" => 330}, stream_all: true, hits: {"strike" => [1200]}, curves: JSON.parse("{}")}
            doc.apply_json([JSON.parse({op: "add_render_preset", name: name, value: preset}.to_json)])
          end
          editor.frame(1280_f32, 900_f32)
          mode.mode_state["audition"]["render_presets"]["selected"].should eq("Fall")
          editor.run_command("sound.next_render_preset").should be_true
          mode.mode_state["audition"]["render_presets"]["selected"].should eq("Rise")
          editor.run_command("sound.load_render_preset").should be_true
          mode.mode_state["audition"]["patch_clips"]["loading"].should eq("stream")
          mode.preview_patch_parameter("pitch", 550.0)
          frame = editor.frame(1280_f32, 900_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-update-render-preset")).entity).should be_true
          doc.tree["render_presets"]["Rise"]["parameters"]["pitch"].should eq(550)
          doc.tree["render_presets"]["Fall"]["parameters"]["pitch"].should eq(330)
          doc.undo.should be_true
          doc.tree["render_presets"]["Rise"]["parameters"]["pitch"].should eq(330)
          doc.redo.should be_true
          doc.tree["render_presets"]["Rise"]["parameters"]["pitch"].should eq(550)
        ensure
          router.try(&.close)
        end
      end

      it "rejects invalid render presets atomically and leaves stale presets repairable after graph changes" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 900_f32)
          file = session.document("patch")
          doc = file.document
          preset = JSON.parse(%({"frames":2400,"parameters":{"pitch":880},"stream_all":false,"hits":{"strike":[11]},"curves":{"pitch":[{"frame":128,"value":440,"step":true}]}}))
          add = JSON.parse({op: "add_render_preset", name: "Hit", value: preset}.to_json)
          doc.apply_json([add])
          saved = doc.tree
          expect_raises(D::Error) { doc.apply_json([add]) }
          [%({"pitch":[{"frame":2400,"value":440,"step":true}]}), %({"pitch":[{"frame":0,"value":20,"step":false}]}),
           %({"tone":[{"frame":0,"value":440,"step":false}]}), %({"pitch":[{"frame":1,"value":440,"step":true},{"frame":1,"value":440,"step":false}]})].each do |bad|
            update = add.clone
            update.as_h["op"] = JSON::Any.new("update_render_preset")
            update["value"].as_h["curves"] = JSON.parse(bad)
            expect_raises(D::Error) { doc.apply_json([update]) }
            doc.tree.should eq(saved)
          end
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["tone","frequency"]}))])
          editor.frame(1280_f32, 900_f32)
          mode.mode_state["audition"]["render_presets"]["error"].as_s.should contain("pitch")
          editor.run_command("sound.load_render_preset").should be_false
          editor.run_command("sound.render_preset").should be_false
          doc.apply_json([JSON.parse(%({"op":"remove_render_preset","name":"Hit"}))])
          doc.tree["render_presets"]?.should be_nil
        end
      end

      it "automates patch renders with exact ramps, steps and hits independently of live controls" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 900_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          key = ->(at : String, value : String) do
            {"Key frame" => at, "Key value" => value}.each do |label, text|
              router.focus_entity(find.call("input:#{label}")).should be_true
              router.text_command(:select_all)
              router.text_input(text).should be_true
            end
            router.activate(find.call("add-render-key")).should be_true
          end
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","type":"parameter","id":"level","position":[0,500],"properties":{"minimum":0,"maximum":1,"value":0.1}},
             {"op":"connect","from":["level","out"],"to":["output","gain"]}]
            JSON
          router.activate(find.call("render-options")).should be_true
          router.activate(find.call("render-lane:level")).should be_true
          key.call("0", "0.5")
          key.call("2311", "0.125")
          router.activate(find.call("render-lane:pitch")).should be_true
          mode.preview_patch_parameter("pitch", 330.0)
          revision = file.document.revision
          key.call("2311", "880")
          key.call("2311", "440")
          key.call("222", "1201")
          key.call("2312", "220")
          router.activate(find.call("previous-render-key")).should be_true
          router.activate(find.call("next-render-key")).should be_true
          router.activate(find.call("step-render-key")).should be_true
          key.call("3589", "660")
          editor.run_command("sound.undo_render_curve").should be_true
          editor.run_command("sound.redo_render_curve").should be_true
          keys = mode.mode_state["audition"]["patch_automation"]["pitch"].as_a
          keys.map(&.["frame"].as_i).should eq([2311, 2312, 3589])
          mode.render_patch("0.05")
          mode.mode_state["audition"]["patch_render_job"].raw.should be_nil
          mode.render_patch("0.1", {"strike" => "0.05"})
          mode.preview_patch_parameter("pitch", 110.0)
          mode.open_asset("mix").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected automated take"
          pcm = Slice(Float32).new(9600)
          take.source.render(pcm, A::SAMPLE_RATE).should eq(4800)
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(file.document.tree), parameters: {"pitch" => 330.0, "level" => 0.5})
          game.output.patch_trigger(cue, "strike", at_frame: 2400_i64)
          pcm[0, 2].should eq(game.render(1))
          game.output.patch_parameter(cue, "pitch", 880.0, 2311)
          game.output.patch_parameter(cue, "level", 0.125, 2311)
          pcm[2, 4622].should eq(game.render(2311))
          game.output.patch_parameter(cue, "pitch", 220.0)
          pcm[4624, 2].should eq(game.render(1))
          game.output.patch_parameter(cue, "pitch", 660.0, 1277)
          pcm[4626..].should eq(game.render(2487))
          file.document.revision.should eq(revision)
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "retains dense, overlapping and outlying hits and lets the user recover invalid input" do
        frames = Array(Int64).new(256) { |i| (i * 320_000 + 1).to_i64 }
        lane = E::PatchHitLane.new("strike", frames)
        lane.text.bytesize.should be > 4096
        lane.place(2_i64, 3, frames.last)
        lane.frames.should eq(([2_i64] + frames[0...-1]).sort)
        expect_raises(ArgumentError, /already exists/) { lane.place(1_i64, 3, 2_i64) }
        expect_raises(ArgumentError, /Too many hits/) { lane.place(0_i64, 3) }
        expect_raises(ArgumentError, /between/) { lane.place(3_i64, 3, 2_i64) }
        lane.restore(true)
        lane.frames.should eq(frames)
        lane.edit("0.5, invalid")
        lane.error.should_not be_nil
        expect_raises(ArgumentError) { lane.place(0_i64, 10) }
        lane.text.should eq("0.5, invalid")
        lane.edit("0.5, 0, 0.500001")
        lane.frames.should eq([0, 24000])
        lane.redo.should be_empty
        lane.restore(true)
        lane.text.should eq("0.5, invalid")
        lane.restore(true)
        lane.frames.should eq(frames)
      end

      it "captures a routed passage with its lead-in and pastes the rhythm as one undoable lane edit" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("patch").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["shape","trigger"]},
             {"op":"add_node","id":"clock","type":"trigger_repeat","position":[0,330],"properties":{"interval":0.01}},
             {"op":"add_node","id":"merge","type":"trigger_merge","position":[280,330]},
             {"op":"connect","from":["clock","out"],"to":["merge","a"]},
             {"op":"connect","from":["strike","out"],"to":["merge","b"]},
             {"op":"connect","from":["merge","out"],"to":["shape","trigger"]},
             {"op":"insert_router","node":"merge","name":"a","id":"alt","type":"trigger_sequence"}]
            JSON
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 900_f32)
          mode.select_patch_probe("patch", "alt", "b")
          mode.set_patch_view("patch", 1000_i64, 4320_i64)
          state = -> { mode.mode_state["audition"] }
          revision = doc.revision
          mode.audition(output: false)
          voice = mode.monitor.patch_source || fail "No patch"
          editor.run_command("sound.render_patch_hits").should be_true
          editor.run_command("sound.render_patch_hits").should be_false
          editor.job_runner.wait(10.seconds).should be_true
          copy = state.call["captured_hits"]
          copy["source"].should eq("alt.b")
          copy["frames"].should eq([1440, 2400, 3360])
          (state.call["patch_hits"]["strike"]?.try(&.["frames"].size) || 0).should eq(0)
          voice.frame.should eq(0)
          mode.monitor.patch_source.should be(voice)
          mode.monitor.mixer.take.should be_nil
          mode.select_patch_lane("patch", "strike")
          lane = -> { state.call["patch_hits"]["strike"] }
          editor.run_command("sound.paste_patch_hits").should be_true
          lane.call["frames"].should eq(copy["frames"])
          editor.run_command("sound.paste_patch_hits").should be_true
          editor.run_command("sound.undo_patch_hits").should be_true
          lane.call["frames"].size.should eq(0)
          editor.run_command("sound.redo_patch_hits").should be_true
          mode.set_patch_view("patch", 4800_i64, 8000_i64)
          editor.run_command("sound.paste_patch_hits_at_in").should be_true
          lane.call["frames"].should eq([1440, 2400, 3360, 4800, 5760, 6720])
          editor.run_command("sound.undo_patch_hits").should be_true
          lane.call["frames"].should eq(copy["frames"])
          mode.preview_patch_render(output: false)
          mode.monitor.output_mixer.render(Slice(Float32).new(8000))
          mode.monitor.patch_trigger_state("strike").try(&.[:count]).should eq(4)
          doc.revision.should eq(revision)
        end
      end

      it "copies only visible frozen pulses with absolute timing and discards stale or cancelled renders" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          mode.reveal_reference(%w[patch strike]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_scope").should be_true
          mode.audition(output: false)
          live = mode.monitor.patch_source || fail "No patch"
          [848_i64, 1024_i64, 1025_i64, 2047_i64].each { |frame| live.trigger("strike", at_frame: frame) }
          mode.monitor.mixer.render(Slice(Float32).new(4096))
          editor.run_command("sound.patch_scope_freeze").should be_true
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          click.call("copy-scope-hits")
          copy = -> { mode.mode_state["audition"]["captured_hits"] }
          copy.call["frames"].should eq([848, 1024, 1025, 2047])
          copy.call["document"].should eq("patch")
          editor.frame(1280_f32, 960_f32).accessibility.map(&.test_id).should contain("sound-captured-hits")
          click.call("paste-patch-hits")
          mode.mode_state["audition"]["patch_hits"]["strike"]["frames"].should eq(copy.call["frames"])
          editor.run_command("sound.render_patch_hits").should be_true
          editor.run_command("sound.cancel_patch_render").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          copy.call["frames"].should eq([848, 1024, 1025, 2047])
          editor.run_command("sound.render_patch_hits").should be_true
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.75}))])
          editor.job_runner.wait(10.seconds).should be_true
          editor.frame(1280_f32, 960_f32)
          copy.call["frames"].should eq([848, 1024, 1025, 2047])
          mode.select_patch_probe("patch", "tone")
          editor.run_command("sound.render_patch_hits").should be_false
          editor.run_command("sound.copy_scope_hits").should be_false
          mode.open_asset("bell").should be_true
          editor.frame(1280_f32, 960_f32)
          click.call("paste-patch-hits")
          mode.mode_state["audition"]["patch_hits"]["strike"]["frames"].should eq(copy.call["frames"])
          click.call("clear-captured-hits")
          copy.call.raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "keeps a finish hit on a block boundary and preserves the copy after an overfull render" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("patch").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","id":"cut","type":"trigger","position":[0,300]},
             {"op":"connect","from":["cut","out"],"to":["output","finish"]},
             {"op":"add_render_preset","name":"Short","value":{"frames":4096,"stream_all":false,
               "parameters":{},"curves":{},"hits":{"cut":[2048]}}}]
            JSON
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.load_render_preset").should be_true
          mode.select_patch_probe("patch", "cut")
          editor.run_command("sound.render_patch_hits").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          state = -> { mode.mode_state["audition"] }
          state.call["captured_hits"]["frames"].should eq([2048])
          state.call["captured_hits"]["origin"].should eq("draft")
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["shape","trigger"]},
             {"op":"add_node","id":"fast","type":"trigger_repeat","position":[0,330],"properties":{"interval":0.001}},
             {"op":"connect","from":["fast","out"],"to":["shape","trigger"]}]
            JSON
          editor.frame(1280_f32, 900_f32)
          mode.select_patch_probe("patch", "fast")
          editor.run_command("sound.render_patch_hits").should be_true
          job = editor.job_runner[state.call["patch_render_job"].as_i64.to_u64]
          editor.job_runner.wait(10.seconds).should be_true
          job.error.try(&.message).to_s.should contain("shorter range")
          state.call["captured_hits"]["frames"].should eq([2048])
          editor.run_command("sound.clear_captured_hits").should be_true
          state.call["captured_hits"].raw.should be_nil
        end
      end

      it "merges duplicate frames without partial writes on invalid, overflowing or out-of-range pastes" do
        lane = E::PatchHitLane.new("strike", [1_i64, 3_i64])
        lane.merge_hits([1_i64, 2_i64, 3_i64], 10).should eq(1)
        lane.frames.should eq([1, 2, 3])
        expect_raises(ArgumentError) { lane.merge_hits([4_i64, 10_i64], 10) }
        expect_raises(ArgumentError) { lane.merge_hits((4_i64..260_i64).to_a, 300) }
        lane.frames.should eq([1, 2, 3])
        lane.restore(true)
        lane.frames.should eq([1, 3])
        lane.edit("broken")
        expect_raises(ArgumentError) { lane.merge_hits([2_i64], 10) }
        lane.text.should eq("broken")
      end

      it "stores independent trigger lanes even when switching before the seconds field loses focus" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["shape","trigger"]},
             {"op":"add_node","type":"trigger","id":"tap","position":[0,380]},
             {"op":"add_node","type":"trigger_merge","id":"merge","position":[140,380]},
             {"op":"connect","from":["strike","out"],"to":["merge","a"]},
             {"op":"connect","from":["tap","out"],"to":["merge","b"]},
             {"op":"connect","from":["merge","out"],"to":["shape","trigger"]}]
            JSON
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          click = ->(id : String) { router.activate(find.call(id)).should be_true }
          type = ->(label : String, text : String) do
            router.focus_entity(find.call("input:#{label}")).should be_true
            router.text_command(:select_all)
            router.text_input(text).should be_true
          end
          click.call("render-options")
          click.call("hit-timeline")
          click.call("hit-trigger:strike")
          type.call("Fire strike at", "0.75, 0.25")
          click.call("hit-trigger:tap")
          type.call("Fire tap at", "0.5")
          click.call("render-presets")
          type.call("Render preset name", "Duo")
          click.call("save-render-preset")
          hits = file.document.tree["render_presets"]["Duo"]["hits"]
          hits["strike"].should eq([12000, 36000])
          hits["tap"].should eq([24000])
          click.call("hit-trigger:strike")
          editor.run_command("sound.next_patch_hit").should be_true
          editor.run_command("sound.remove_patch_hit").should be_true
          working = mode.mode_state["audition"]["patch_hits"]
          working["strike"]["frames"].should eq([12000])
          working["tap"]["frames"].should eq([24000])
          editor.run_command("sound.load_render_preset").should be_true
          mode.mode_state["audition"]["patch_hits"]["strike"]["frames"].should eq([12000, 36000])
        ensure
          router.try(&.close)
        end
      end

      it "resolves adjacent frames at the end of a long patch and only snap to visible beats" do
        total = E::SoundTake::LIMIT.to_i64
        view = E::PatchWindow.new(0_i64, total - 1)
        30.times { view = view.zoom(true, total - 1, total) }
        view.frames.should eq(2)
        view.position(6_f32, 262_f32).should eq(total - 2)
        view.position(262_f32, 262_f32).should eq(total - 1)
        view.x(total - 1, 262_f32).should eq(256)
        view.pan(1, total).should eq(view)
        view.snap(total - 1, 24000.0).should be_nil
        spacing = A::SAMPLE_RATE * 60.0 / 137 / 3
        tick = (1234 * spacing).round.to_i64
        E::PatchWindow.new(tick, tick + 5).snap(tick + 3, spacing).should eq(tick)
        E::PatchWindow.new(tick - 5, tick).snap(tick - 3, spacing).should eq(tick)
        E::PatchWindow.new(tick + 1, tick + 5).snap(tick + 3, spacing).should be_nil
        one = E::PatchWindow.new(0_i64, 0_i64)
        one.zoom(true, nil, 1_i64).should eq(one)
        one.position(40, 100).should eq(0)
      end

      it "expands patch boundaries to rounded beats without drifting on repeated snaps" do
        spacing = A::SAMPLE_RATE * 60.0 / 137 / 3
        first = (1234 * spacing).round.to_i64
        limit = (1235 * spacing).round.to_i64
        view = E::PatchWindow.new(first + 1, limit - 2)
        aligned = view.cover_grid(spacing, limit + 100)
        aligned.should eq(E::PatchWindow.new(first, limit - 1))
        aligned.cover_grid(spacing, limit + 100).should eq(aligned)
        view.cover_grid(spacing, limit - 1).last.should eq(limit - 2)
      end

      it "quantizes only visible patch events as one reversible edit and refuses collisions" do
        view = E::PatchWindow.new(7000_i64, 33000_i64)
        hits = E::PatchHitLane.new("strike", [37_i64, 11500_i64, 23500_i64, 33001_i64])
        hits.step(1)
        original = hits.snapshot
        hits.quantize(view, 12000.0)
        hits.frames.should eq([37, 12000, 24000, 33001])
        hits.selected.should eq(12000)
        hits.quantize(view, 12000.0)
        hits.restore(true)
        hits.snapshot.should eq(original)
        hits.restore(false)
        hits.selected.should eq(12000)
        hits.edit("oops")
        expect_raises(ArgumentError) { hits.quantize(view, 12000.0) }
        hits.text.should eq("oops")

        keys = [E::PatchLane::Key.new(8001, 1.0, true), E::PatchLane::Key.new(24900, 5.0)]
        lane = E::PatchLane.new(keys)
        expect_raises(ArgumentError, /share/) { lane.quantize(view, 24000.0) }
        expect_raises(ArgumentError, /No grid/) { lane.quantize(view, 48000.0) }
        lane.undo.should be_empty
        lane.quantize(view, 12000.0)
        lane.keys.should eq([keys[0].copy_with(frame: 12000), keys[1].copy_with(frame: 24000)])
        lane.selected.should eq(12000)
        lane.restore(true)
        lane.keys.should eq(keys)
        lane.selected.should eq(8001)
      end

      it "clips linear ramps and holds at either edge of a zoomed curve" do
        keys = [E::PatchLane::Key.new(100, 2.0), E::PatchLane::Key.new(200, 5.0, true), E::PatchLane::Key.new(400, 9.0)]
        E::PatchLane.value_at(keys, 1.0, 50).should eq(1.5)
        E::PatchLane.value_at(keys, 1.0, 199).should eq(2.0)
        E::PatchLane.value_at(keys, 1.0, 200).should eq(5.0)
        E::PatchLane.value_at(keys, 1.0, 250).should eq(6.0)
        E::PatchLane.value_at(keys, 1.0, 350).should eq(8.0)
        E::PatchLane.value_at(keys, 1.0, 500).should eq(9.0)
      end

      it "plays, loops and renders only the zoomed patch frames with their original signal history" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[11001,35240]},
             "curves":{"pitch":[{"frame":24001,"value":760,"step":false},{"frame":47000,"value":220,"step":false}]}}
            JSON
          file.document.apply_json([JSON.parse({op: "add_render_preset", name: "Rise", value: preset}.to_json)])
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.load_render_preset").should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.play_patch_view").should be_false
          editor.run_command("sound.zoom_patch_in").should be_true
          frame = editor.frame(1280_f32, 960_f32)
          %w[play-patch-view loop-patch-view render-patch-view].each do |id|
            frame.accessibility.map(&.test_id).should contain("sound-#{id}")
          end
          state = -> { mode.mode_state["audition"] }
          state.call["patch_view"]["first"].should eq(12001)
          mode.preview_patch_render(output: false)
          pcm = Slice(Float32).new(96000)
          mode.monitor.output_mixer.render(pcm)
          expected = pcm[24002, 48000]
          expected.max.should be > 0
          editor.run_command("sound.render_patch_view").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Missing passage"
          take.frames.should eq(24000)
          state.call["recording"]["patch_first"].should eq(12001)
          samples = Slice(Float32).new(expected.size)
          take.source.render(samples, A::SAMPLE_RATE)
          (samples == expected).should be_true
          mode.preview_patch_view(output: false, loop: true)
          editor.job_runner.wait(10.seconds).should be_true
          state.call["patch_preview"]["first"].should eq(12001)
          state.call["patch_preview"]["loop"].should be_true
          repeat = Slice(Float32).new(48000 + 34)
          mode.monitor.output_mixer.render(repeat)
          (repeat[0, 48000] == expected).should be_true
          repeat[48000..].should eq(expected[0, 34])
          state.call["patch_preview"]["position"].should eq(17)
          mode.monitor.patch_playhead.should eq(12018)
          passage = mode.monitor.patch_preview.not_nil!.take.not_nil!
          mode.preview_patch_view(output: false)
          expect_raises(ArgumentError) { passage.source }
          editor.run_command("sound.fit_patch").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          mode.monitor.output_mixer.render(repeat)
          (repeat[0, 48000] == expected).should be_true
          repeat[48000..].all?(&.zero?).should be_true
          editor.run_command("sound.stop")
          mode.monitor.mixer.take.should be(take)
          editor.run_command("sound.discard_take")
        end
      end

      it "loops the visible patch through the mix and records aligned stems without the lead-in" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix").should be_true
          mode.choose_item("sfx")
          editor.run_command("sound.arm_bus_pre").should be_true
          mode.choose_item("master")
          editor.run_command("sound.arm_bus").should be_true
          mode.open_asset("patch").should be_true
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[11001,35240]},
             "curves":{"pitch":[{"frame":24001,"value":760,"step":false}]}}
            JSON
          session.document("patch").document.apply_json([JSON.parse({op: "add_render_preset", name: "Rise", value: preset}.to_json)])
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.load_render_preset").should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.mix_patch_view").should be_false
          editor.run_command("sound.zoom_patch_in").should be_true
          monitor = mode.monitor
          mode.preview_patch_view(output: false)
          editor.job_runner.wait(10.seconds).should be_true
          dry = Slice(Float32).new(48000)
          monitor.output_mixer.render(dry)
          dry.max.should be > 0
          editor.run_command("sound.stop")
          monitor.mixer.gain(monitor.buses["sfx"], 0.5)
          monitor.mixer.render(Slice(Float32).new(246))
          editor.run_command("sound.record_stems").should be_true
          frame = editor.frame(1280_f32, 960_f32)
          ids = frame.accessibility.map(&.test_id)
          ids.should contain("sound-mix-patch-view")
          ids.should contain("sound-loop-patch-view-in-mix")
          ids.should_not contain("sound-play-patch-view")
          mode.preview_patch_view(output: false, loop: true, mix: true)
          editor.run_command("sound.preview_render").should be_false
          editor.job_runner.wait(10.seconds).should be_true
          monitor.output_mixer.should be(monitor.mixer)
          monitor.patch_preview_snapshot.not_nil![:bus].should eq("sfx")
          monitor.patch_playhead.should eq(12001)
          passage = monitor.patch_preview.not_nil!.take.not_nil!
          pcm = Slice(Float32).new(48000 + 100)
          monitor.mixer.render(pcm[0, 242])
          editor.run_command("sound.mix_patch_view").should be_false
          editor.run_command("sound.loop_patch_view_in_mix").should be_false
          monitor.mixer.render(pcm[242..])
          monitor.sweep
          monitor.patch_playhead.should eq(12051)
          pcm.max.should be_close(dry.max * 0.5, 0.00001)
          pcm[48000..].should eq(pcm[0, 100])
          editor.run_command("sound.stop")
          expect_raises(ArgumentError) { passage.source }
          monitor.tracks.should be_empty
          monitor.mixer.takes.size.should eq(2)
          monitor.mixer.takes.each do |take|
            take.frames.should eq(24050)
            recorded = Slice(Float32).new(pcm.size)
            take.source.render(recorded, A::SAMPLE_RATE)
            (recorded[0, 48000] == (take.bus ? dry : pcm[0, 48000])).should be_true
            recorded[48000..].should eq(recorded[0, 100])
          end
        end
      end

      it "falls back to master and releases a mixed patch passage after its last frame" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_bus","bus":"missing"}))])
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 960_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-render-options")).entity)
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.zoom_patch_in").should be_true
          monitor = mode.monitor
          mode.preview_patch_view(output: false, mix: true)
          editor.job_runner.wait(10.seconds).should be_true
          preview = monitor.patch_preview || fail "Missing mixed preview"
          preview.bus.should eq("master")
          monitor.mixer.render(Slice(Float32).new((preview.frames.to_i - 1) * 2))
          monitor.sweep
          monitor.patch_playhead.should eq(preview.first + preview.frames - 1)
          monitor.mixer.render(Slice(Float32).new(2))
          monitor.sweep
          monitor.patch_preview.should be_nil
          expect_raises(ArgumentError) { preview.take.not_nil!.source }
          monitor.mixer.take.should be_nil
        end
      end

      it "abandons pending patch views on stop or navigation and respects an armed mix" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 960_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-render-options")).entity)
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.zoom_patch_in").should be_true
          state = -> { mode.mode_state["audition"] }
          editor.run_command("sound.record_mix").should be_true
          %w[play_patch_view loop_patch_view render_patch_view].each do |command|
            editor.run_command("sound.#{command}").should be_false
          end
          editor.run_command("sound.stop").should be_true
          mode.preview_patch_view(output: false, loop: true)
          state.call["patch_render_job"].raw.should_not be_nil
          editor.run_command("sound.stop").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          state.call["patch_preview"].raw.should be_nil
          mode.preview_patch_view(output: false)
          state.call["patch_render_job"].raw.should_not be_nil
          mode.open_asset("mix").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          state.call["patch_preview"].raw.should be_nil
          state.call["recording"].raw.should be_nil
          mode.monitor.dry_preview?.should be_false
        end
      end

      it "limits a zoomed patch loop to its actual audio and reports an empty passage" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_adsr").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},
             {"op":"set_property","node":"shape","name":"release","value":0.02},
             {"op":"connect","from":["shape","finished"],"to":["output","finish"]},
             {"op":"add_render_preset","name":"Short","value":{"frames":48000,"parameters":{"pitch":440},
              "stream_all":false,"hits":{"note_off":[12000]},"curves":{}}}]
            JSON
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.load_render_preset").should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.zoom_patch_in").should be_true
          state = -> { mode.mode_state["audition"] }
          mode.preview_patch_view(output: false, loop: true)
          editor.job_runner.wait(10.seconds).should be_true
          state.call["patch_preview"]["first"].should eq(12000)
          state.call["patch_preview"]["frames"].should eq(960)
          mode.monitor.output_mixer.render(Slice(Float32).new(2 * 1923))
          mode.monitor.patch_playhead.should eq(12003)
          editor.run_command("sound.pan_patch_right").should be_true
          mode.preview_patch_view(output: false)
          editor.job_runner.wait(10.seconds).should be_true
          state.call["patch_preview"].raw.should be_nil
          state.call["message"].as_s.should contain("finished before the visible range")
          state.call["recording"].raw.should be_nil
        end
      end

      it "sets exact patch frames from the inspector and keeps invalid input available for correction" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          click = ->(id : String) { router.activate(find.call(id)).should be_true }
          type = ->(id : String, text : String) do
            router.focus_entity(find.call("patch-#{id}")).should be_true
            router.text_command(:select_all)
            router.text_input(text).should be_true
          end
          view = -> { mode.mode_state["audition"]["patch_view"] }
          click.call("render-options")
          click.call("patch-frames")
          type.call("in", "12345")
          type.call("out", "12345")
          click.call("set-patch-range")
          view.call["first"].should eq(0)
          type.call("out", "12446")
          click.call("set-patch-range")
          view.call["first"].should eq(12345)
          view.call["last"].should eq(12445)
          click.call("hit-timeline")
          editor.run_command("sound.patch_frames").should be_true
          type.call("in", "0")
          click.call("cancel-patch-range")
          view.call["first"].should eq(12345)
          editor.run_command("sound.render_patch_view").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected patch passage"
          take.patch_first.should eq(12345)
          take.frames.should eq(101)
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "sets exact patch frames through MCP without retargeting, changing playback or editing the document" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          tool = editor.mcp_tools.find!(&.name.==("set_sound_patch_view"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          set = ->(first : Int32, limit : Int32) do
            args = JSON.parse({document: "patch", first: first, limit: limit}.to_json).as_h
            tool.run.call(args, deliver)
          end
          set.call(47999, 48000)
          view = -> { mode.mode_state["audition"]["patch_view"] }
          replies.last.structured.should eq(view.call)
          view.call["first"].should eq(47999)
          view.call["last"].should eq(47999)
          mode.preview_patch_view(output: false, loop: true)
          editor.job_runner.wait(10.seconds).should be_true
          editor.frame(1280_f32, 960_f32)
          monitor = mode.monitor
          monitor.patch_preview.not_nil!.frames.should eq(1)
          set.call(100, 900)
          monitor.output_mixer.render(Slice(Float32).new(34))
          monitor.patch_playhead.should eq(47999)
          [{-1, 200}, {10, 10}, {200, 40}, {0, 48001}].each do |span|
            expect_raises(ArgumentError) { set.call(*span) }
          end
          view.call["first"].should eq(100)
          view.call["last"].should eq(899)
          editor.run_command("sound.show_playing_patch_view").should be_true
          view.call["first"].should eq(47999)
          editor.run_command("sound.stop")
          editor.run_command("sound.show_playing_patch_view").should be_false
          set.call(0, 48000)
          editor.run_command("sound.render_patch_view").should be_false
          session.document("patch").dirty?.should be_false
          mode.open_asset("mix").should be_true
          expect_raises(ArgumentError, /open patch/) { set.call(0, 100) }
          mode.mode_state["document"].should eq("mix")
        end
      end

      it "keeps exact patch frames available with only triggers or no live controls" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["tone","frequency"]}))])
          editor.run_command("sound.patch_frames").should be_true
          ids = editor.frame(1280_f32, 960_f32).accessibility.map(&.test_id)
          ids.should contain("sound-hit-timeline")
          ids.should contain("sound-patch-overview")
          ids.should contain("sound-patch-in")
          doc.apply_json([JSON.parse(%({"op":"disconnect","to":["shape","trigger"]}))])
          editor.frame(1280_f32, 960_f32)
          mode.set_patch_view("patch", 50_i64, 250_i64)
          ids = editor.frame(1280_f32, 960_f32).accessibility.map(&.test_id)
          ids.should contain("sound-patch-overview")
          ids.should_not contain("sound-hit-timeline")
          editor.run_command("sound.render_patch_view").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          mode.monitor.mixer.take.not_nil!.frames.should eq(200)
        end
      end

      it "recovers patch drafts across assets without transferring controls to another signal" do
        SoundSpec.project(subpatch: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          state = -> { mode.mode_state["audition"] }
          mode.preview_patch_parameter("pitch", 770.0)
          editor.run_command("sound.patch_stream").should be_true
          mode.set_patch_grid("patch", 93_i64, 3_i64)
          mode.set_patch_view("patch", 500_i64, 2000_i64)
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.only_patch_event_lane").should be_true
          view = state.call["patch_view"]
          mode.open_asset("bell").should be_true
          editor.frame(1280_f32, 960_f32)
          state.call["patch_parameters"].as_h.should be_empty
          state.call["patch_clips"]["loading"].should eq("auto")
          mode.preview_patch_parameter("pitch", 330.0)
          mode.open_asset("mix").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          state.call["patch_parameters"]["pitch"].should eq(770.0)
          state.call["patch_clips"]["loading"].should eq("stream")
          state.call["patch_view"].should eq(view)
          session.document("patch").dirty?.should be_false
          # Commands and rapid navigation can arrive before the next frame.
          mode.open_asset("bell").should be_true
          state.call["patch_parameters"]["pitch"].should eq(330.0)
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.01}))])
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          state.call["patch_parameters"].as_h.should be_empty
          index = state.call["patch_view"]
          index["passage"].should be_false unless index.raw.nil?
        end
      end

      it "keeps pending patch draft input when navigating before the field loses focus" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("patch").should be_true
          mode.select_patch_lane("patch", "pitch")
          router = Garnet::UI::Router.new
          focus = ->(label : String) do
            frame = editor.frame(1280_f32, 1200_f32)
            router.present(frame)
            router.focus_entity(frame.accessibility.find!(&.test_id.==("sound-input:#{label}")).entity).should be_true
            router.text_command(:select_all)
          end
          focus.call("Maximum seconds")
          router.text_input("0.25").should be_true
          mode.open_asset("mix").should be_true
          mode.open_asset("patch").should be_true
          mode.mode_state["audition"]["patch_view"]["total"].should eq(12000)
          focus.call("Fire strike at")
          router.text_input("unfinished").should be_true
          editor.run_command("sound.duplicate_patch_draft").should be_true
          error = -> { mode.mode_state["audition"]["patch_hits"]["strike"]["error"] }
          error.call.as_s.should_not be_empty
          editor.run_command("sound.previous_patch_draft").should be_true
          error.call.as_s.should_not be_empty
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.undo_patch_hits").should be_true
          error.call.raw.should be_nil
          editor.run_command("sound.next_patch_draft").should be_true
          error.call.as_s.should_not be_empty
        ensure
          router.try(&.close)
        end
      end

      it "duplicates an editable patch draft with fresh history and restores the original sound" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          mode.set_patch_view("patch", 0_i64, 5000_i64)
          mode.select_patch_lane("patch", "pitch")
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 1200_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          router.activate(find.call("add-render-key")).should be_true
          router.focus_entity(find.call("input:Fire strike at")).should be_true
          router.text_input("0.001, 0.05").should be_true
          router.activate(find.call("duplicate-patch-draft")).should be_true
          editor.run_command("sound.undo_render_curve").should be_false
          editor.run_command("sound.undo_patch_hits").should be_false
          state = -> { mode.mode_state["audition"] }
          state.call["patch_hits"]["strike"]["frames"].should eq([48, 2400])
          listen = -> {
            mode.preview_patch_render(output: false)
            samples = Slice(Float32).new(4096)
            mode.monitor.output_mixer.render(samples)
            samples
          }
          reference = listen.call
          reference.max.should be > 0.0
          mode.edit_patch_events("patch", "clear")
          state.call["patch_automation"].as_h.should be_empty
          state.call["patch_hits"]["strike"]["frames"].as_a.should be_empty
          listen.call.should_not eq(reference)
          editor.run_command("sound.previous_patch_draft").should be_true
          state.call["patch_draft"]["number"].should eq(1)
          listen.call.should eq(reference)
          editor.run_command("sound.undo_render_curve").should be_true
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "bounds the draft history and keeps the original when branching from the oldest slot" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          state = -> { mode.mode_state["audition"] }
          9.times do |i|
            mode.preview_patch_parameter("pitch", 300.0 + i)
            editor.run_command("sound.duplicate_patch_draft").should be_true
          end
          state.call["patch_draft"]["count"].should eq(8)
          7.times { editor.run_command("sound.previous_patch_draft").should be_true }
          editor.run_command("sound.previous_patch_draft").should be_false
          state.call["patch_parameters"]["pitch"].should eq(302.0)
          editor.run_command("sound.duplicate_patch_draft").should be_true
          mode.preview_patch_parameter("pitch", 440.0)
          editor.run_command("sound.previous_patch_draft").should be_true
          state.call["patch_parameters"]["pitch"].should eq(302.0)
          2.times { editor.run_command("sound.next_patch_draft").should be_true }
          state.call["patch_parameters"]["pitch"].should eq(303.0)
          state.call["patch_draft"]["count"].should eq(8)
        end
      end

      it "switches patch drafts in a synchronized loop without changing the editable draft" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 1200_f32)
          editor.run_command("sound.compare_patch_drafts").should be_false
          monitor = mode.monitor
          capture = ->(hz : Float64) do
            mode.preview_patch_parameter("pitch", hz)
            mode.preview_patch_render(output: false)
            pcm = Slice(Float32).new(16000)
            monitor.output_mixer.render(pcm)
            monitor.stop
            pcm
          end
          a = capture.call(220.0)
          editor.run_command("sound.duplicate_patch_draft").should be_true
          b = capture.call(550.0)
          mode.set_patch_view("patch", 1234_i64, 5234_i64)
          state = -> { mode.mode_state["audition"] }
          mode.compare_patch_drafts(output: false)
          editor.job_runner.wait(10.seconds).should be_true
          preview = state.call["patch_preview"]
          preview["loop"].should be_true
          preview["first"].should eq(1234)
          preview["frames"].should eq(4000)
          preview["comparison"]["a"].should eq(1)
          preview["comparison"]["b"].should eq(2)
          preview["comparison"]["selected"].should eq("B")
          editor.run_command("sound.match_patch_loudness").should be_false
          preview["comparison"]["lufs_a"].raw.should be_nil
          read = ->(frames : Int32) do
            pcm = Slice(Float32).new(frames * 2)
            monitor.output_mixer.render(pcm)
            pcm
          end
          read.call(317).should eq(b[2468, 634])
          meter = E::SoundLoudness.new
          meter.process(b[2468, 8000])
          meter.finish
          preview["comparison"]["dbtp_b"].as_f.should be_close(meter.reading.true_peak_dbtp.not_nil!, 0.0001)
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 1200_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-compare-draft-a")).entity).should be_true
          state.call["patch_preview"]["comparison"]["selected"].should eq("A")
          read.call(240)
          read.call(3443).should eq(a[(1234 + 557) * 2, 6886])
          monitor.patch_playhead.should eq(1234)
          read.call(47).should eq(a[2468, 94])
          editor.run_command("sound.switch_patch_comparison").should be_true
          read.call(240)
          read.call(250).should eq(b[(1234 + 287) * 2, 500])
          state.call["patch_draft"]["number"].should eq(2)
          state.call["patch_parameters"]["pitch"].should eq(550.0)
          editor.run_command("sound.stop").should be_true
          editor.run_command("sound.switch_patch_comparison").should be_false
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "matches the integrated loudness of patch drafts and isolates their difference" do
        SoundSpec.project do |editor, _, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.preview_patch_parameter("pitch", 60.0)
          editor.run_command("sound.duplicate_patch_draft").should be_true
          mode.preview_patch_parameter("pitch", 1000.0)
          mode.compare_patch_drafts(output: false)
          editor.job_runner.wait(10.seconds).should be_true
          monitor = mode.monitor
          state = -> { mode.mode_state["audition"]["patch_preview"]["comparison"] }
          frame = editor.frame(1280_f32, 960_f32)
          ids = frame.accessibility.map(&.test_id)
          ids.should contain("sound-match-patch-loudness")
          ids.should contain("sound-patch-difference")
          read = -> {
            pcm = Slice(Float32).new(2 * A::SAMPLE_RATE)
            monitor.output_mixer.render(pcm)
            pcm
          }
          measure = ->(pcm : Slice(Float32)) {
            meter = E::SoundLoudness.new
            meter.process(pcm)
            meter.reading.integrated_lufs.not_nil!
          }
          original_b = read.call
          editor.run_command("sound.switch_patch_comparison").should be_true
          read.call
          original_a = read.call
          a = measure.call(original_a)
          b = measure.call(original_b)
          state.call["lufs_a"].as_f.should be_close(a, 0.01)
          state.call["lufs_b"].as_f.should be_close(b, 0.01)
          (b - a).should be > 1.0
          editor.run_command("sound.match_patch_peaks").should be_true
          editor.run_command("sound.match_patch_loudness").should be_true
          state.call["match_peaks"].should be_false
          state.call["match_loudness"].should be_true
          read.call
          read.call.should eq(original_a)
          editor.run_command("sound.switch_patch_comparison").should be_true
          read.call
          matched_b = read.call
          measure.call(matched_b).should be_close(a, 0.01)
          editor.run_command("sound.patch_difference").should be_true
          state.call["difference"].should be_true
          read.call
          delta = read.call
          delta.each_with_index do |sample, i|
            sample.should be_close((original_a[i] - matched_b[i]) * 0.5, 0.000001)
          end
          editor.run_command("sound.patch_difference").should be_true
          state.call["difference"].should be_false
          editor.run_command("sound.match_patch_peaks").should be_true
          state.call["match_loudness"].should be_false
          editor.run_command("sound.stop").should be_true
        end
      end

      it "compares patch drafts through the bus and abandons stale comparison jobs" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 1200_f32)
          2.times { editor.run_command("sound.duplicate_patch_draft").should be_true }
          mode.mode_state["audition"]["patch_draft"]["comparison_reference"].should eq(2)
          editor.run_command("sound.next_comparison_reference").should be_true
          mode.mode_state["audition"]["patch_draft"]["comparison_reference"].should eq(1)
          monitor = mode.monitor
          monitor.mixer.gain(monitor.buses["sfx"], 0.5)
          monitor.mixer.render(Slice(Float32).new(512))
          editor.run_command("sound.record_mix").should be_true
          editor.run_command("sound.compare_patch_drafts").should be_false
          mode.compare_patch_drafts(output: false, mix: true)
          editor.job_runner.wait(10.seconds).should be_true
          monitor.output_mixer.should be(monitor.mixer)
          preview = mode.mode_state["audition"]["patch_preview"]
          preview["comparison"]["a"].should eq(1)
          preview["comparison"]["b"].should eq(3)
          preview["bus"].should eq("sfx")
          pcm = Slice(Float32).new(8192)
          monitor.mixer.render(pcm)
          pcm.max.should be_close(0.1, 0.003)
          frame = editor.frame(1280_f32, 1200_f32)
          frame.accessibility.map(&.test_id).should contain("sound-compare-draft-a")
          editor.run_command("sound.match_patch_peaks").should be_true
          mode.mode_state["audition"]["patch_preview"]["comparison"]["match_peaks"].should be_true
          editor.run_command("sound.switch_patch_comparison").should be_true
          editor.run_command("sound.mix_patch_drafts").should be_false
          monitor.mixer.render(Slice(Float32).new(512))
          editor.run_command("sound.patch_difference").should be_true
          monitor.mixer.render(Slice(Float32).new(480))
          silence = Slice(Float32).new(512, 1_f32)
          monitor.mixer.render(silence)
          silence.all?(&.zero?).should be_true
          editor.run_command("sound.switch_patch_comparison").should be_true
          mode.mode_state["audition"]["patch_preview"]["comparison"]["difference"].should be_false
          editor.run_command("sound.stop").should be_true
          monitor.tracks.should be_empty
          take = monitor.mixer.take || fail "Missing comparison recording"
          take.frames.should eq(4848)
          recorded = Slice(Float32).new(take.frames * 2)
          take.source.render(recorded, A::SAMPLE_RATE)
          recorded[0, pcm.size].should eq(pcm)
          recorded[recorded.size - silence.size, silence.size].should eq(silence)
          editor.run_command("sound.discard_take").should be_true
          mode.compare_patch_drafts(output: false)
          editor.run_command("sound.stop").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          monitor.patch_preview.should be_nil
          mode.compare_patch_drafts(output: false)
          mode.open_asset("mix").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          monitor.patch_preview.should be_nil
          monitor.mixer.take.should be_nil

          # An edit can arrive before the next editor frame refreshes the audition.
          mode.open_asset("patch").should be_true
          mode.compare_patch_drafts(output: false)
          monitor.patch_view_job.should_not be_nil
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.3}))])
          editor.job_runner.wait(10.seconds).should be_true
          monitor.patch_preview.should be_nil
          monitor.mixer.take.should be_nil
        end
      end

      it "keeps independent patch drafts and linked undo when loading and revisiting presets" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[1000,9000]},
             "curves":{"pitch":[{"frame":1000,"value":440,"step":true}]}}
            JSON
          doc.apply_json([JSON.parse({op: "add_render_preset", name: "Pulse", value: preset}.to_json)])
          revision = doc.revision
          editor.frame(1280_f32, 1200_f32)
          state = -> { mode.mode_state["audition"] }
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 1200_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          mode.preview_patch_parameter("pitch", 610.0)
          editor.run_command("sound.previous_patch_draft").should be_false
          editor.run_command("sound.load_render_preset").should be_true
          mode.set_patch_view("patch", 0_i64, 10000_i64)
          mode.select_patch_lane("patch", "pitch")
          mode.edit_patch_events("patch", "copy", 10000_i64)
          before = state.call
          click.call("load-render-preset")
          mode.preview_patch_parameter("pitch", 880.0)
          state.call["patch_draft"]["count"].should eq(3)
          click.call("previous-patch-draft")
          %w[patch_automation patch_hits patch_view patch_parameters].each do |key|
            state.call[key].should eq(before[key])
          end
          editor.run_command("sound.undo_render_curve").should be_true
          state.call["patch_hits"]["strike"]["frames"].should eq([1000, 9000])
          mode.open_asset("mix").should be_true
          mode.open_asset("patch").should be_true
          editor.run_command("sound.previous_patch_draft").should be_true
          state.call["patch_parameters"]["pitch"].should eq(610.0)
          click.call("next-patch-draft")
          editor.run_command("sound.redo_render_curve").should be_true
          state.call["patch_hits"].should eq(before["patch_hits"])
          editor.run_command("sound.next_patch_draft").should be_true
          state.call["patch_parameters"]["pitch"].should eq(880.0)
          editor.run_command("sound.next_patch_draft").should be_false
          doc.revision.should eq(revision)
          doc.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.01}))])
          editor.run_command("sound.previous_patch_draft")
          state.call["patch_parameters"].as_h.should be_empty
          state.call["patch_draft"]["count"].should eq(1)
        ensure
          router.try(&.close)
        end
      end

      it "edits selected passage lanes independently of the active graph and resets selection on preset load" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[1000,9000,12000]},
             "curves":{"pitch":[{"frame":1000,"value":440,"step":true},{"frame":13000,"value":220,"step":false}]}}
            JSON
          doc.apply_json([JSON.parse({op: "add_render_preset", name: "Pulse", value: preset}.to_json)])
          revision = doc.revision
          editor.frame(1280_f32, 1400_f32)
          editor.run_command("sound.load_render_preset").should be_true
          mode.set_patch_view("patch", 1000_i64, 12000_i64)
          mode.select_patch_lane("patch", "pitch")
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 1400_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          state = -> { mode.mode_state["audition"] }
          lanes = -> { state.call["patch_view"]["event_lanes"].as_a.map(&.as_s).sort }
          hits = -> { state.call["patch_hits"]["strike"]["frames"] }
          keys = -> { state.call["patch_automation"]["pitch"].as_a.map(&.["frame"].as_i) }
          lanes.call.should eq(%w[pitch strike])
          click.call("patch-events")
          click.call("choose-patch-event-lanes")
          click.call("patch-event-lane:pitch")
          lanes.call.should eq(["strike"])
          state.call["patch_view"]["lane"]["id"].should eq("pitch")
          # The excluded pitch key would collide at 13000.
          mode.edit_patch_events("patch", "copy", 13000_i64)
          hits.call.should eq([1000, 9000, 12000, 13000, 21000])
          keys.call.should eq([1000, 13000])
          editor.run_command("sound.undo_patch_hits").should be_true
          mode.select_patch_lane("patch", "pitch")
          editor.run_command("sound.only_patch_event_lane").should be_true
          lanes.call.should eq(["pitch"])
          editor.run_command("sound.toggle_patch_event_lane").should be_false
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.toggle_patch_event_lane").should be_true
          lanes.call.should eq(%w[pitch strike])
          editor.run_command("sound.toggle_patch_event_lane").should be_true
          lanes.call.should eq(["pitch"])
          click.call("clear-patch-events")
          keys.call.should eq([13000])
          hits.call.should eq([1000, 9000, 12000])
          editor.run_command("sound.all_patch_event_lanes").should be_true
          editor.run_command("sound.undo_render_curve").should be_true
          keys.call.should eq([1000, 13000])
          editor.run_command("sound.clear_patch_events").should be_true
          hits.call.should eq([12000])
          keys.call.should eq([13000])
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.undo_patch_hits").should be_true
          keys.call.should eq([1000, 13000])
          hits.call.should eq([1000, 9000, 12000])
          mode.select_patch_lane("patch", "pitch")
          editor.run_command("sound.redo_render_curve").should be_true
          hits.call.should eq([12000])
          keys.call.should eq([13000])
          editor.run_command("sound.only_patch_event_lane").should be_true
          editor.run_command("sound.load_render_preset").should be_true
          editor.frame(1280_f32, 1400_f32)
          lanes.call.should eq(%w[pitch strike])
          doc.revision.should eq(revision)
        ensure
          router.try(&.close)
        end
      end

      it "validates one-off MCP lane lists before changing any patch events" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 1000_f32)
          mode.set_patch_view("patch", 0_i64, 10000_i64)
          mode.select_patch_lane("patch", "pitch")
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 1000_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-add-render-key")).entity).should be_true
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.only_patch_event_lane").should be_true
          tool = editor.mcp_tools.find!(&.name.==("edit_sound_patch_events"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          clear = ->(ids : Array(String)) do
            args = JSON.parse({document: "patch", action: "clear", lanes: ids}.to_json).as_h
            tool.run.call(args, deliver)
          end
          before = mode.mode_state["audition"]
          [([] of String), %w[pitch pitch], %w[pitch missing], %w[tone]].each do |ids|
            expect_raises(ArgumentError, /lane/) { clear.call(ids) }
          end
          mode.mode_state["audition"]["patch_automation"].should eq(before["patch_automation"])
          clear.call(["pitch"])
          replies.last.structured.should eq(mode.mode_state["audition"]["patch_view"])
          mode.mode_state["audition"]["patch_view"]["event_lanes"].should eq(["strike"])
          mode.mode_state["audition"]["patch_automation"].as_h.should be_empty
          editor.run_command("sound.undo_render_curve").should be_true
          mode.mode_state["audition"]["patch_automation"].should eq(before["patch_automation"])
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "duplicates patch events into the next passage and auditions the copied trigger" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 1300_f32)
          mode.set_patch_view("patch", 0_i64, 12000_i64)
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 1300_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          click = ->(id : String) { router.activate(find.call(id)).should be_true }
          click.call("patch-events")
          router.focus_entity(find.call("input:Fire strike at")).should be_true
          router.text_input("0.2").should be_true
          click.call("copy-patch-events")
          state = -> { mode.mode_state["audition"] }
          hits = -> { state.call["patch_hits"]["strike"]["frames"] }
          hits.call.should eq([9600, 21600])
          state.call["patch_view"]["lane"]["id"].should eq("strike")
          state.call["patch_view"]["first"].should eq(12000)
          mode.preview_patch_render(output: false)
          mode.monitor.output_mixer.render(Slice(Float32).new(44000))
          state.call["patch_triggers"]["strike"]["last_frame"].should eq(21600)
          editor.run_command("sound.stop")
          click.call("undo-hit")
          hits.call.should eq([9600])
          state.call["patch_view"]["first"].should eq(0)
          editor.run_command("sound.duplicate_patch_events").should be_true
          hits.call.should eq([9600, 21600])
          router.focus_entity(find.call("input:Fire strike at")).should be_true
          router.text_command(:select_all)
          router.text_input("0.125").should be_true
          router.blur
          click.call("undo-hit")
          hits.call.should eq([9600, 21600])
          state.call["patch_view"]["first"].should eq(12000)
          editor.run_command("sound.fit_patch").should be_true
          editor.run_command("sound.duplicate_patch_events").should be_false
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "rejects invalid hit drafts and lane overflow before committing a batch" do
        view = E::PatchWindow.new(0_i64, 99_i64)
        target = E::PatchWindow.new(1000_i64, 1099_i64)
        lane = E::PatchLane.new([E::PatchLane::Key.new(1, 10.0)])
        hits = E::PatchHitLane.new("strike")
        hits.edit("1, unfinished")
        expect_raises(ArgumentError, /strike/) do
          E::PatchEventBatch.new(view, target, :copy).apply({"pitch" => lane}, {"strike" => hits})
        end
        hits.text.should eq("1, unfinished")
        lane.undo.should be_empty
        full = E::PatchHitLane.new("strike", Array.new(A::PatchSource::MAX_HITS, &.to_i64))
        expect_raises(ArgumentError, /strike/) do
          E::PatchEventBatch.new(view, target, :copy).apply({"pitch" => lane}, {"strike" => full})
        end
        full.undo.should be_empty
        lane.undo.should be_empty
        lane.keys.size.should eq(1)
      end

      it "copies and moves passage events across lanes with linked undo and collision checks" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[1000,9999,11000]},
             "curves":{"pitch":[{"frame":1500,"value":440,"step":true},{"frame":10600,"value":220,"step":false},
             {"frame":23000,"value":660,"step":false}]}}
            JSON
          doc.apply_json([JSON.parse({op: "add_render_preset", name: "Pulse", value: preset}.to_json)])
          revision = doc.revision
          editor.frame(1280_f32, 1100_f32)
          editor.run_command("sound.load_render_preset").should be_true
          mode.set_patch_view("patch", 1000_i64, 11000_i64)
          editor.frame(1280_f32, 1100_f32)
          state = -> { mode.mode_state["audition"] }
          hits = -> { state.call["patch_hits"]["strike"]["frames"] }
          keys = -> { state.call["patch_automation"]["pitch"].as_a }
          view = -> { state.call["patch_view"] }
          original = state.call
          tool = editor.mcp_tools.find!(&.name.==("edit_sound_patch_events"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          edit = ->(action : String, destination : Int64) do
            args = JSON.parse({document: "patch", action: action, destination: destination}.to_json).as_h
            tool.run.call(args, deliver)
          end
          expect_raises(ArgumentError, /strike/) { edit.call("copy", 11000_i64) }
          expect_raises(ArgumentError, /pitch/) { edit.call("move", 22500_i64) }
          expect_raises(ArgumentError) { edit.call("copy", Int64::MAX) }
          expect_raises(ArgumentError) { edit.call("move", -1_i64) }
          state.call["patch_hits"].should eq(original["patch_hits"])
          state.call["patch_automation"].should eq(original["patch_automation"])
          editor.run_command("sound.undo_render_curve").should be_false
          edit.call("copy", 20000_i64)
          replies.last.structured.should eq(view.call)
          hits.call.should eq([1000, 9999, 11000, 20000, 28999])
          keys.call.map(&.["frame"].as_i).should eq([1500, 10600, 20500, 23000, 29600])
          keys.call[2]["step"].should eq(true)
          keys.call[2]["value"].should eq(440)
          view.call["first"].should eq(20000)
          view.call["last"].should eq(29999)
          mode.select_patch_lane("patch", "strike")
          editor.run_command("sound.remove_patch_hit").should be_true
          mode.select_patch_lane("patch", "pitch")
          editor.run_command("sound.undo_render_curve").should be_false
          frame = editor.frame(1280_f32, 1100_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-history-undo")).entity).should be_true
          view.call["lane"]["id"].should eq("strike")
          editor.run_command("sound.undo_patch_hits").should be_true
          editor.run_command("sound.undo_patch_hits").should be_true
          state.call["patch_hits"].should eq(original["patch_hits"])
          state.call["patch_automation"].should eq(original["patch_automation"])
          view.call["first"].should eq(1000)
          mode.select_patch_lane("patch", "pitch")
          editor.run_command("sound.redo_render_curve").should be_true
          hits.call.should eq([1000, 9999, 11000, 20000, 28999])
          editor.run_command("sound.undo_render_curve").should be_true
          edit.call("move", 2000_i64)
          hits.call.should eq([2000, 10999, 11000])
          keys.call.map(&.["frame"].as_i).should eq([2500, 11600, 23000])
          editor.run_command("sound.undo_render_curve").should be_true
          mode.set_patch_grid("patch", 300_i64, 4_i64)
          editor.run_command("sound.quantize_patch_events").should be_true
          hits.call.should eq([2400, 9600, 11000])
          keys.call.map(&.["frame"].as_i).should eq([2400, 9600, 23000])
          editor.run_command("sound.undo_render_curve").should be_true
          doc.revision.should eq(revision)
        ensure
          router.try(&.close)
        end
      end

      it "compares patch tracks on one timeline and switches lanes without changing the performance" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          preset = JSON.parse(<<-JSON)
            {"frames":48000,"parameters":{"pitch":300},"stream_all":false,"hits":{"strike":[12110,24000]},
             "curves":{"pitch":[{"frame":0,"value":440,"step":true},{"frame":18000,"value":220,"step":false},
             {"frame":24100,"value":660,"step":true},{"frame":40000,"value":880,"step":false}]}}
            JSON
          doc.apply_json([JSON.parse({op: "add_render_preset", name: "Jump", value: preset}.to_json)])
          revision = doc.revision
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 1200_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          editor.frame(1280_f32, 1200_f32)
          editor.run_command("sound.load_render_preset").should be_true
          mode.set_patch_view("patch", 10000_i64, 31000_i64)
          mode.set_patch_grid("patch", 120_i64, 2_i64)
          state = -> { mode.mode_state["audition"] }
          view = -> { state.call["patch_view"] }
          original = state.call
          router.activate(find.call("patch-tracks").entity).should be_true
          curve = find.call("patch-track:pitch").bounds
          hits = find.call("patch-track:strike")
          hits.bounds.x.should eq(curve.x)
          hits.bounds.width.should eq(curve.width)
          router.activate(hits.entity).should be_true
          find.call("hit-lane:strike")
          view.call["lane"]["id"].should eq("strike")
          editor.run_command("sound.next_patch_lane").should be_true
          find.call("render-curve:pitch")
          view.call["lane"]["id"].should eq("pitch")
          editor.run_command("sound.previous_patch_lane").should be_true
          view.call["lane"]["id"].should eq("strike")
          view.call["first"].should eq(10000)
          view.call["last"].should eq(30999)
          view.call["division"].should eq(2)
          state.call["patch_automation"].should eq(original["patch_automation"])
          state.call["patch_hits"].should eq(original["patch_hits"])
          editor.run_command("sound.quantize_patch_lane").should be_true
          state.call["patch_hits"]["strike"]["frames"].should eq([12000, 24000])
          editor.run_command("sound.next_patch_lane").should be_true
          editor.run_command("sound.undo_patch_hits").should be_false
          editor.run_command("sound.previous_patch_lane").should be_true
          editor.run_command("sound.undo_patch_hits").should be_true
          state.call["patch_hits"].should eq(original["patch_hits"])
          router.focus_entity(find.call("input:Fire strike at").entity).should be_true
          router.text_command(:select_all)
          router.text_input("0.375").should be_true
          router.activate(find.call("patch-track:pitch").entity).should be_true
          view.call["lane"]["id"].should eq("pitch")
          state.call["patch_hits"]["strike"]["frames"].should eq([18000])
          doc.revision.should eq(revision)
        ensure
          router.try(&.close)
        end
      end

      it "pages the track comparison with the active lane on larger graphs" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          doc = session.document("patch").document
          ops = [JSON.parse(%({"op":"disconnect","to":["output","signal"]}))]
          source = "amp"
          3.times do |i|
            gain = "gain_#{i}"
            stage = "stage_#{i}"
            ops << JSON.parse({op: "add_node", type: "parameter", id: gain, position: [0, i * 120 + 300]}.to_json)
            ops << JSON.parse({op: "add_node", type: "multiply", id: stage, position: [240, i * 120 + 300]}.to_json)
            ops << JSON.parse({op: "connect", from: [source, "out"], to: [stage, "a"]}.to_json)
            ops << JSON.parse({op: "connect", from: [gain, "out"], to: [stage, "b"]}.to_json)
            source = stage
          end
          ops << JSON.parse({op: "connect", from: [source, "out"], to: ["output", "signal"]}.to_json)
          doc.apply_json(ops)
          router = Garnet::UI::Router.new
          frame = -> do
            display = editor.frame(1280_f32, 1400_f32)
            router.present(display)
            display.accessibility
          end
          frame.call
          editor.run_command("sound.patch_tracks").should be_true
          first = frame.call
          first.count { |item| item.test_id.to_s.starts_with?("sound-patch-track:") }.should eq(4)
          router.activate(first.find!(&.test_id.==("sound-later-patch-tracks")).entity).should be_true
          last = frame.call
          last.count { |item| item.test_id.to_s.starts_with?("sound-patch-track:") }.should eq(1)
          id = mode.mode_state["audition"]["patch_view"]["lane"]["id"].as_s
          last.map(&.test_id).should contain("sound-patch-track:#{id}")
          router.activate(last.find!(&.test_id.==("sound-earlier-patch-tracks")).entity).should be_true
          frame.call.map(&.test_id).should contain("sound-later-patch-tracks")
          editor.run_command("sound.patch_tracks").should be_true
          frame.call.map(&.test_id).should_not contain("sound-later-patch-tracks")
        ensure
          router.try(&.close)
        end
      end

      it "selects only live patch lanes through MCP and rejects stale targets" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          state = -> { mode.mode_state["audition"] }
          lanes = -> { state.call["patch_graph"]["lanes"].as_a.map(&.["id"].as_s).sort }
          lanes.call.should eq(%w[pitch strike])
          tool = editor.mcp_tools.find!(&.name.==("select_sound_patch_lane"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          choose_lane = ->(document : String, id : String) do
            tool.run.call(JSON.parse({document: document, id: id}.to_json).as_h, deliver)
          end
          choose_lane.call("patch", "strike")
          replies.last.structured.should eq(state.call["patch_view"])
          state.call["patch_view"]["lane"]["kind"].should eq("trigger")
          choose_lane.call("patch", "pitch")
          state.call["patch_view"]["lane"]["kind"].should eq("parameter")
          expect_raises(ArgumentError, /open patch/) { choose_lane.call("other", "strike") }
          expect_raises(ArgumentError, /live/) { choose_lane.call("patch", "tone") }
          state.call["patch_view"]["lane"]["id"].should eq("pitch")
          session.document("patch").document.apply_json([JSON.parse(%({"op":"disconnect","to":["tone","frequency"]}))])
          expect_raises(ArgumentError, /live/) { choose_lane.call("patch", "pitch") }
          editor.frame(1280_f32, 960_f32)
          lanes.call.should eq(["strike"])
          editor.run_command("sound.next_patch_lane").should be_false
          choose_lane.call("patch", "strike")
          state.call["patch_view"]["lane"]["id"].should eq("strike")
          mode.open_asset("mix").should be_true
          expect_raises(ArgumentError, /open patch/) { choose_lane.call("patch", "strike") }
        end
      end

      it "shares a patch grid across MCP, passage boundaries, automation and hits" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 1080_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          click = ->(id : String) { router.activate(find.call(id).entity).should be_true }
          click.call("render-options")
          editor.run_command("sound.quantize_patch_lane").should be_false
          click.call("patch-grid")
          click.call("hit-grid:2")
          mode.set_patch_view("patch", 7000_i64, 33000_i64)
          view = -> { mode.mode_state["audition"]["patch_view"] }
          view.call["first"].should eq(7000)
          editor.run_command("sound.snap_patch_view").should be_true
          view.call["first"].should eq(0)
          view.call["last"].should eq(35999)
          box = find.call("render-curve:pitch").bounds
          router.move(box.x + box.width * 0.29_f32, box.y + box.height / 2)
          router.down
          router.up
          editor.frame(1280_f32, 1080_f32)
          key = -> { mode.mode_state["audition"]["patch_automation"]["pitch"][0]["frame"] }
          key.call.should eq(12000)
          tool = editor.mcp_tools.find!(&.name.==("set_sound_patch_grid"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          args = JSON.parse({document: "patch", bpm: 144, division: 2}.to_json).as_h
          tool.run.call(args, deliver)
          replies.last.structured.should eq(view.call)
          view.call["bpm"].should eq(144)
          view.call["lane"]["id"].should eq("pitch")
          view.call["last"].should eq(35999)
          key.call.should eq(12000)
          editor.run_command("sound.quantize_patch_lane").should be_true
          key.call.should eq(10000)
          click.call("hit-timeline")
          click.call("hit-grid:3")
          view.call["division"].should eq(3)
          view.call["lane"]["id"].should eq("strike")
          expect_raises(ArgumentError) { mode.set_patch_grid("patch", 29_i64, 1_i64) }
          expect_raises(ArgumentError) { mode.set_patch_grid("patch", 90_i64, 5_i64) }
          expect_raises(ArgumentError) { mode.set_patch_grid("other", 90_i64, 1_i64) }
          view.call["bpm"].should eq(144)
          mode.set_patch_view("patch", 100_i64, 47900_i64)
          click.call("snap-patch-view")
          view.call["first"].should eq(0)
          view.call["last"].should eq(47999)
          view.call["passage"].should eq(true)
          find.call("loop-patch-view")
          editor.run_command("sound.fit_patch").should be_true
          view.call["passage"].should eq(false)
          editor.run_command("sound.zoom_patch_in").should be_true
          click.call("hit-grid:0")
          editor.run_command("sound.snap_patch_view").should be_false
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "zooms a shared patch timeline without retiming hits, curves or playback" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          click = ->(id : String) { router.activate(find.call(id).entity).should be_true }
          view = -> { mode.mode_state["audition"]["patch_view"] }
          drag = ->(id : String, from : Float32, to : Float32, inset : Int32) do
            box = find.call(id).bounds
            y = box.y + box.height / 2
            router.move(box.x + inset + (box.width - 2 * inset) * from, y)
            router.down
            router.move(box.x + inset + (box.width - 2 * inset) * to, y)
            router.up
            editor.frame(1280_f32, 960_f32)
          end
          editor.run_command("sound.zoom_patch_in").should be_false
          click.call("render-options")
          drag.call("patch-overview", 0.8_f32, 0.6_f32, 0)
          first = view.call["first"].as_i
          last = view.call["last"].as_i
          first.should be_close(28800, 2)
          last.should be_close(38400, 2)
          drag.call("render-curve:pitch", 0.5_f32, 0.5_f32, 6)
          key = mode.mode_state["audition"]["patch_automation"]["pitch"][0]["frame"].as_i
          key.should be_close(33600, 2)
          click.call("hit-timeline")
          click.call("hit-grid:2")
          drag.call("hit-lane:strike", 0.75_f32, 0.75_f32, 6)
          hits = -> { mode.mode_state["audition"]["patch_hits"]["strike"] }
          hits.call["frames"].should eq([36000])
          editor.run_command("sound.zoom_patch_in").should be_true
          view.call["first"].as_i.should be < 36000
          view.call["last"].as_i.should be >= 36000
          (view.call["last"].as_i - view.call["first"].as_i).should be < (last - first)
          editor.run_command("sound.pan_patch_left").should be_true
          editor.run_command("sound.pan_patch_right").should be_true
          drag.call("patch-overview", 0.0_f32, 0.0_f32, 0)
          view.call["first"].should eq(0)
          view.call["last"].as_i.should be < 36000
          editor.run_command("sound.undo_patch_hits").should be_true
          hits.call["frames"].as_a.should be_empty
          editor.run_command("sound.redo_patch_hits").should be_true
          view.call["last"].as_i.should be >= 36000
          editor.run_command("sound.zoom_patch_out").should be_true
          mode.preview_patch_render(output: false)
          mode.monitor.output_mixer.render(Slice(Float32).new(74000))
          mode.mode_state["audition"]["patch_triggers"]["strike"]["last_frame"].should eq(36000)
          click.call("fit-patch")
          view.call["first"].should eq(0)
          view.call["last"].should eq(47999)
          hits.call["frames"].should eq([36000])
          session.document("patch").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "places and drags timed patch hits on a beat grid and restores frame edits" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          click = ->(id : String) { router.activate(find.call(id).entity).should be_true }
          click.call("render-options")
          click.call("hit-timeline")
          click.call("hit-grid:2")
          drag = ->(from : Float32, to : Float32) do
            box = find.call("hit-lane:strike").bounds
            x = box.x + 6
            y = box.y + box.height / 2
            router.move(x + (box.width - 12) * from, y)
            router.down
            router.move(x + (box.width - 12) * to, y)
            router.up
            editor.frame(1280_f32, 960_f32)
          end
          hits = -> { mode.mode_state["audition"]["patch_hits"]["strike"] }
          drag.call(0.27_f32, 0.27_f32)
          hits.call["frames"].should eq([12000])
          drag.call(0.25_f32, 0.72_f32)
          hits.call["frames"].should eq([36000])
          router.focus_entity(find.call("input:Hit frame").entity).should be_true
          router.text_command(:select_all)
          router.text_input("17").should be_true
          click.call("add-hit")
          hits.call["frames"].should eq([17, 36000])
          click.call("next-hit")
          hits.call["selected"].should eq(36000)
          click.call("remove-hit")
          hits.call["frames"].should eq([17])
          editor.run_command("sound.undo_patch_hits").should be_true
          hits.call["frames"].should eq([17, 36000])
          editor.run_command("sound.redo_patch_hits").should be_true
          hits.call["frames"].should eq([17])
          mode.preview_patch_render(output: false)
          mode.monitor.output_mixer.render(Slice(Float32).new(256))
          mode.mode_state["audition"]["patch_triggers"]["strike"]["last_frame"].should eq(17)
          file = session.document("patch")
          file.dirty?.should be_false
          file.document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.5}))])
          editor.frame(1280_f32, 960_f32)
          mode.mode_state["audition"]["patch_hits"].as_h.values.all?(&.["frames"].as_a.empty?).should be_true
          editor.run_command("sound.undo_patch_hits").should be_false
        ensure
          router.try(&.close)
        end
      end

      it "drags patch render keys and keeps automation only while the signal stays the same" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1280_f32, 900_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}"))
          end
          router.activate(find.call("render-options").entity).should be_true
          box = find.call("render-curve:pitch").bounds
          x = box.x + box.width / 2
          y = box.y + box.height / 2
          router.move(x, y)
          router.down
          router.up
          editor.frame(1280_f32, 900_f32)
          curve = -> { mode.mode_state["audition"]["patch_automation"] }
          curve.call["pitch"][0]["frame"].as_i.should be_close(24_000, 1)
          box = find.call("render-curve:pitch").bounds
          router.move(box.x + box.width / 2, box.y + box.height / 2)
          router.down
          router.move(box.x + 6, box.y + 6)
          router.up
          editor.frame(1280_f32, 900_f32)
          file = session.document("patch")
          file.document.apply_json([JSON.parse({op: "move_nodes", nodes: ["tone"], delta: [40, 35]}.to_json)])
          editor.frame(1280_f32, 900_f32)
          curve.call["pitch"].as_a.size.should eq(1)
          curve.call["pitch"][0]["frame"].should eq(0)
          curve.call["pitch"][0]["value"].should eq(1200.0)
          file.document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.5}))])
          editor.frame(1280_f32, 900_f32)
          curve.call.as_h.should be_empty
        ensure
          router.try(&.close)
        end
      end

      it "keeps a live performance as editable keys and hits without replacing playback or working controls" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.keep_last_play").should be_false
          file = session.document("patch")
          mode.preview_patch_parameter("pitch", 330.0)
          mode.audition(output: false)
          voice = mode.monitor.patch_source || fail "Missing patch"
          samples = Slice(Float32).new(2000)
          mode.monitor.mixer.render(samples[0, 200])
          mode.preview_patch_parameter("pitch", 550.0)
          mode.preview_patch_parameter("pitch", 810.0)
          mode.monitor.mixer.render(samples[200, 80])
          mode.preview_patch_parameter("pitch", 440.0)
          2.times { mode.fire_patch_trigger("strike", output: false) }
          mode.monitor.mixer.render(samples[280, 1200])
          mode.preview_patch_parameter("pitch", 680.0)
          mode.monitor.mixer.render(samples[1480..])
          mode.fire_patch_trigger("strike", output: false)
          frame = editor.frame(1280_f32, 960_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-keep-last-play")).entity).should be_true
          editor.frame(1280_f32, 960_f32)
          saved = file.document.tree["render_presets"]["Performance 1"]
          game = A::Headless.new
          game.output.play_patch(A::SoundPatch.from_json(file.document.tree), preset: "Performance 1")
          (game.render(1000) == samples).should be_true
          saved["frames"].should eq(1000)
          saved["parameters"]["pitch"].should eq(330)
          saved["hits"]["strike"].should eq([140])
          keys = saved["curves"]["pitch"].as_a
          keys.map(&.["frame"].as_i).should eq([99, 139, 379, 739, 979])
          keys.map(&.["value"].as_f).should eq([330.0, 410.0, 440.0, 440.0, 680.0])
          mode.monitor.patch_source.should be(voice)
          mode.mode_state["audition"]["patch_parameters"]["pitch"].should eq(680)
          mode.mode_state["audition"]["patch_automation"].as_h.should be_empty
          mode.monitor.mixer.render(Slice(Float32).new(256))
          editor.run_command("sound.keep_last_play").should be_true
          file.document.tree["render_presets"]["Performance 2"]["frames"].should eq(1128)
          editor.run_command("workspace.undo").should be_true
          file.document.tree["render_presets"].as_h.keys.should eq(["Performance 1"])
          editor.run_command("sound.load_render_preset").should be_true
          mode.mode_state["audition"]["patch_automation"].should eq(saved["curves"])
          mode.preview_patch_render(output: false)
          replay = Slice(Float32).new(samples.size)
          mode.monitor.output_mixer.render(replay)
          replay.should eq(samples)
        ensure
          game.try(&.close)
          router.try(&.close)
        end
      end

      it "keeps the first audible sample and the end of a partial ramp when saving a short performance" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.audition(output: false)
          mode.preview_patch_parameter("pitch", 680.0)
          mode.fire_patch_trigger("strike", output: false)
          samples = Slice(Float32).new(222)
          mode.monitor.mixer.render(samples[0, 2])
          editor.run_command("sound.keep_last_play").should be_true
          file = session.document("patch")
          first = file.document.tree["render_presets"]["Performance 1"]
          first["frames"].should eq(1)
          first["hits"]["strike"].should eq([0])
          first["curves"]["pitch"].as_a.map(&.["value"].as_f).should eq([441.0])
          mode.monitor.mixer.render(samples[2..])
          editor.run_command("sound.stop")
          editor.run_command("sound.keep_last_play").should be_true
          file.save
          reopened = E::SoundDocumentType.new("soundpatch").open(D::Registry.new, File.read(file.path))
          keys = reopened.tree["render_presets"]["Performance 2"]["curves"]["pitch"].as_a
          keys.map(&.["frame"].as_i).should eq([0, 110])
          keys.map(&.["value"].as_f).should eq([441.0, 551.0])
          mode.preview_render_preset(output: false)
          replay = Slice(Float32).new(samples.size)
          mode.monitor.output_mixer.render(replay)
          replay.should eq(samples)
        end
      end

      it "refuses oversized performance lanes without dropping keys or hits" do
        patch = A::SoundPatch.from_json(E::PatchGraph.starter)
        profile = E::PatchProfile.new(A::SAMPLE_RATE, patch, {} of String => A::Sound)
        hits = E::PatchPerformance.new(profile, {} of String => Float64, true)
        moves = E::PatchPerformance.new(profile, {} of String => Float64, true)
        256.times do |frame|
          hits.remember("strike")
          moves.remember("pitch", frame.even? ? 680.0 : 200.0)
          profile.record(frame.to_i64, 1, 0.0)
        end
        E::PatchRenderPreset.from_performance(patch, hits).hits["strike"].size.should eq(256)
        preset = E::PatchRenderPreset.from_performance(patch, moves)
        preset.stream_all?.should be_true
        preset.curves["pitch"].keys.size.should eq(256)
        hits.remember("strike")
        moves.remember("pitch", 680.0)
        profile.record(256_i64, 1, 0.0)
        expect_raises(ArgumentError, /strike exceeds 256 preset hits/) { E::PatchRenderPreset.from_performance(patch, hits) }
        expect_raises(ArgumentError, /pitch exceeds 256 preset keys/) { E::PatchRenderPreset.from_performance(patch, moves) }
      end

      it "keeps an oversized live performance available for replay after preset conversion fails" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.audition(output: false)
          samples = Slice(Float32).new(514)
          257.times do |index|
            mode.preview_patch_parameter("pitch", index.even? ? 880.0 : 220.0)
            mode.monitor.mixer.render(samples[index * 2, 2])
          end
          editor.run_command("sound.keep_last_play").should be_true
          session.document("patch").dirty?.should be_false
          mode.mode_state["audition"]["message"].as_s.should contain("pitch exceeds 256")
          mode.preview_last_play(output: false)
          replay = Slice(Float32).new(samples.size)
          mode.monitor.output_mixer.render(replay)
          replay.should eq(samples)
        end
      end

      it "renames a captured preset without overwriting another preset or copying current controls" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 960_f32)
          mode.audition(output: false)
          2.times do
            mode.monitor.mixer.render(Slice(Float32).new(256))
            editor.run_command("sound.keep_last_play").should be_true
          end
          mode.preview_patch_parameter("pitch", 660.0)
          doc = session.document("patch").document
          before = doc.tree
          router = Garnet::UI::Router.new
          rename = ->(name : String) do
            frame = editor.frame(1280_f32, 960_f32)
            router.present(frame)
            router.focus_entity(frame.accessibility.find!(&.test_id.==("sound-input:Render preset name")).entity).should be_true
            router.text_command(:select_all)
            router.text_input(name).should be_true
            router.activate(frame.accessibility.find!(&.test_id.==("sound-rename-render-preset")).entity).should be_true
          end
          rename.call("Performance 1")
          doc.tree.should eq(before)
          rename.call("Brass")
          doc.tree["render_presets"]["Brass"].should eq(before["render_presets"]["Performance 2"])
          mode.mode_state["audition"]["render_presets"]["selected"].should eq("Brass")
          doc.undo.should be_true
          doc.tree.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "recovers a stopped patch performance with live ramps and triggers on the exact audition frames" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.render_last_play").should be_false
          mode.preview_patch_parameter("pitch", 330.0)
          mode.audition(output: false)
          played = Slice(Float32).new(20_014)
          mode.monitor.mixer.render(played[0, 1002])
          mode.preview_patch_parameter("pitch", 880.0)
          mode.monitor.mixer.render(played[1002, 82])
          mode.preview_patch_parameter("pitch", 660.0)
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(played[1084, 8000])
          editor.run_command("sound.patch_reset_profile")
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(played[9084..])
          editor.run_command("sound.stop")
          mode.preview_patch_parameter("pitch", 220.0)
          file = session.document("patch")
          file.document.apply_json([JSON.parse({op: "move_nodes", nodes: ["tone"], delta: [40, 35]}.to_json)])
          frame = editor.frame(1280_f32, 900_f32)
          state = mode.mode_state["audition"]["last_play"]
          state["frames"].should eq(10_007)
          state["changes"].should eq(4)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-render-last-play")).entity).should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected recovered performance"
          take.frames.should eq(10_007)
          recovered = Slice(Float32).new(played.size)
          take.source.render(recovered, A::SAMPLE_RATE)
          recovered.should eq(played)
          editor.run_command("sound.render_last_play").should be_false
          editor.run_command("sound.discard_take").should be_true
          file.document.apply_json([JSON.parse({op: "set_property", node: "pitch", name: "value", value: 220}.to_json)])
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.render_last_play").should be_false
          mode.mode_state["audition"]["last_play"].raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "freezes a performance in flight and remembers the end of the voice after playback drains" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          session.document("patch").document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.1}))])
          editor.frame(1280_f32, 900_f32)
          mode.audition(output: false)
          played = Slice(Float32).new(12_000)
          mode.monitor.mixer.render(played[0, 3000])
          editor.run_command("sound.render_last_play").should be_true
          mode.preview_patch_parameter("pitch", 660.0)
          mode.monitor.mixer.render(played[3000..])
          mode.monitor.sweep
          mode.monitor.patch_source.should be_nil
          editor.job_runner.wait(10.seconds).should be_true
          first = mode.monitor.mixer.take || fail "Expected first render"
          first.frames.should eq(1500)
          editor.run_command("sound.discard_take").should be_true
          editor.run_command("sound.render_last_play").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          full = mode.monitor.mixer.take || fail "Expected full render"
          full.frames.should eq(4800)
          recovered = Slice(Float32).new(9600)
          full.source.render(recovered, A::SAMPLE_RATE)
          recovered.should eq(played[0, 9600])
          editor.run_command("sound.discard_take").should be_true
          mode.audition(output: false)
          mode.monitor.mixer.render(played[0, 256])
          mode.mode_state["audition"]["last_play"]["frames"].should eq(128)
          mode.mode_state["audition"]["last_play"]["changes"].should eq(0)
        end
      end

      it "renders the draft and live controls to a dry take while audition continues independently" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json([JSON.parse(%({"op":"set_duration","seconds":0.123}))])
          frame = editor.frame(1280_f32, 900_f32)
          frame.accessibility.find!(&.test_id.==("sound-render-patch"))
          revision = file.document.revision
          mode.preview_patch_parameter("pitch", 880.0)
          mode.audition(output: false)
          live = mode.monitor.patch_source || fail "Expected audition"
          game = A::Headless.new
          game.output.play_patch(A::SoundPatch.from_json(file.document.tree), parameters: {"pitch" => 880.0})
          editor.run_command("sound.render_patch")
          mode.mode_state["audition"]["patch_render_job"].as_i64.should be > 0
          mode.preview_patch_parameter("pitch", 440.0)
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected a rendered patch"
          take.active?.should be_false
          take.frames.should eq(5904)
          pcm = Slice(Float32).new(5904 * 2)
          take.source.render(pcm, A::SAMPLE_RATE).should eq(5904)
          pcm.should eq(game.render(5904))
          live.frame.should eq(0)
          mode.monitor.patch_source.should be(live)
          file.document.revision.should eq(revision)
          editor.run_command("sound.reverse_take")
          take.reversed?.should be_true
          editor.run_command("sound.discard_take")
          mode.monitor.mixer.take.should be_nil
        ensure
          game.try(&.close)
        end
      end

      it "renders sustained patch streams with timed hits and drops cancelled renders" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          mode.open_asset("patch").should be_true
          file = session.document("patch")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},{"op":"disconnect","to":["output","signal"]},
             {"op":"add_node","type":"clip","id":"hit","position":[0,500],"properties":{"clip":"tap.wav"}},
             {"op":"connect","from":["strike","out"],"to":["hit","trigger"]},
             {"op":"connect","from":["hit","out"],"to":["output","signal"]}]
            JSON
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.patch_stream")
          mode.render_patch("0.1", {"strike" => "0.1"})
          mode.mode_state["audition"]["patch_render_job"].raw.should be_nil
          editor.run_command("sound.render_patch")
          editor.run_command("sound.record_mix").should be_false
          editor.run_command("sound.cancel_patch_render").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          mode.monitor.mixer.take.should be_nil
          router = Garnet::UI::Router.new
          find = ->(id : String) do
            frame = editor.frame(1024_f32, 768_f32)
            router.present(frame)
            frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity
          end
          router.activate(find.call("render-options")).should be_true
          {"Maximum seconds" => "0.125", "Fire strike at" => "0.03, 0.09"}.each do |label, value|
            router.focus_entity(find.call("input:#{label}")).should be_true
            router.text_command(:select_all)
            router.text_input(value).should be_true
          end
          router.activate(find.call("render-patch")).should be_true
          mode.open_asset("mix").should be_true
          editor.job_runner.wait(10.seconds).should be_true
          take = mode.monitor.mixer.take || fail "Expected rendered stream"
          game = A::Headless.new
          path = File.join(File.dirname(file.path), "tap.wav")
          cue = game.output.play_patch(A::SoundPatch.from_json(file.document.tree), streams: {"tap.wav" => A::MusicStream.new(path)})
          game.output.patch_trigger(cue, "strike", at_frame: 1440_i64)
          game.output.patch_trigger(cue, "strike", at_frame: 4320_i64)
          pcm = Slice(Float32).new(12_000)
          take.frames.should eq(6000)
          take.source.render(pcm, A::SAMPLE_RATE).should eq(6000)
          pcm.max.should be > 0
          pcm.should eq(game.render(6000))
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "keeps the rendered draft through save and ends its WAV on the exact release frame" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch shape]).should be_true
          editor.frame(1280_f32, 900_f32)
          file = session.document("patch")
          original = File.read(file.path)
          editor.run_command("sound.patch_adsr").should be_true
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_duration","seconds":0},
             {"op":"set_property","node":"shape","name":"release","value":0.02},
             {"op":"connect","from":["shape","finished"],"to":["output","finish"]}]
            JSON
          editor.frame(1280_f32, 900_f32)
          mode.render_patch("5", {"note_off" => "0.25"})
          editor.job_runner.wait(10.seconds).should be_true
          state = mode.mode_state["audition"]["recording"]
          state["frames"].should eq(12_960)
          editor.run_command("sound.render_patch").should be_false
          File.read(file.path).should eq(original)
          file.dirty?.should be_true
          editor.run_command("sound.save_take").should be_true
          mode.mode_state["audition"]["recording"]["job"].raw.should be_nil
          mode.save
          session.saved?.should be_true
          editor.frame(1280_f32, 900_f32)
          mode.mode_state["audition"]["recording"]["frames"].should eq(12_960)
          editor.run_command("sound.save_take").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["recording"].raw
            fail "Rendered WAV import timed out" if Time.instant > deadline
            session.poll if session.refreshing?
            editor.frame(1280_f32, 900_f32)
            sleep 5.milliseconds
          end
          saved = A::Sound.load(session.database.source("sound.#{state["name"]}"))
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(file.document.tree))
          game.output.patch_trigger(cue, "note_off", at_frame: 12_000_i64)
          saved.samples.should eq(game.render(12_960))
        ensure
          game.try(&.close)
        end
      end

      it "fires the starter trigger from the inspector and palette without restarting or editing the patch" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[patch strike]).should be_true
          editor.frame(1280_f32, 820_f32)
          file = session.document("patch")
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          pcm = Slice(Float32).new(2048)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          frame = editor.frame(1280_f32, 820_f32)
          router = Garnet::UI::Router.new
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-fire:strike")).entity).should be_true
          editor.frame(1280_f32, 820_f32)
          game.output.patch_trigger(cue, "strike")
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          editor.run_command("sound.patch_trigger")
          game.output.patch_trigger(cue, "strike")
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          audition = mode.mode_state["audition"]
          audition["patch_frame"].should eq(3072)
          audition["patch_triggers"]["strike"].should eq(JSON.parse(%({"count":3,"last_frame":2048})))
          file.dirty?.should be_false
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-patch-on-play")).entity).should be_true
          editor.frame(1280_f32, 820_f32)
          mode.monitor.patch_source.should be_nil
          mode.audition(output: false)
          mode.monitor.mixer.render(pcm)
          pcm.all?(&.zero?).should be_true
          mode.monitor.stop
          mode.fire_patch_trigger("strike", output: false)
          mode.monitor.mixer.render(pcm)
          pcm.max.should be > 0.1
          editor.run_command("workspace.undo")
          file.document.tree["nodes"]["strike"]["properties"]["on_play"].should eq(1)
        ensure
          game.try(&.close)
        end
      end

      it "saves a repeating trigger graph and rejects incompatible wires as a single edit" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 820_f32)
          file = session.document("patch")
          schema = E::PatchGraph.schema
          schema["outputs"]["trigger_repeat"].should eq("trigger")
          schema["pins"]["envelope"].as_a.last["type"].should eq("trigger")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"disconnect","to":["shape","trigger"]},
             {"op":"add_node","id":"clock","type":"trigger_repeat","position":[0,330],"properties":{"interval":0.01}},
             {"op":"connect","from":["strike","out"],"to":["clock","start"]},
             {"op":"connect","from":["clock","out"],"to":["shape","trigger"]}]
            JSON
          before = file.document.tree
          expect_raises(D::Error) do
            file.document.apply_json(JSON.parse(<<-JSON).as_a)
              [{"op":"disconnect","to":["shape","trigger"]},
               {"op":"connect","from":["pitch","out"],"to":["shape","trigger"]}]
              JSON
          end
          file.document.tree.should eq(before)
          editor.frame(1280_f32, 820_f32)
          mode.save
          game = A::Headless.new
          game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          pcm = Slice(Float32).new(2048)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          mode.mode_state["audition"]["patch_triggers"]["clock"]["last_frame"].should eq(960)
          48.times { mode.monitor.mixer.render(pcm) }
          mode.monitor.sweep
          mode.monitor.patch_source.should be_nil
          profile = mode.mode_state["audition"]["patch_profile"]
          profile["frames"].should eq(48_000)
          profile["history"].as_a.last["frames"].should eq(896)
          mode.mode_state["audition"]["patch_triggers"]["clock"]["count"].should eq(100)
          mode.monitor.stop
          mode.mode_state["audition"]["patch_triggers"].as_h.should be_empty
        ensure
          game.try(&.close)
        end
      end

      it "renders the same samples in the studio and game through live control ramps without changing the draft" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("patch").should be_true
          editor.frame(1280_f32, 820_f32)
          file = session.document("patch")
          game = A::Headless.new
          cue = game.output.play_patch(A::SoundPatch.from_json(File.read(file.path)))
          mode.audition(output: false)
          mode.monitor.tracks.first.bus.should eq("sfx")
          pcm = Slice(Float32).new(2048)
          mode.monitor.mixer.render(pcm)
          pcm.max.should be > 0.1
          pcm.should eq(game.render(1024))
          mode.preview_patch_parameter("pitch", 880.0)
          game.output.patch_parameter(cue, "pitch", 880.0, frames: 240)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          mode.mode_state["audition"]["patch_parameters"]["pitch"].should eq(880.0)
          file.dirty?.should be_false
          file.document.apply_json([JSON.parse({op: "move_nodes", nodes: ["tone"], delta: [40, 35]}.to_json)])
          editor.frame(1180_f32, 820_f32)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(1024))
          file.document.apply_json([JSON.parse({op: "set_property", node: "pitch", name: "value", value: 220}.to_json)])
          editor.frame(1180_f32, 820_f32)
          mode.monitor.patch_source.should be_nil
          mode.mode_state["audition"]["patch_parameters"].as_h.should be_empty
        ensure
          game.try(&.close)
        end
      end

      it "authors an intensity curve, previews it in place, and saves only the designer settings" do
        SoundSpec.project do |editor, session, mode|
          mode.reveal_reference(%w[bank step]).should be_true
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1380_f32, 1100_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1380_f32, 1100_f32)
          end
          click.call("timing")
          click.call("dynamics")
          click.call("curve:ease_in")
          editor.run_command("sound.intensity_50")
          pattern = mode.mode_state["audition"]["pattern"]
          pattern["effective"]["interval"].as_f.should be_close(0.35, 1e-6)
          file = session.document("bank")
          file.dirty?.should be_false
          editor.run_command("sound.apply_pattern")
          editor.frame(1380_f32, 1100_f32)
          mode.save
          saved = A::SfxBank.from_json(File.read(file.path)).groups["step"].pattern
          saved.should eq(A::BankPattern.new(dynamics: A::BankDynamics.new(0.2, curve: "ease_in")))
          editor.run_command("workspace.undo")
          editor.frame(1380_f32, 1100_f32)
          mode.mode_state["audition"]["pattern"]["dynamics"].raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "authors a bank shuffle and matches game samples across saved cycles" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("bank")
          entries = Array.new(4) { |i| A::VariationEntry.new("tap.wav", gain: (i + 1) / 4_f32) }
          group = A::SfxGroup.new("step", entries, pattern: A::BankPattern.new(count: 12, interval: 0.05, seed: 72_i64))
          file.document.apply_json([JSON.parse({op: "set_group", name: "step", value: group.to_json_any}.to_json)])
          mode.reveal_reference(%w[bank step]).should be_true
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1440_f32, 1550_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
            editor.frame(1440_f32, 1550_f32)
          end
          click.call("policy:shuffle")
          click.call("avoid-more")
          click.call("avoid-less")
          mode.mode_state["audition"]["pattern"]["repeat_window"].as_i.should eq(1)
          click.call("avoid-more")
          state = -> { mode.mode_state["audition"]["pattern"] }
          state.call["repeat_window"].as_i.should eq(2)
          editor.run_command("sound.select_random").should be_true
          editor.frame(1440_f32, 1550_f32)
          state.call["repeat_window"].as_i.should eq(0)
          editor.run_command("sound.select_shuffle").should be_true
          editor.frame(1440_f32, 1550_f32)
          state.call["selection_mode"].as_s.should eq("shuffle")
          mode.save
          mode.audition(output: false, pattern: true)
          bank = A::SfxBank.from_json(File.read(file.path))
          bank.groups["step"].avoid_last.should eq(2)
          game = A::Headless.new
          clips = {"tap.wav" => A::Sound.load(Garnet::Content::FileSource.new(File.join(File.dirname(file.path), "tap.wav")))}
          game.output.send { |engine| engine.bank_player(bank, clips).start_pattern("step") }
          studio = Slice(Float32).new(57600)
          mode.monitor.mixer.render(studio)
          60.times { |i| (game.render(480) == studio[i * 960, 960]).should be_true }
          indices = state.call["triggers"].as_a.map(&.["entry_index"].as_i)
          indices.size.should eq(12)
          mode.monitor.events.first.summary(48000, 0_u64).should contain("#{indices.first + 1}. tap.wav")
          indices.each_slice(4, &.sort.should(eq([0, 1, 2, 3])))
          indices.each_cons(3, &.uniq.size.should(eq(3)))
          file.document.undo.should be_true
          file.document.tree["groups"]["step"]["mode"].should eq("random")
        ensure
          game.try(&.close)
        end
      end

      it "validates bank shuffle edits atomically and preserves group metadata" do
        kind = E::SoundDocumentType.new("sfxbank")
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(%([{"op":"set_group","name":"hit","value":{"entries":[{"sound":"tap.wav"}],"notes":"Keep"}}])).as_a)
        doc.apply_json(JSON.parse(%([{"op":"set_selection","name":"hit","mode":"shuffle","avoid_last":4}])).as_a)
        doc.tree["groups"]["hit"]["notes"].should eq("Keep")
        saved = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_selection","name":"hit","mode":"random"},
             {"op":"set_selection","name":"hit","mode":"shuffle","avoid_last":0}]
            JSON
        end
        doc.to_json.should eq(saved)
        kind.operations_schema(D::Registry.new).to_json.should contain("shuffle")
        kind.document_schema(D::Registry.new).to_json.should contain("avoid_last")
      end

      it "edits a bank voice policy and reports actual replacements in the trigger history" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1440_f32, 1550_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            router.activate(present.call.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
            present.call
          end
          click.call("asset:bank")
          file = session.document("bank")
          doc = file.document
          policy = -> { mode.mode_state["audition"]["pattern"]["voice_policy"] }
          policy.call.should eq("reject")
          click.call("voice-policy:stop_oldest")
          mode.audition(output: false)
          mode.audition(output: false)
          mode.monitor.tracks.size.should eq(1)
          mode.monitor.skipped.should eq(0)
          events = mode.mode_state["audition"]["pattern"]["triggers"].as_a
          events[1]["replaced_voice"].should eq(events[0]["voice"])
          events[0]["voice"].as_i.should be > 0
          mode.monitor.events.last.summary(48000, 0_u64).should contain("Replaced")
          editor.run_command("sound.voice_stop_quietest").should be_true
          present.call
          policy.call.should eq("stop_quietest")
          click.call("voice-release:10")
          mode.save
          bank = A::SfxBank.from_json(File.read(file.path))
          group = bank.groups["step"]
          group.voice_policy.should eq("stop_quietest")
          group.voice_release_ms.should eq(10)
          mode.audition(output: false)
          mode.audition(output: false)
          mode.monitor.tracks.size.should eq(2)
          game = A::Headless.new
          clips = {"tap.wav" => A::Sound.load(Garnet::Content::FileSource.new(File.join(File.dirname(file.path), "tap.wav")))}
          game.output.send do |engine|
            player = engine.bank_player(bank, clips)
            2.times { player.trigger("step") }
          end
          studio = Slice(Float32).new(960)
          mode.monitor.mixer.render(studio)
          studio.first.should be > studio.last
          3.times { |i| (game.render(160) == studio[i * 320, 320]).should be_true }
          mode.monitor.sweep
          mode.monitor.tracks.size.should eq(1)
          doc.undo.should be_true
          present.call
          mode.mode_state["audition"]["pattern"]["voice_release_ms"].should eq(0)
          policy.call.should eq("stop_quietest")
        ensure
          router.try(&.close)
          game.try(&.close)
        end
      end

      it "patches only the bank voice policy and rejects invalid batches" do
        kind = E::SoundDocumentType.new("sfxbank")
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_group","name":"hit","value":{"entries":[{"sound":"tap.wav"}],"notes":"Keep me","voice_release_ms":8}}]
          JSON
        before = doc.to_json
        doc.apply_json([JSON.parse(%({"op":"set_voice_policy","name":"hit","policy":"stop_oldest"}))])
        doc.tree["groups"]["hit"]["voice_release_ms"].should eq(8)
        doc.tree["groups"]["hit"]["notes"].should eq("Keep me")
        saved = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_voice_policy","name":"hit","policy":"reject"},
             {"op":"set_voice_policy","name":"hit","policy":"stop_quietest","release_ms":-1}]
            JSON
        end
        doc.to_json.should eq(saved)
        doc.undo.should be_true
        doc.to_json.should eq(before)
        kind.operations_schema(D::Registry.new).to_json.should contain("stop_quietest")
        kind.document_schema(D::Registry.new).to_json.should contain("voice_release_ms")
      end

      it "auditions a mixed bank, measures pitched boundaries once and matches game output" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          file = session.document("bank")
          settings = A::BankPattern.new(count: 3, interval: 0.0, after_clip: true)
          entries = [A::VariationEntry.new("tap.wav"), A::VariationEntry.new("long.wav", pitch: 2_f32)]
          group = A::SfxGroup.new("step", entries, mode: :sequence, max_voices: 1, pattern: settings)
          file.document.apply_json([JSON.parse({op: "set_group", name: "step", value: group.to_json_any}.to_json)])
          file.save
          mode.reveal_reference(%w[bank step]).should be_true
          editor.frame(1280_f32, 880_f32)
          mode.audition(output: false)
          mode.monitor.tracks.map(&.name).should eq(["tap.wav"])
          mode.monitor.mixer.render(Slice(Float32).new(4096))
          mode.audition(output: false)
          mode.monitor.tracks.map(&.name).should eq(["long.wav"])
          {% if flag?(:garnet_profile) %}
            profile = mode.monitor.mixer.profile_snapshot
            profile.clip_bytes.should eq(0)
            profile.stream_buffer_bytes.should eq(4096 * 8)
          {% end %}
          state = mode.mode_state["audition"]["pattern"]
          state["streams"].as_a.map(&.as_s).should eq(["long.wav"])
          state["preloaded"].as_a.map(&.as_s).should eq(["tap.wav"])

          mode.audition(output: false, pattern: true)
          mode.mode_state["audition"]["pattern"]["measurement_job"].as_i64.should be > 0
          editor.run_command("sound.stop")
          editor.frame(1280_f32, 880_f32)
          mode.monitor.run.should be_nil
          mode.audition(output: false, pattern: true)
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["pattern"]["measurement_job"].raw
            fail "Variation scan timed out" if Time.instant > deadline
            editor.frame(1280_f32, 880_f32)
            sleep 5.milliseconds
          end
          mode.monitor.repeating?.should be_true
          start = mode.monitor.mixer.sample_clock
          game = A::Headless.new
          root = File.dirname(file.path)
          clips = {"tap.wav" => A::Sound.load(Garnet::Content::FileSource.new(File.join(root, "tap.wav")))}
          streams = {"long.wav" => A::MusicStream.measure(File.join(root, "long.wav"))}
          game.output.play_pattern(A::SfxBank.new({"step" => group}), clips, "step", streams: streams)
          studio = Slice(Float32).new(8192)
          # The 24 kHz mono source ends one frame past 61 seconds.
          # At double pitch the next tap starts exactly 1,464,001 frames later.
          359.times do
            mode.monitor.mixer.render(studio)
            (studio == game.render(4096)).should be_true
          end
          mode.monitor.events.map { |event| event.frame - start }.should eq([0, 2048, 1_466_049])
          mode.monitor.events[1].pitch.should eq(2_f32)
          mode.monitor.skipped.should eq(0)
          mode.audition(output: false, pattern: true)
          mode.mode_state["audition"]["pattern"]["measurement_job"].raw.should be_nil
          mode.monitor.repeating?.should be_true
          file.dirty?.should be_false
        ensure
          game.try(&.close)
        end
      end

      it "switches bank loading from the inspector and palette without changing the document" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          mode.reveal_reference(%w[bank step]).should be_true
          frame = editor.frame(1280_f32, 880_f32)
          router.present(frame)
          item = frame.accessibility.find { |entry| entry.test_id == "sound-bank-stream" } || fail "Missing streaming control"
          router.activate(item.entity).should be_true
          mode.audition(output: false)
          state = mode.mode_state["audition"]["pattern"]
          state["loading"].as_s.should eq("stream")
          state["streams"].as_a.map(&.as_s).should eq(["tap.wav"])
          state["preloaded"].as_a.should be_empty
          editor.run_command("sound.bank_auto").should be_true
          mode.monitor.tracks.should be_empty
          mode.audition(output: false)
          mode.mode_state["audition"]["pattern"]["preloaded"].as_a.map(&.as_s).should eq(["tap.wav"])
          editor.run_command("sound.bank_stream").should be_true
          mode.mode_state["audition"]["pattern"]["loading"].as_s.should eq("stream")
          session.document("bank").dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end

      it "retimes a running pattern through the palette with identical game and studio audio" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("bank")
          settings = A::BankPattern.new(3, 0.4, dynamics: A::BankDynamics.new(0.1, gain_to: 0.5, pitch_to: 1.2))
          file.document.apply_json([JSON.parse({op: "set_pattern", name: "step", value: settings.to_json_any}.to_json)])
          file.save
          before = file.document.to_json
          bad = settings.copy_with(dynamics: A::BankDynamics.new(0.01))
          expect_raises(D::Error) { file.document.apply_json([JSON.parse({op: "set_pattern", name: "step", value: bad.to_json_any}.to_json)]) }
          file.document.to_json.should eq(before)
          mode.reveal_reference(%w[bank step]).should be_true
          editor.frame(1200_f32, 800_f32)
          mode.audition(output: false, pattern: true)
          game = A::Headless.new
          bank = A::SfxBank.from_json(File.read(file.path))
          clips = {"tap.wav" => A::Sound.load(Garnet::Content::FileSource.new(File.join(File.dirname(file.path), "tap.wav")))}
          cue = game.output.play_pattern(bank, clips, "step")
          pcm = Slice(Float32).new(9600)
          mode.monitor.mixer.render(pcm)
          pcm.should eq(game.render(4800))
          editor.run_command("sound.intensity_100")
          editor.frame(1200_f32, 800_f32)
          game.output.pattern_intensity(cue, 1.0)
          mode.mode_state["audition"]["pattern"]["next_frame"].as_i.should eq(8400)
          3.times do
            mode.monitor.mixer.render(pcm)
            4.times { |i| (game.render(1200) == pcm[i * 2400, 2400]).should be_true }
          end
          mode.monitor.events.map(&.frame).should eq([0, 8400, 13200])
          file.dirty?.should be_false
        ensure
          game.try(&.close)
        end
      end

      it "keeps previews local until applied, isolates groups and restores authored timing on undo" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 880_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 880_f32)
          end
          click.call("asset:bank")
          click.call("timing")
          click.call("after")
          click.call("seed")
          file = session.document("bank")
          file.dirty?.should be_false
          click.call("apply-pattern")
          file.dirty?.should be_true
          mode.save
          stored = A::SfxBank.from_json(File.read(file.path)).groups["step"].pattern
          stored.should eq(A::BankPattern.new(after_clip: true, seed: 1_i64))
          click.call("interval")
          editor.run_command("sound.reset_pattern")
          mode.mode_state["audition"]["pattern"]["after_clip"].as_bool.should be_true
          file.dirty?.should be_false
          click.call("remove-pattern")
          file.document.tree["groups"]["step"]["pattern"]?.should be_nil
          editor.run_command("workspace.undo")
          editor.frame(1280_f32, 880_f32)
          mode.mode_state["audition"]["pattern"]["saved"]["seed"].as_i.should eq(1)
          second = A::SfxGroup.new("other", [A::VariationEntry.new("tap.wav")])
          file.document.apply_json([JSON.parse({op: "set_group", name: "other", value: second.to_json_any}.to_json)])
          editor.frame(1280_f32, 880_f32)
          mode.choose_item("other")
          mode.mode_state["audition"]["pattern"]["after_clip"].as_bool.should be_false
          mode.choose_item("step")
          mode.mode_state["audition"]["pattern"]["after_clip"].as_bool.should be_true
        ensure
          router.try(&.close)
        end
      end

      it "replays a saved pattern with matching game and studio samples, trigger frames and skips" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("bank")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_pattern","name":"step","value":{"delay":0.025,"interval":0.05,"count":24,"jitter":0.8,"seed":538}}]
            JSON
          before = file.document.to_json
          expect_raises(D::Error) do
            file.document.apply_json(JSON.parse(%([{"op":"remove_pattern","name":"step"},{"op":"set_pattern","name":"step","value":{"interval":0}}])).as_a)
          end
          file.document.to_json.should eq(before)
          file.save
          mode.reveal_reference(%w[bank step]).should be_true
          editor.frame(1280_f32, 880_f32)
          mode.audition(output: false, pattern: true)
          mode.monitor.tracks.should be_empty
          game = A::Headless.new
          bank = A::SfxBank.from_json(File.read(file.path))
          clips = {"tap.wav" => A::Sound.load(Garnet::Content::FileSource.new(File.join(File.dirname(file.path), "tap.wav")))}
          events = [] of A::BankAttempt
          observer = ->(event : A::BankAttempt) { events << event; nil }
          game.output.send { |engine| engine.bank_player(bank, clips).start_pattern("step", observer: observer) }
          studio = Slice(Float32).new(240000)
          mode.monitor.mixer.render(studio)
          240.times do |i|
            (game.render(500) == studio[i * 1000, 1000]).should be_true
          end
          game.events.should be_empty
          events.size.should eq(24)
          events.first.frame.should eq(1200)
          events.map(&.frame).should eq(mode.monitor.events.map(&.frame))
          events.map(&.skipped).should eq(mode.monitor.events.map(&.skipped))
          mode.monitor.skipped.should be > 0
          mode.monitor.repeating?.should be_false
          mode.monitor.history_start.should eq(0)
          mode.mode_state["audition"]["pattern"]["saved"]["seed"].as_i.should eq(538)
        ensure
          game.try(&.close)
        end
      end
    end

    describe E::SoundMode do
      it "edits a playlist, follows a section reference, and compares queued studio jumps with game samples" do
        SoundSpec.project(true) do |editor, session, mode|
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 820_f32)
          end
          mode.open_asset("song")
          editor.run_command("sound.playlist")
          click.call("clip:tap")
          click.call("add-section")
          click.call("clip:long")
          click.call("add-section")
          click.call("section-up")
          click.call("playlist-loop")
          click.call("section-curve:equal_power")
          click.call("section-curve:linear")
          click.call("section-cut")
          editor.run_command("workspace.undo")
          file = session.document("song")
          doc = file.document
          list = A::AdaptiveMusic.from_json(doc.tree).playlist.not_nil!
          list.sounds.should eq(%w[long.wav tap.wav])
          list.loop?.should be_true
          list.sections.first.fade_beats.should eq(1.0)
          list.sections.first.curve.should eq("linear")
          click.call("remove-section")
          editor.run_command("workspace.undo")
          doc.tree["playlist"]["sections"].as_a.size.should eq(2)
          edited = A::MusicPlaylist.new([list.sections.first.copy_with(bpm: 240.0, entry_beats: 1.0, length_beats: 8.0), list.sections.last], true)
          doc.apply_json([JSON.parse({op: "set_playlist", value: edited.to_json_any}.to_json)])
          mode.save
          mode.reveal_reference(%w[song playlist tap]).should be_true
          mode.reveal_reference(%w[song playlist gone]).should be_false
          editor.frame(1280_f32, 820_f32)
          JSON.parse(mode.attachment_sources.last.capture.text)["sound"].as_s.should eq("tap.wav")
          mode.mode_state["ids"][0].as_s.should eq("tap")
          editor.run_command("sound.section_waveform").should be_true
          SoundSpec.await_wave(editor, mode)
          editor.run_command("sound.record_mix").should be_true
          mode.audition(output: false)
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["music_job"].as_i64?
            fail "Playlist scan timed out" if Time.instant > deadline
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          song = A::AdaptiveMusic.from_json(File.read(file.path))
          saved = song.playlist.not_nil!
          saved.sections.should eq(edited.sections)
          streams = saved.sounds.to_h { |sound| {sound, A::MusicStream.measure(File.join(File.dirname(file.path), sound))} }
          game = A::Headless.new
          cue = game.output.play_playlist(song, streams)
          compare = ->(frames : Int32) do
            studio = Slice(Float32).new(frames * 2)
            mode.monitor.mixer.render(studio) if frames > 0
            studio.should eq(game.render(frames))
            state = mode.mode_state["audition"]["playlist"]
            status = game.output.playlist_status(cue).as(A::PlaylistStatus)
            state["section"].as_s.should eq(status.section)
            state["position"].as_i64.should eq(status.position)
            state["remaining"].as_i64.should eq(status.remaining)
            state["queued"].as_s?.should eq(status.queued)
            state["outgoing"].as_s?.should eq(status.outgoing)
            state["fade_remaining"].as_i64.should eq(status.fade_remaining)
          end
          compare.call(251)
          mode.mode_state["audition"]["waveform"]["position"].raw.should be_nil
          editor.run_command("sound.queue_bar")
          game.output.queue_section(cue, "tap", "bar")
          compare.call(0)
          mode.mode_state["audition"]["playlist"]["remaining"].as_i.should eq(48000 - 251)
          editor.run_command("sound.cancel_jump")
          game.output.cancel_jump(cue)
          compare.call(0)
          mode.mode_state["audition"]["playlist"]["queued"].raw.should be_nil
          click.call("queue:beat")
          game.output.queue_section(cue, "tap", "beat")
          compare.call(12000)
          state = mode.mode_state["audition"]["playlist"]
          mode.mode_state["audition"]["waveform"]["position"].as_i.should eq(251)
          state["section"].as_s.should eq("tap")
          state["outgoing"].as_s.should eq("long")
          state["curve"].as_s.should eq("linear")
          state["fade_frames"].as_i.should eq(2047)
          state["fade_remaining"].as_i.should eq(2047 - 251)
          compare.call(2100)
          mode.mode_state["audition"]["recording"]["frames"].should eq(14351)
          mode.mode_state["audition"]["playlist"]["outgoing"].raw.should be_nil
          mode.mode_state["audition"]["playlist"]["section"].as_s.should eq("long")
          editor.run_command("sound.stop")
          mode.monitor.mixer.voice_count.should eq(0)
        ensure
          game.try(&.close)
          router.try(&.close)
        end
      end

      it "edits a playlist on the resampled waveform and splits at a snapped bar without changing the recording" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          file = session.document("song")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_playlist","value":{"loop":true,"sections":[
            {"name":"Verse","sound":"long.wav","bpm":120,"entry_beats":2,"length_beats":16,"fade_beats":1,"curve":"linear","note":"Keep"},
            {"name":"Verse 2","sound":"tap.wav","bpm":120}]}}]
            JSON
          file.save
          mode.reveal_reference(%w[song playlist Verse]).should be_true
          router = Garnet::UI::Router.new
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.section_waveform").should be_true
          wave = SoundSpec.await_wave(editor, mode)
          wave["source_rate"].should eq(24000)
          read = ->{ mode.mode_state["audition"]["region"] }
          read.call["first"].as_i.should eq(48000)
          read.call["limit"].as_i.should eq(432000)
          editor.run_command("sound.zoom_region")
          SoundSpec.await_wave(editor, mode)
          editor.run_command("sound.section_snap_bar").should be_true
          mode.mode_state["audition"]["section_snap"].as_s.should eq("bar")
          frame = editor.frame(1280_f32, 900_f32)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-waveform")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + bounds.width * 0.65_f32, y)
          router.down
          router.move(bounds.x + bounds.width * 0.36_f32, y)
          router.up
          editor.frame(1280_f32, 900_f32)
          read.call["first"].as_i.should eq(144000)
          read.call["limit"].as_i.should eq(336000)
          file.dirty?.should be_false
          editor.run_command("sound.use_section_region").should be_true
          rows = ->{ doc.tree["playlist"]["sections"].as_a }
          rows.call.first["entry_beats"].as_f.should eq(6.0)
          rows.call.first["length_beats"].as_f.should eq(8.0)
          rows.call.first["note"].as_s.should eq("Keep")
          editor.run_command("workspace.undo")
          editor.frame(1280_f32, 900_f32)
          editor.run_command("sound.split_section").should be_true
          items = rows.call
          items.map(&.["name"].as_s).should eq(["Verse", "Verse 3", "Verse 2"])
          items[0]["length_beats"].as_f.should eq(4.0)
          items[0]["fade_beats"]?.should be_nil
          items[1]["entry_beats"].as_f.should eq(6.0)
          items[1]["length_beats"].as_f.should eq(12.0)
          items[1]["fade_beats"].as_i.should eq(1)
          items[1]["curve"].as_s.should eq("linear")
          doc.tree["playlist"]["loop"].as_bool.should be_true
          editor.run_command("workspace.undo")
          rows.call.size.should eq(2)
          rows.call.first["length_beats"].as_i.should eq(16)
          editor.run_command("workspace.redo")
          mode.save
          A::AdaptiveMusic.from_json(File.read(file.path)).playlist.not_nil!.sections.size.should eq(3)
        ensure
          router.try(&.close)
        end
      end

      it "builds a new playlist from regions and keeps the original samples across a split" do
        SoundSpec.project(varied: true) do |editor, session, mode|
          file = session.document("song")
          path = File.join(File.dirname(file.path), "tap.wav")
          before = File.read(path)
          mode.open_asset("song")
          editor.run_command("sound.playlist")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.waveform")
          SoundSpec.await_wave(editor, mode)
          mode.select_region(128, 1920)
          editor.run_command("sound.add_section_region").should be_true
          editor.frame(1280_f32, 820_f32)
          original = A::AdaptiveMusic.from_json(file.document.tree)
          mode.select_region(901, 1350)
          editor.run_command("sound.split_section").should be_true
          split = A::AdaptiveMusic.from_json(file.document.tree)
          split.playlist.not_nil!.sounds.should eq(["tap.wav"])
          streams = {"tap.wav" => A::MusicStream.measure(path)}
          render = ->(song : A::AdaptiveMusic) do
            game = A::Headless.new
            begin
              cue = game.output.play_playlist(song, streams)
              samples = game.render(1792).dup
              samples.first.should be_close(0.04, 0.001)
              game.events.should eq([A::CueFinished.new(cue, :finished)])
              samples
            ensure
              game.close
            end
          end
          render.call(original).should eq(render.call(split))
          mode.save
          File.read(path).should eq(before)
        end
      end

      it "keeps playlist ranges isolated from other pinned clips and preserves open ends" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("song")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_playlist","value":{"sections":[{"name":"Hit","sound":"tap.wav","bpm":137},{"name":"Other","sound":"missing.wav","bpm":120}]}}]
            JSON
          file.save
          mode.reveal_reference(%w[song playlist Hit]).should be_true
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.section_waveform").should be_true
          SoundSpec.await_wave(editor, mode)
          editor.run_command("sound.split_section").should be_false
          mode.select_region(1024, 2048)
          editor.run_command("sound.split_section").should be_true
          rows = file.document.tree["playlist"]["sections"].as_a
          rows[1]["length_beats"]?.should be_nil
          (rows[1]["entry_beats"].as_f * 48000 * 60 / 137).round.should eq(1024)
          editor.run_command("workspace.undo")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.next")
          editor.run_command("sound.use_section_region").should be_false
          editor.run_command("sound.split_section").should be_false
          file.document.tree["playlist"]["sections"].as_a.size.should eq(2)
        end
      end

      it "validates playlist operations atomically and publishes their schema" do
        type = E::SoundDocumentType.new("music")
        registry = D::Registry.new
        type.operations_schema(registry).to_json.should contain("entry_beats")
        type.document_schema(registry)["properties"]["playlist"]["properties"]["sections"]["items"]["properties"]["fade_beats"]["minimum"].as_i.should eq(0)
        doc = type.create_blank(registry, {"sound" => JSON::Any.new("tap.wav")})
        before = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_tempo","bpm":90,"beats_per_bar":3},
             {"op":"set_playlist","value":{"sections":[{"name":"Verse","sound":"tap.wav","bpm":90,"entry_beats":-1}]}}]
            JSON
        end
        doc.to_json.should eq(before)
      end

      it "streams music beyond the short clip limit and loops at the resampled boundary" do
        SoundSpec.project(true) do |editor, session, mode|
          mode.open_asset("song")
          doc = session.document("song").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_stem","name":"Main","value":{"sound":"long.wav"}},
             {"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}}]
            JSON
          editor.frame(1280_f32, 820_f32)
          mode.choose_item("Default")
          mode.audition(output: false)
          mode.mode_state["audition"]["music_job"].raw.should be_nil
          mode.mode_state["audition"]["music"]["streamed_stems"].as_a.map(&.as_s).should eq(["Main"])
          block = Slice(Float32).new(4800 * 2)
          610.times { mode.monitor.mixer.render(block) }
          mode.monitor.mixer.render(block)
          block[0].should be_close(0.75, 0.001)
          block[4].should be_close(0.25, 0.001)
          mode.monitor.mixer.stop(mode.monitor.tracks.first.voice)
          mode.monitor.sweep
          mode.monitor.player.should be_nil
          mode.monitor.message.should contain("Main")
          mode.audition(output: false)
          mode.monitor.mixer.voice_count.should eq(1)
          editor.run_command("sound.stop")
          mode.monitor.mixer.voice_count.should eq(0)
        end
      end

      it "cancels stale loop scans, then caches the measured anchor across auditions" do
        SoundSpec.project(true) do |editor, session, mode|
          mode.open_asset("song")
          doc = session.document("song").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_stem","name":"Main","value":{"sound":"long.wav"}},
             {"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}},
             {"op":"set_transition","value":{"from":"Default","to":"Quiet","grid":"loop","anchor":"Main"}}]
            JSON
          editor.frame(1280_f32, 820_f32)
          mode.choose_item("Default")
          mode.audition(output: false)
          mode.mode_state["audition"]["music_job"].as_i64.should be > 0
          editor.run_command("sound.stop")
          mode.mode_state["audition"]["music_job"].raw.should be_nil
          mode.monitor.player.should be_nil
          mode.audition(output: false)
          doc.apply_json(JSON.parse(%([{"op":"set_tempo","bpm":100,"beats_per_bar":4}])).as_a)
          editor.frame(1280_f32, 820_f32)
          mode.mode_state["audition"]["music_job"].raw.should be_nil
          mode.monitor.player.should be_nil
          mode.audition(output: false)
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["music_job"].as_i64?
            fail "Music scan timed out" if Time.instant > deadline
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          mode.monitor.mixer.voice_count.should eq(1)
          mode.monitor.mixer.render(Slice(Float32).new(32))
          mode.choose_item("Quiet")
          mode.audition(output: false)
          mode.mode_state["audition"]["music"]["transition_frame"].as_i.should eq(61 * 48000 + 2)
          editor.run_command("sound.stop")
          mode.audition(output: false)
          mode.mode_state["audition"]["music_job"].raw.should be_nil
          mode.monitor.mixer.voice_count.should eq(1)
        end
      end

      it "streams a long pickup on demand and preserves its scheduled change if a replacement is missing" do
        SoundSpec.project(long_clip: true) do |editor, session, mode|
          file = session.document("song")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}},
             {"op":"set_state","name":"Broken","value":{"stem_gains":{"Main":1}}},
             {"op":"set_transition","value":{"from":"Default","to":"Quiet","grid":"beat","accent":"long.wav","lead_beats":0.5,"fade_beats":0.25}},
             {"op":"set_transition","value":{"from":"Default","to":"Broken","grid":"beat","accent":"missing.wav"}}]
            JSON
          file.save
          mode.reveal_reference(%w[song Default]).should be_true
          editor.frame(1280_f32, 820_f32)
          mode.audition(output: false)
          game = A::Headless.new
          streams = %w[tap.wav long.wav].to_h { |name| {name, A::MusicStream.new(File.join(File.dirname(file.path), name))} }
          song = A::AdaptiveMusic.from_json(file.document.tree)
          cue = game.output.play_music(song, streams: streams)
          compare = ->(frames : Int32) do
            block = Slice(Float32).new(frames * 2)
            mode.monitor.mixer.render(block)
            (game.render(frames) == block).should be_true
          end
          compare.call(1024)
          mode.choose_item("Quiet")
          mode.audition(output: false)
          game.output.transition_music(cue, "Quiet")
          mode.monitor.mixer.voice_count.should eq(2)
          info = mode.mode_state["audition"]["music"]
          info["streamed_accent"].as_bool.should be_true
          info["accent"].as_s.should eq("long.wav")
          info["accent_frame"].as_i.should eq(12000)
          info["transition_frame"].as_i.should eq(24000)
          info["fade_end_frame"].as_i.should eq(30000)
          {% if flag?(:garnet_profile) %}
            mode.monitor.mixer.profile_snapshot.clip_bytes.should eq(0)
            mode.monitor.mixer.profile_snapshot.stream_buffer_bytes.should eq(2 * 4096 * 8)
          {% end %}
          compare.call(12000)
          mode.choose_item("Broken")
          mode.audition(output: false)
          mode.mode_state["audition"]["message"].as_s.should contain("missing.wav")
          mode.mode_state["audition"]["music"]["target"].as_s.should eq("Quiet")
          mode.monitor.mixer.voice_count.should eq(2)
          compare.call(20000)
          mode.monitor.sweep
          mode.mode_state["audition"]["music"]["source"].as_s.should eq("Quiet")
          editor.run_command("sound.stop")
          mode.monitor.mixer.voice_count.should eq(0)
          file.dirty?.should be_false
        ensure
          game.try(&.close)
        end
      end

      it "can preload a pickup independently of its streamed stem and release it for later transitions" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("song")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}},
             {"op":"set_transition","value":{"from":"*","to":"Quiet","grid":"beat","accent":"tap.wav"}}]
            JSON
          file.save
          mode.reveal_reference(%w[song Default]).should be_true
          editor.run_command("sound.transitions")
          editor.frame(1280_f32, 820_f32)
          mode.audition(output: false)
          mode.monitor.mixer.render(Slice(Float32).new(16))
          mode.choose_item("Quiet")
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.stream_accent").should be_false
          editor.run_command("sound.preload_accent").should be_true
          editor.run_command("sound.preload_accent").should be_false
          editor.run_command("sound.stream_accent").should be_true
          mode.mode_state["audition"]["accent_cache"]["job"].raw.should be_nil
          editor.run_command("sound.preload_accent").should be_true
          deadline = Time.instant + 10.seconds
          while mode.mode_state["audition"]["accent_cache"]["job"].raw
            fail "Accent preload timed out" if Time.instant > deadline
            editor.frame(1280_f32, 820_f32)
            sleep 5.milliseconds
          end
          mode.mode_state["audition"]["accent_cache"]["clips"].as_a.map(&.as_s).should eq(["tap.wav"])
          mode.audition(output: false)
          mode.mode_state["audition"]["music"]["streamed_accent"].as_bool.should be_false
          editor.run_command("sound.stream_accent")
          mode.monitor.mixer.voice_count.should eq(2)
          mode.audition(output: false)
          mode.mode_state["audition"]["music"]["streamed_accent"].as_bool.should be_true
          mode.monitor.mixer.voice_count.should eq(2)
          file.dirty?.should be_false
        end
      end

      it "drags pickup and fade lengths around a fixed change point with one undo per gesture" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("song")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}},
             {"op":"set_transition","value":{"from":"*","to":"Quiet","accent":"tap.wav","lead_beats":0.5,"fade_beats":1}}]
            JSON
          file.save
          mode.reveal_reference(%w[song Quiet]).should be_true
          editor.run_command("sound.transitions")
          router = Garnet::UI::Router.new
          drag = ->(start : Float32, finish : Float32) do
            frame = editor.frame(1280_f32, 900_f32)
            router.present(frame)
            strip = frame.accessibility.find { |item| item.test_id == "sound-transition-timing" } || fail "Missing transition timing strip"
            bounds = strip.bounds
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width * start, y)
            router.down
            router.move(bounds.x + bounds.width * ((start + finish) / 2), y)
            router.move(bounds.x + bounds.width * finish, y)
            router.up
            editor.frame(1280_f32, 900_f32)
          end
          rule = ->{ A::AdaptiveMusic.from_json(file.document.tree).transitions.first }
          drag.call(0.375_f32, 0.25_f32)
          rule.call.lead_beats.should eq(1.0)
          drag.call(0.75_f32, 0.875_f32)
          rule.call.fade_beats.should eq(1.5)
          editor.run_command("workspace.undo")
          rule.call.fade_beats.should eq(1.0)
          rule.call.lead_beats.should eq(1.0)
          editor.run_command("workspace.undo")
          rule.call.lead_beats.should eq(0.5)
          drag.call(0.75_f32, 0.25_f32)
          rule.call.fade_beats.should eq(0.0)
          rule.call.lead_beats.should eq(0.5)
        ensure
          router.try(&.close)
        end
      end

      it "authors directed transitions through the studio and matches game PCM across a pickup and fade" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 820_f32)
          end
          click.call("asset:song")
          file = session.document("song")
          doc = file.document
          doc.apply_json(JSON.parse(%([{"op":"set_state","name":"Quiet","value":{"stem_gains":{"Main":0}}}])).as_a)
          editor.run_command("sound.transitions")
          click.call("state:Quiet")
          click.call("from:Default")
          click.call("grid:division")
          click.call("curve:linear")
          click.call("accent")
          rule = A::AdaptiveMusic.from_json(doc.tree).transitions.first
          rule.should eq(A::MusicTransition.new("Default", "Quiet", "division", 2, 2.0, "linear", "tap.wav"))
          click.call("remove-transition")
          doc.tree["transitions"].as_a.should be_empty
          editor.run_command("workspace.undo")
          doc.tree["transitions"].as_a.size.should eq(1)
          edited = rule.copy_with(lead_beats: 0.25, fade_beats: 0.5)
          doc.apply_json([JSON.parse({op: "set_transition", value: edited.to_json_any}.to_json)])
          mode.save
          editor.frame(1280_f32, 820_f32)
          song = A::AdaptiveMusic.from_json(File.read(file.path))
          song.transitions.should eq([edited])
          game = A::Mixer.new
          tap = A::Sound.load(Garnet::Content::FileSource.new(File.join(File.dirname(file.path), "tap.wav")))
          runtime = A::AdaptiveMusicPlayer.new(song, {"tap.wav" => tap}, game)
          runtime.start
          mode.choose_item("Default")
          mode.audition(output: false)
          compare = ->(frames : Int32) do
            actual = Slice(Float32).new(frames * 2)
            expected = Slice(Float32).new(frames * 2)
            mode.monitor.mixer.render(actual)
            game.render(expected)
            actual.should eq(expected)
          end
          compare.call(1000)
          mode.choose_item("Quiet")
          mode.audition(output: false)
          runtime.transition_to("Quiet")
          status = mode.mode_state["audition"]["music"]
          status["source"].as_s.should eq("Default")
          status["target"].as_s.should eq("Quiet")
          status["accent_frame"].as_i.should eq(6000)
          status["transition_frame"].as_i.should eq(12000)
          status["fade_frames"].as_i.should eq(12000)
          compare.call(21500)
          compare.call(4000)
          mode.monitor.sweep
          mode.mode_state["audition"]["music"]["pending"].as_bool.should be_false
          mode.monitor.tracks.size.should eq(1)
          editor.run_command("sound.stop")
          mode.monitor.mixer.voice_count.should eq(0)
        ensure
          router.try(&.close)
        end
      end

      it "validates transition operations atomically and restores related rules on state undo" do
        type = E::SoundDocumentType.new("music")
        registry = D::Registry.new
        schema = type.operations_schema(registry)
        schema.to_json.should contain("lead_beats")
        doc = type.create_blank(registry, {"sound" => JSON::Any.new("tap.wav")})
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_state","name":"End","value":{"stem_gains":{}}},
           {"op":"set_transition","value":{"from":"Default","to":"End","grid":"beat"}},
           {"op":"set_transition","value":{"from":"*","to":"*","grid":"bar"}}]
          JSON
        before = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"remove_transition","from":"*","to":"*"},
             {"op":"set_transition","value":{"from":"Missing","to":"End"}}]
            JSON
        end
        doc.to_json.should eq(before)
        doc.apply_json(JSON.parse(%([{"op":"remove_state","name":"End"}])).as_a)
        doc.tree["transitions"].as_a.map(&.["from"].as_s).should eq(["*"])
        doc.undo.should be_true
        doc.to_json.should eq(before)
      end
    end

    describe E::SoundMode do
      it "saves a rack preset in the inspector and pastes a detached copy across mixer documents" do
        SoundSpec.project(second_mixer: true) do |editor, session, mode|
          mode.open_asset("mix")
          mode.choose_item("master")
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1280_f32, 1200_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            entry = present.call.accessibility.find!(&.test_id.==("sound-#{id}"))
            router.activate(entry.entity).should be_true
          end
          click.call("insert:delay")
          click.call("bypass:0")
          click.call("rack-presets")
          field = present.call.accessibility.find!(&.test_id.==("sound-input:Preset name"))
          router.focus_entity(field.entity).should be_true
          router.text_input("Echo").should be_true
          click.call("save-rack")
          present.call
          doc = session.document("mix").document
          doc.tree["rack_presets"]["Echo"][0]["bypassed"].as_bool.should be_true
          editor.run_command("sound.copy_chain").should be_true
          click.call("bypass:0")
          click.call("apply-rack:Echo")
          doc.tree["master_effects"].as_a.map(&.["bypassed"].as_bool).should eq([false, true])
          mode.save.should be_true
          JSON.parse(File.read(session.document("mix").path))["rack_presets"].should eq(doc.tree["rack_presets"])
          mode.open_asset("second")
          mode.choose_item("sfx")
          present.call
          destination = session.document("second").document
          before = destination.to_json
          editor.run_command("sound.paste_chain").should be_true
          destination.tree["buses"][1]["effects"].should eq(doc.tree["rack_presets"]["Echo"])
          editor.run_command("workspace.undo")
          destination.to_json.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "shows compressor and limiter readings from the audition rack and clears them on stop" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          effects = %w[compressor lookahead_compressor limiter lookahead_limiter]
          doc.apply_json(effects.map do |kind|
            params = kind.ends_with?("limiter") ? {ceiling_db: -20.0} : {threshold_db: -30.0}
            JSON.parse({op: "add_effect", bus: "master", effect: {type: kind, params: params}}.to_json)
          end)
          mode.open_asset("mix")
          mode.choose_item("master")
          # The accessibility tree only exposes visible widgets. Fit the whole rack.
          frame = editor.frame(1280_f32, 3200_f32)
          readings = -> { mode.mode_state["audition"]["meters"]["master"]["dynamics"].as_a }
          effects.each_index do |index|
            frame.accessibility.compact_map(&.test_id).should contain("sound-dynamics:#{index}")
          end
          readings.call.map(&.["type"].as_s).should eq(effects)
          mode.layer(output: false, pcm: true)
          mode.monitor.mixer.render(Slice(Float32).new(3072))
          meters = readings.call
          meters.first["reduction_db"].as_f.should be > 8
          meters.first["input_peak"].as_f.should be_close(0.2, 0.001)
          meters.each_with_index do |meter, index|
            meter["index"].as_i.should eq(index)
            actual = mode.monitor.mixer.effects(mode.monitor.mixer.master)[index].as(A::DynamicsEffect).dynamics_meter
            meter["output_peak"].as_f.should be_close(actual.output_peak, 1e-6)
          end
          editor.run_command("sound.stop")
          readings.call.each do |meter|
            meter["reduction_db"].as_f.should eq(0)
            meter["input_peak"].as_f.should eq(0)
            meter["output_peak"].as_f.should eq(0)
          end
        end
      end

      it "auditions the limiter ceiling from the transfer graph and commits on release" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json([JSON.parse({op: "add_effect", bus: "master", effect: {type: "lookahead_limiter", params: {knee_db: 4}}}.to_json)])
          mode.open_asset("mix")
          mode.choose_item("master")
          router = Garnet::UI::Router.new
          before = doc.to_json
          drag = -> do
            frame = editor.frame(1280_f32, 1040_f32)
            router.present(frame)
            bounds = frame.accessibility.find!(&.test_id.==("sound-dynamics:0")).bounds
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width - 20, y)
            router.down
            router.move(bounds.x + 36, y)
          end
          drag.call
          limiter = mode.monitor.mixer.effects(mode.monitor.mixer.master).first.as(A::LookaheadCompressor)
          limiter.threshold_db.should eq(-24)
          doc.to_json.should eq(before)
          router.blur
          limiter.threshold_db.should eq(-1)
          drag.call
          router.up
          params = doc.tree["master_effects"][0]["params"]
          params["ceiling_db"].as_f.should eq(-24)
          params["knee_db"].as_i.should eq(4)
          editor.run_command("workspace.undo")
          doc.to_json.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "auditions EQ handle drags, cancels on blur and commits both axes as one edit" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json([JSON.parse({op: "add_effect", bus: "master", effect: {type: "eq", params: {mid_q: 2.5}}}.to_json)])
          mode.open_asset("mix")
          mode.choose_item("master")
          router = Garnet::UI::Router.new
          original = doc.to_json
          drag = -> do
            frame = editor.frame(1280_f32, 1040_f32)
            router.present(frame)
            bounds = frame.accessibility.find!(&.test_id.==("sound-eq:0")).bounds
            x = bounds.x + 32 + (bounds.width - 44) * (Math.log10(50) / 3).to_f32
            y = bounds.y + 10 + (bounds.height - 32) / 2
            router.move(x, y)
            router.down
            router.move(x + 8, y - 6)
            router.move(x + 20, y - (bounds.height - 32) / 4)
          end
          drag.call
          filter = mode.monitor.mixer.effects(mode.monitor.buses["master"]).first.as(A::EQFilter)
          filter.mid_gain_db.should be_close(12, 0.1)
          filter.mid_freq_hz.should be > 1000
          doc.to_json.should eq(original)
          router.blur
          filter.mid_gain_db.should eq(0)
          filter.mid_freq_hz.should eq(1000)
          doc.to_json.should eq(original)
          drag.call
          router.up
          params = doc.tree["master_effects"][0]["params"]
          params["mid_freq_hz"].as_f.should be > 1000
          params["mid_gain_db"].as_f.should be_close(12, 0.1)
          params["mid_q"].as_f.should eq(2.5)
          editor.run_command("workspace.undo")
          doc.to_json.should eq(original)
        ensure
          router.try(&.close)
        end
      end

      it "keeps notch edits horizontal, ignores clicks and clamps the cutoff" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          settings = {mode: "notch", q: 11.5, gain_db: 6.0}
          doc.apply_json([JSON.parse({op: "add_effect", bus: "master", effect: {type: "biquad", params: settings}}.to_json)])
          mode.open_asset("mix")
          mode.choose_item("master")
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 1040_f32)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-eq:0")).bounds
          x = bounds.x + 32 + (bounds.width - 44) * (Math.log10(50) / 3).to_f32
          y = bounds.y + 10 + (bounds.height - 32) / 2
          revision = doc.revision
          router.move(x, y)
          router.down
          router.up
          router.down
          router.move(x, y - 30)
          router.up
          doc.revision.should eq(revision)
          router.move(x, y)
          router.down
          router.move(bounds.x, y + 20)
          router.up
          doc.tree["master_effects"][0]["params"].should eq(JSON.parse(settings.merge({cutoff_hz: 30.0}).to_json))
        ensure
          router.try(&.close)
        end
      end

      it "edits a mixer from its channel strips and auditions clips, group limits and bar transitions" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 820_f32)
          end
          click.call("bus:sfx")
          editor.mode_snapshot["selection"]["target"].as_s.should eq("garnet://sound/mix/sfx")
          click.call("insert:reverb")
          file = session.document("mix")
          file.document.tree["buses"][1]["effects"][0]["type"].as_s.should eq("reverb")
          editor.run_command("workspace.undo")
          file.document.tree["buses"][1]["effects"].as_a.should be_empty
          editor.run_command("workspace.redo")
          mode.save.should be_true
          A::MixerConfig.from_json(File.read(file.path)).buses[1].effects.first.type.should eq("reverb")
          mode.audition(output: false)
          mode.monitor.tracks.first.bus.should eq("sfx")
          SoundSpec.await_wave(editor, mode)
          click.call("insert:biquad")
          click.call("option:1:high_pass")
          file.document.tree["buses"][1]["effects"][1]["params"]["mode"].as_s.should eq("high_pass")
          click.call("asset:bank")
          mode.audition(output: false)
          mode.audition(output: false)
          mode.monitor.tracks.size.should eq(1)
          mode.monitor.message.should contain("voice limit")
          mode.mode_state["audition"]["pattern"]["triggers"][1]["skipped"].as_s.should eq("Group voice limit")
          click.call("timing")
          click.call("after")
          click.call("seed")
          mode.audition(output: false, pattern: true)
          state = mode.mode_state["audition"]["pattern"]
          state["repeating"].as_bool.should be_true
          state["fixed_seed"].as_bool.should be_true
          state["after_clip"].as_bool.should be_true
          session.document("bank").dirty?.should be_false
          mode.monitor.mixer.render(Slice(Float32).new(45000, 0_f32))
          mode.monitor.events.map(&.frame).should eq([0, 21248])
          editor.run_command("sound.stop")
          mode.monitor.repeating?.should be_false
          group = A::SfxGroup.new("step", [A::VariationEntry.new("tap.wav"), A::VariationEntry.new("tap.wav", pitch: 1.5_f32)],
            mode: :switch, switch_parameter: "terrain", switch_cases: {"stone" => 0, "sand" => 1})
          session.document("bank").document.apply_json([JSON.parse({op: "set_group", name: "step", value: group.to_json_any}.to_json)])
          click.call("switch:sand")
          mode.audition(output: false)
          mode.monitor.tracks.first.pitch.should eq(1.5_f32)
          click.call("asset:song")
          music_start = mode.monitor.mixer.sample_clock
          mode.audition(output: false)
          mode.monitor.tracks.first.name.should eq("Main")
          mode.monitor.mixer.render(Slice(Float32).new(128, 0_f32))
          mode.audition(output: false)
          mode.monitor.transition_at.should eq(music_start + 96000_u64)
          mode.reveal_reference(%w[mix sfx]).should be_true
          mode.reveal_reference(%w[mix missing]).should be_false
          editor.frame(920_f32, 640_f32)
          mode.audition(output: false)
          mode.monitor.tracks.should_not be_empty
          editor.run_command("workspace.mode.scenes")
          mode.monitor.tracks.should be_empty
        ensure
          router.try(&.close)
        end
      end
    end

    describe E::SoundMode do
      it "edits acoustic volumes over the scene without moving scene entities or committing audition gestures" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry"},
             {"op":"capture_snapshot","name":"Room"},
             {"op":"set_acoustics","value":{"outside":"Dry","zones":{
               "Hall":{"snapshot":"Room","center":[0,0,0],"half_size":[4,3,2],"priority":3,"fade":1},
               "Porch":{"snapshot":"Room","center":[10,0,0],"radius":4,"fade":1}}}}]
            JSON
          file.save
          scene = editor.document.to_json
          camera = editor.viewport.camera_distance
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1400_f32, 960_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            item = present.call.accessibility.find!(&.test_id.==("sound-#{id}"))
            router.activate(item.entity).should be_true
          end
          editor.run_command("sound.zone_3d").should be_true
          stage = mode.zone_stage.not_nil!
          drag = ->(axis : Int32?, dx : Float32, dy : Float32) do
            bounds = present.call.accessibility.find!(&.test_id.==("sound-zone-stage")).bounds
            point = stage.handles.find! { |h| h.axis == axis && h.sign == 1 }.point
            x, y = bounds.x + point[0], bounds.y + point[1]
            router.move(x, y)
            router.down
            router.move(x + dx * 0.5_f32, y + dy * 0.5_f32)
            router.move(x + dx, y + dy)
          end
          zone = ->(key : String) { A::AcousticZone.from_json_any(doc.tree["acoustics"]["zones"][key]) }
          original = doc.tree
          drag.call(0, 32_f32, 0_f32)
          stage.preview.not_nil!.half_size.not_nil!.x.should be > 4
          doc.tree.should eq(original)
          router.blur
          stage.preview.should be_nil
          doc.tree.should eq(original)
          drag.call(0, 32_f32, 0_f32)
          router.up
          hall = zone.call("Hall")
          hall.half_size.not_nil!.x.should be > 4
          hall.half_size.not_nil!.y.should eq(3)
          hall.priority.should eq(3)
          editor.run_command("workspace.undo")
          doc.tree.should eq(original)
          editor.run_command("workspace.redo")
          zone.call("Hall").should eq(hall)
          drag.call(nil, 16_f32, 16_f32)
          router.up
          zone.call("Hall").center.should_not eq(hall.center)
          click.call("zone-tool-fade")
          drag.call(0, -240_f32, 0_f32)
          router.up
          zone.call("Hall").fade.should eq(2)
          click.call("zone-tool-shape")
          click.call("zone-next")
          drag.call(0, 25_f32, 0_f32)
          router.up
          zone.call("Porch").radius.not_nil!.should be > 4
          click.call("zone-tool-listen")
          editor.run_command("sound.zone_center")
          before = doc.revision
          drag.call(nil, 42_f32, 0_f32)
          router.up
          mode.mode_state["audition"]["acoustics"]["listener"][0].as_f.should be > 10
          bounds = present.call.accessibility.find!(&.test_id.==("sound-zone-stage")).bounds
          cx = bounds.x + bounds.width / 2
          cy = bounds.y + bounds.height / 2
          router.move(cx, cy)
          router.down
          router.up
          mode.mode_state["audition"]["acoustics"]["listener"][0].as_f.should be_close(10, 0.01)
          # Center the camera on the porch, then pick the front face of
          # a mesh there rather than the plane through the zone center.
          root = editor.document.preview.root
          root << Garnet::Scene::Components::Transform3D.new(10, 0, 0)
          root << Garnet::Scene::Components::MeshDrawable3D.new(Garnet::Graphics::Mesh3D::UNIT_BOX)
          drag.call(nil, 35_f32, 0_f32)
          router.up
          present.call
          router.move(cx, cy)
          router.down
          router.up
          mode.mode_state["audition"]["acoustics"]["listener"][2].as_f.should be_close(0.5, 0.01)
          distance = stage.distance
          router.wheel(cx, cy, -50_f32)
          stage.distance.should be < distance
          click.call("zone-frame")
          present.call
          stage.distance.should be > distance
          doc.revision.should eq(before)
          editor.run_command("workspace.save")
          file.dirty?.should be_false
          saved = A::MixerConfig.from_json(File.read(file.path))
          saved.acoustics.not_nil!.zones["Hall"].should eq(zone.call("Hall"))
          editor.document.to_json.should eq(scene)
          editor.viewport.camera_distance.should eq(camera)
          click.call("zone-back")
          present.call.accessibility.any?(&.test_id.==("sound-zone-map")).should be_true
          editor.run_command("sound.view_zones")
          editor.run_command("sound.edit_zones").should be_true
          editor.mode.should eq("sound")
          present.call
          mode.mode_state["audition"]["acoustics"]["editing_3d"].as_bool.should be_true
          doc.apply_json([JSON.parse(%({"op":"remove_acoustics"}))])
          present.call
          mode.zone_stage.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "moves a listener through serialized acoustic zones and compares game and studio ramps" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry"},
             {"op":"set_gain","bus":"sfx","gain":0.25},
             {"op":"capture_snapshot","name":"Room"},
             {"op":"set_gain","bus":"sfx","gain":1}]
            JSON
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 1100_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 1100_f32)
          end
          mode.monitor.place(30_f32, 0_f32, obstruction: 0.5_f32)
          editor.run_command("sound.zones")
          click.call("zone-start:Dry")
          click.call("add-zone:Sphere")
          click.call("add-zone:Box")
          click.call("remove-zone")
          editor.run_command("workspace.undo")
          doc.tree["acoustics"]["zones"].as_h.size.should eq(2)
          click.call("zone:Zone 1")
          mode.save
          mode.reveal_reference(["mix", "zones", "Zone 1"]).should be_true
          mode.reveal_reference(["mix", "zones", "gone"]).should be_false
          frame = click.call("zone-route:sfx")
          JSON.parse(mode.attachment_sources.last.capture.text)["snapshot"].as_s.should eq("Room")
          expect_raises(D::Error) { doc.apply_json([JSON.parse(%({"op":"remove_snapshot","name":"Room"}))]) }
          file.dirty?.should be_false
          config = A::MixerConfig.from_json(File.read(file.path))
          output = A::Output.new(mixer_config: config)
          game = A::Headless.new(output)
          output.stream(File.join(File.dirname(file.path), "tap.wav"), A::Channel::Effects)
          mode.audition(output: false)
          compare = ->(x : Float64) do
            output.listeners = {A::Listener.new(A::Position.new(x, 0, 0), A::Position.new(1, 0, 0))}
            samples = Slice(Float32).new(512)
            mode.monitor.mixer.render(samples)
            samples[0].should be > 0
            samples.should eq(game.render(256))
          end
          compare.call(0.0)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-zone-map")).bounds
          router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
          router.down
          router.move(bounds.x + bounds.width / 2 + 100, bounds.y + bounds.height / 2)
          router.up
          editor.frame(1280_f32, 1100_f32)
          mode.mode_state["audition"]["acoustics"]["weights"]["Dry"].as_f.should eq(1)
          compare.call(10.0)
          editor.run_command("sound.zone_center")
          compare.call(0.0)
          file.dirty?.should be_false
          click.call("channels")
          mode.mode_state["audition"]["acoustics"].raw.should be_nil
          mode.monitor.x.should eq(30)
          mode.monitor.obstruction.should eq(0.5)
          mode.monitor.mixer.gain(mode.monitor.buses["sfx"]).should eq(1)
          editor.run_command("sound.view_zones")
          editor.mode.should eq("scenes")
          editor.frame(1280_f32, 820_f32)
          mode.mode_state["scene_zones"].as_bool.should be_true
          view = editor.viewport.scene_view.not_nil!
          overlay = mode.context.contributions.overlays.find!(&.id.==("sound.zones"))
          render = -> do
            canvas = Garnet::Graphics::Recorder.new
            overlay.draw.call(E::OverlayContext.new(canvas, view.projection, view.instance, nil))
            canvas.finish.size
          end
          render.call.should be > 0
          doc.apply_json([JSON.parse(%({"op":"remove_acoustics"}))])
          render.call.should eq(0)
          doc.undo.should be_true
          render.call.should be > 0
          editor.run_command("sound.toggle_zones")
          mode.mode_state["scene_zones"].as_bool.should be_false
          render.call.should eq(0)
          file.dirty?.should be_false
        ensure
          game.try(&.close)
          router.try(&.close)
        end
      end

      it "scrubs a distance profile and matches saved game playback through live edits and undo" do
        SoundSpec.project do |editor, session, mode|
          editor.run_command("sound.new_falloff")
          deadline = Time.instant + 8.seconds
          while session.refreshing? && Time.instant < deadline
            session.poll
            sleep 10.milliseconds
          end
          editor.frame(1280_f32, 820_f32)
          file = session.document("falloff.falloff")
          doc = file.document
          doc.apply_json([JSON.parse(%({"op":"set_inner","value":0.5}))])
          mode.audition(output: false)
          voice = mode.monitor.tracks.first.voice
          router = Garnet::UI::Router.new
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-distance:Smooth")).entity).should be_true
          frame = editor.frame(1280_f32, 820_f32)
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-distance")).bounds
          router.move(bounds.x + bounds.width / 2, bounds.y + 50)
          router.down
          router.move(bounds.x + bounds.width * 0.75_f32, bounds.y + 50)
          router.up
          editor.frame(1280_f32, 820_f32)
          mode.monitor.tracks.first.voice.should eq(voice)
          mode.mode_state["audition"]["spatial"]["gain"].as_f.should be_close(0.5, 0.001)
          mode.save
          profile = A::Falloff.from_json(File.read(file.path))
          A::Falloff.from_json(mode.attachment_sources.last.capture.text).should eq(profile)
          game = A::Mixer.new
          spatial = A::SpatialMixer.new(game)
          spatial.listeners = [A::Listener.new(A::Position.new(0, 0, 0), A::Position.new(1, 0, 0))]
          point = A::Position.new(0, mode.monitor.y, 0)
          path = File.join(File.dirname(file.path), "tap.wav")
          source = game.play_stream(path)
          spatial.place(source, position: point, falloff: profile)
          studio = Slice(Float32).new(128)
          expected = Slice(Float32).new(128)
          mode.monitor.mixer.render(studio)
          game.render(expected)
          studio[0].should be_close(0.1, 0.001)
          studio.should eq(expected)
          editor.run_command("workspace.undo")
          editor.frame(1280_f32, 820_f32)
          mode.monitor.mixer.render(studio)
          studio[0].should be_close(0.05, 0.001)
          mode.open_asset("tap")
          editor.frame(1280_f32, 820_f32)
          mode.monitor.falloff.should eq(A::Falloff.new)
        ensure
          game.try(&.close)
          router.try(&.close)
        end
      end

      it "validates distance edits atomically and describes them for agents" do
        type = E::SoundDocumentType.new("falloff")
        registry = D::Registry.new
        type.operations_schema(registry).to_json.should contain("exclusiveMaximum")
        doc = type.create_blank(registry)
        before = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(%([{"op":"set_inner","value":0.4},{"op":"set_curve","value":{"early":2,"late":0}}])).as_a)
        end
        doc.to_json.should eq(before)
      end

      it "creates all sound document kinds through the palette and reopens them by their project IDs" do
        SoundSpec.project do |editor, session, mode|
          %w[mixer sfxbank soundpatch falloff music].each do |kind|
            editor.run_command("sound.new_#{kind}")
            deadline = Time.instant + 8.seconds
            while session.refreshing? && Time.instant < deadline
              session.poll
              sleep 10.milliseconds
            end
            session.refreshing?.should be_false
            editor.frame(1024_f32, 700_f32)
            id = "#{kind}.#{kind}"
            mode.reference.should eq(id)
            session.document(id).kind.should eq(kind)
          end
          mode.audition(output: false)
          mode.monitor.tracks.first.name.should eq("Main")
          mode.open_asset("tap").should be_true
          editor.frame(1024_f32, 700_f32)
          editor.mode_snapshot["selection"]["target"].as_s.should eq("garnet://sound/tap")
        end
      end
    end

    describe E::SoundMode do
      it "branches the snapshot library without sharing saved values or changing the live mix" do
        kind = E::SoundDocumentType.new("mixer")
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"capture_snapshot","name":"Quiet","scope":"music"},
           {"op":"set_snapshot_curve","name":"Quiet","control":{"kind":"gain","bus":"music"},"curve":{"early":0,"late":1}},
           {"op":"set_gain","bus":"music","gain":0.25}]
          JSON
        before = doc.to_json
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"duplicate_snapshot","name":"Quiet","to":"  Alternate "},
           {"op":"set_snapshot_value","name":"Alternate","control":{"kind":"gain","bus":"music"},"value":0.5}]
          JSON
        config = A::MixerConfig.from_json(doc.to_json)
        config.buses.first.gain.should eq(0.25)
        config.snapshots["Alternate"].name.should eq("Alternate")
        config.snapshots["Alternate"].bus_gains.should eq({"music" => 0.5})
        config.snapshots["Alternate"].curves.should eq(config.snapshots["Quiet"].curves)
        doc.tree["snapshots"]["Quiet"].should eq(JSON.parse(before)["snapshots"]["Quiet"])
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.redo.should be_true
        schema = kind.operations_schema(D::Registry.new).to_json
        %w[duplicate_snapshot rename_snapshot replacement].each { |key| schema.should contain(key) }
      end

      it "guards snapshot library edits and rewrites only mixer references atomically" do
        doc = E::SoundDocumentType.new("mixer").create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"capture_snapshot","name":"music","scope":"music"},
           {"op":"capture_snapshot","name":"Wet"},{"op":"capture_snapshot","name":"Other"},
           {"op":"set_parameter","name":"music","from":"music","to":"Wet"},
           {"op":"set_parameter","name":"exit","from":"Wet","to":"music"},
           {"op":"set_acoustics","value":{"outside":"music","zones":{
             "music":{"snapshot":"music","center":[0,0,0],"radius":4},
             "Room":{"snapshot":"Wet","center":[10,0,0],"radius":4}}}}]
          JSON
        before = doc.to_json
        doc.apply_json([JSON.parse(%({"op":"rename_snapshot","name":"music","to":"Dry"}))])
        tree = doc.tree
        tree["snapshots"].as_h.keys.should eq(%w[Dry Wet Other])
        tree["snapshots"]["Dry"]["name"].should eq("Dry")
        tree["snapshots"]["Dry"]["scope"].should eq("music")
        tree["parameters"]["music"]["from"].should eq("Dry")
        tree["parameters"]["exit"]["to"].should eq("Dry")
        tree["acoustics"]["outside"].should eq("Dry")
        tree["acoustics"]["zones"]["music"]["snapshot"].should eq("Dry")
        tree["acoustics"]["zones"]["Room"]["snapshot"].should eq("Wet")
        JSON.parse(<<-JSON).as_a.each do |bad|
          [{"op":"rename_snapshot","name":"Dry","to":" Wet "},{"op":"duplicate_snapshot","name":"Dry","to":"Dry"},
           {"op":"rename_snapshot","name":"Gone","to":"x"},{"op":"duplicate_snapshot","name":"Dry","to":"  "},
           {"op":"remove_snapshot","name":"Dry","replacement":"Wet"},{"op":"remove_snapshot","name":"Dry","replacement":"Dry"},
           {"op":"remove_snapshot","name":"Other","replacement":"Gone"}]
          JSON
          expect_raises(D::Error) { doc.apply_json([JSON.parse(%({"op":"set_gain","bus":"music","gain":0})), bad]) }
          doc.tree.should eq(tree)
        end
        doc.apply_json([JSON.parse(%({"op":"remove_snapshot","name":"Dry","replacement":"Other"}))])
        doc.tree["snapshots"]["Dry"]?.should be_nil
        doc.tree["parameters"]["exit"]["to"].should eq("Other")
        doc.tree["acoustics"]["outside"].should eq("Other")
        doc.undo.should be_true
        doc.tree.should eq(tree)
        doc.undo.should be_true
        doc.to_json.should eq(before)
      end

      it "reviews snapshot library uses before redirecting them from the Sound panel" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry"},{"op":"capture_snapshot","name":"Wet"},
             {"op":"set_parameter","name":"rain","from":"Dry","to":"Wet"},
             {"op":"set_acoustics","value":{"outside":"Dry","zones":{}}}]
            JSON
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1440_f32, 1750_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            router.activate(present.call.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
            present.call
          end
          click.call("uses:Dry")
          state = -> { mode.mode_state["audition"]["snapshot_editor"] }
          state.call["uses"].as_a.map(&.as_a.map(&.as_s)).should eq([%w[parameters rain from], %w[acoustics outside]])
          present.call.accessibility.any?(&.test_id.==("sound-delete-snapshot:Dry")).should be_false
          editor.run_command("sound.duplicate_snapshot").should be_true
          present.call
          state.call["name"].should eq("Dry copy")
          state.call["uses"].as_a.should be_empty
          click.call("curves:Dry")
          field = present.call.accessibility.find!(&.test_id.==("sound-input:Snapshot name"))
          router.focus_entity(field.entity).should be_true
          router.text_input("Clear").should be_true
          click.call("snapshot-rename")
          state.call["name"].should eq("Clear")
          present.call.accessibility.any?(&.test_id.==("sound-snapshot-replace:Wet")).should be_false
          before = doc.to_json
          click.call("snapshot-replace:Dry copy")
          click.call("snapshot-cancel-replace")
          doc.to_json.should eq(before)
          click.call("snapshot-replace:Dry copy")
          doc.apply_json([JSON.parse(%({"op":"set_gain","bus":"sfx","gain":0.75}))])
          present.call.accessibility.any?(&.test_id.==("sound-snapshot-confirm-replace")).should be_false
          click.call("snapshot-replace:Dry copy")
          doc.tree["parameters"]["rain"]["from"].should eq("Clear")
          click.call("snapshot-confirm-replace")
          mode.save
          config = A::MixerConfig.from_json(File.read(file.path))
          config.snapshots.has_key?("Clear").should be_false
          config.parameters["rain"].from.should eq("Dry copy")
          config.acoustics.not_nil!.outside.should eq("Dry copy")
          doc.undo.should be_true
          doc.tree["parameters"]["rain"]["from"].should eq("Clear")
        end
      end

      it "edits snapshot values and compares one control without recalling the mix" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"music","gain":0.25},{"op":"set_gain","bus":"sfx","gain":0.125},
             {"op":"capture_snapshot","name":"Dive"},{"op":"set_gain","bus":"music","gain":1},
             {"op":"set_gain","bus":"sfx","gain":0.75}]
            JSON
          before = doc.to_json
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1440_f32, 1650_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            router.activate(present.call.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
            present.call
          end
          present.call
          editor.run_command("sound.next_snapshot").should be_true
          click.call("curve-bus:music")
          state = -> { mode.mode_state["audition"]["snapshot_editor"] }
          state.call["name"].should eq("Dive")
          state.call["control"]["bus"].should eq("music")
          state.call["base"].as_f.should eq(1)
          state.call["saved"].as_f.should eq(0.25)
          gain = ->(name : String) { mode.monitor.mixer.gain(mode.monitor.buses[name]) }
          click.call("snapshot-hear-saved")
          gain.call("music").should eq(0.25)
          gain.call("sfx").should eq(0.75)
          click.call("snapshot-hear-base")
          gain.call("music").should eq(1)
          doc.to_json.should eq(before)
          drag = -> do
            bounds = present.call.accessibility.find!(&.test_id.==("sound-slider:snapshot-value")).bounds
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width / 4, y)
            router.down
            router.move(bounds.x + bounds.width / 2, y)
          end
          drag.call
          gain.call("music").should be_close(0.5, 0.01)
          router.escape.should be_true
          gain.call("music").should eq(1)
          doc.to_json.should eq(before)
          drag.call
          router.up
          present.call
          state.call["saved"].as_f.should be_close(0.5, 0.01)
          mode.monitor.config.buses.first.gain.should eq(1)
          doc.undo.should be_true
          doc.to_json.should eq(before)
          click.call("snapshot-exclude")
          state.call["saved"].raw.should be_nil
          click.call("snapshot-include")
          state.call["saved"].as_f.should eq(1)
          field = present.call.accessibility.find!(&.test_id.==("sound-input:Snapshot value"))
          field.bounds.width.should be >= 60
          router.focus_entity(field.entity).should be_true
          router.text_input("0.333").should be_true
          click.call("snapshot-set")
          mode.save
          config = A::MixerConfig.from_json(File.read(file.path))
          config.snapshots["Dive"].bus_gains["music"].should be_close(0.333, 1e-6)
          config.snapshots["Dive"].bus_gains["sfx"].should eq(0.125)
          config.buses.first.gain.should eq(1)
          click.call("curves:Dive")
          state.call.raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "preserves sparse snapshot values through update and drops only excluded curves" do
        kind = E::SoundDocumentType.new("mixer")
        kind.operations_schema(D::Registry.new).to_json.should contain("set_snapshot_value")
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_send","bus":"music","target":"sfx","gain":0.25},
           {"op":"add_effect","bus":"music","effect":{"type":"reverb"}},
           {"op":"capture_snapshot","name":"Solo","scope":"dialogue"}]
          JSON
        before = doc.to_json
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_snapshot_value","name":"Solo","control":{"kind":"gain","bus":"dialogue"},"value":null},
           {"op":"set_snapshot_value","name":"Solo","control":{"kind":"send","bus":"music","target":"sfx"},"value":0.5},
           {"op":"set_snapshot_value","name":"Solo","control":{"kind":"insert","bus":"music","index":0,"type":"reverb","param":"mix"},"value":0.75},
           {"op":"set_snapshot_curve","name":"Solo","control":{"kind":"send","bus":"music","target":"sfx"},"curve":{"early":0,"late":1}},
           {"op":"set_snapshot_curve","name":"Solo","control":{"kind":"insert","bus":"music","index":0,"type":"reverb","param":"mix"},"curve":{"early":1,"late":1}},
           {"op":"set_snapshot_value","name":"Solo","control":{"kind":"send","bus":"music","target":"sfx"},"value":0.125}]
          JSON
        doc.tree["snapshots"]["Solo"]["scope"]?.should be_nil
        saved = -> { A::MixerConfig.from_json(doc.to_json).snapshots["Solo"] }
        saved.call.bus_gains.should be_empty
        saved.call.sends.values.should eq([0.125])
        saved.call.inserts.values.should eq([0.75])
        saved.call.curves.size.should eq(2)
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.redo.should be_true
        doc.apply_json(JSON.parse(%([{"op":"capture_snapshot","name":"Solo"}])).as_a)
        saved.call.bus_gains.should be_empty
        saved.call.sends.values.should eq([0.25])
        saved.call.inserts.values.should eq([0.25])
        saved.call.curves.size.should eq(2)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_snapshot_value","name":"Solo","control":{"kind":"send","bus":"music","target":"sfx"},"value":null}]
          JSON
        saved.call.sends.should be_empty
        saved.call.curves.keys.should eq([A::InsertTarget.new("music", 0, "reverb", "mix")])
        changed = doc.to_json
        invalid = JSON.parse(<<-JSON).as_a
          [{"kind":"gain","bus":"missing"},{"kind":"send","bus":"music","target":"ambience"},
           {"kind":"insert","bus":"music","index":0,"type":"delay","param":"mix"},
           {"kind":"insert","bus":"music","index":0,"type":"reverb","param":"bogus"}]
          JSON
        invalid.each do |control|
          expect_raises(D::Error) do
            doc.apply_json([JSON.parse({op: "set_snapshot_value", name: "Solo", control: control, value: 0.5}.to_json)])
          end
        end
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(%([{"op":"set_gain","bus":"music","gain":0},{"op":"set_snapshot_value","name":"Solo","control":{"kind":"gain","bus":"music"},"value":2}])).as_a)
        end
        doc.to_json.should eq(changed)
      end

      it "plays edited snapshot values identically in Sound and a game loaded from disk" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"sfx","gain":0},
             {"op":"set_send","bus":"sfx","target":"music","pre_fader":true,"gain":0.2},
             {"op":"add_effect","bus":"sfx","effect":{"type":"volume","params":{"smoothing_seconds":0}}},
             {"op":"capture_snapshot","name":"Wet","scope":"sfx"},
             {"op":"set_snapshot_value","name":"Wet","control":{"kind":"send","bus":"sfx","target":"music"},"value":0.75},
             {"op":"set_snapshot_value","name":"Wet","control":{"kind":"insert","bus":"sfx","index":0,"type":"volume","param":"gain"},"value":0.5}]
            JSON
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1440_f32, 1650_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          click.call("curves:Wet")
          click.call("curve-control:Send → music")
          click.call("snapshot-hear-saved")
          monitor = mode.monitor
          monitor.mixer.sends(monitor.buses["sfx"]).first.gain.should eq(0.75)
          click.call("curve-control:1 · volume / gain")
          click.call("snapshot-hear-saved")
          monitor.mixer.effects(monitor.buses["sfx"]).first.control_value("gain").should eq(0.5)
          editor.run_command("sound.reset_mix").should be_true
          mode.save
          runtime = A::MixerConfig.from_json(File.read(file.path))
          output = A::Output.new(mixer_config: runtime)
          player = A::Headless.new(output)
          tone = A::Sound.new(Slice(Float32).new(4096, 0.5_f32))
          monitor.play_clip(tone, "test", "sfx")
          output.play(tone)
          tween = A::Tween.linear(0.01)
          monitor.preview_mix(monitor.config.snapshots["Wet"], tween)
          output.apply_snapshot(runtime.snapshots["Wet"], tween)
          [17, 130, 221, 512].each do |frames|
            block = Slice(Float32).new(2 * frames, 0_f32)
            monitor.mixer.render(block)
            block.should eq(player.render(frames))
            block.last.should be_close(0.1875, 1e-6) if frames == 512
          end
        ensure
          player.try(&.engine.mixer.close)
          router.try(&.close)
        end
      end

      it "edits a captured fader with a preset and one undoable handle drag" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(%([{"op":"capture_snapshot","name":"Dive"}])).as_a)
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1440_f32, 1500_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1440_f32, 1500_f32)
          end
          click.call("curves:Dive")
          click.call("curve-bus:music")
          frame = click.call("curve-preset:Late")
          original = doc.to_json
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-control-curve")).bounds
          x = bounds.x + bounds.width / 3
          router.move(x, bounds.y + bounds.height - 6)
          router.down
          router.move(x, bounds.y + 75)
          router.move(x, bounds.y + 50)
          doc.to_json.should eq(original)
          router.up
          editor.frame(1440_f32, 1500_f32)
          mode.save
          saved = A::MixerConfig.from_json(File.read(file.path))
          saved.snapshots["Dive"].curves["music"].early.should be_close(0.5, 0.01)
          doc.undo.should be_true
          doc.to_json.should eq(original)
          doc.redo.should be_true
          click.call("curve-inherit")
          A::MixerConfig.from_json(doc.tree).snapshots["Dive"].curves.should be_empty
        ensure
          router.try(&.close)
        end
      end

      it "previews a weighted mix through MCP and saves the target from Automation without mute or solo" do
        SoundSpec.project do |editor, session, mode|
          file = session.document("mix")
          doc = file.document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"sfx","gain":0.2},
             {"op":"set_send","bus":"sfx","target":"music","pre_fader":true,"gain":0.2},
             {"op":"add_effect","bus":"sfx","effect":{"type":"volume"}},
             {"op":"capture_snapshot","name":"A","scope":"sfx"},
             {"op":"set_send","bus":"sfx","target":"music","pre_fader":true,"gain":0.8},
             {"op":"set_gain","bus":"sfx","gain":1},
             {"op":"set_effect","bus":"sfx","index":0,"effect":{"type":"volume","params":{"gain":0.4}}},
             {"op":"capture_snapshot","name":"B","scope":"sfx"},
             {"op":"set_snapshot_curve","name":"B","control":{"kind":"send","bus":"sfx","target":"music"},"curve":{"early":0,"late":0}},
             {"op":"set_snapshot_curve","name":"B","control":{"kind":"insert","bus":"sfx","index":0,"type":"volume","param":"gain"},"curve":{"early":1,"late":1}}]
            JSON
          editor.frame(1440_f32, 1200_f32)
          original = doc.to_json
          monitor = mode.monitor
          tone = A::Sound.new(Slice(Float32).new(8192, 0.25_f32))
          monitor.play_clip(tone, "test", "sfx")
          weights = {"A" => 0.25, "B" => 0.75}
          output = A::Output.new(mixer_config: monitor.config)
          player = A::Headless.new(output)
          output.play(tone)
          output.blend_snapshots(weights, A::Tween.linear(0.05))
          tool = editor.mcp_tools.find!(&.name.==("preview_sound_blend"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          tool.run.call(JSON.parse({document: "mix", weights: weights}.to_json).as_h, deliver)
          draft = -> { mode.mode_state["audition"]["blend"] }
          replies.last.structured.should eq(draft.call)
          draft.call["shares"]["A"].as_f.should eq(0.25)
          [17, 130, 221].each do |frames|
            block = Slice(Float32).new(2 * frames, 0_f32)
            monitor.mixer.render(block)
            block.should eq(player.render(frames))
          end
          monitor.mute("sfx")
          monitor.isolate("music")
          doc.to_json.should eq(original)
          router = Garnet::UI::Router.new
          frame = editor.frame(1440_f32, 1200_f32)
          router.present(frame)
          find = ->(id : String) { frame.accessibility.find!(&.test_id.==("sound-#{id}")).entity }
          router.focus_entity(find.call("input:Blend name")).should be_true
          router.text_input("Twilight").should be_true
          router.activate(find.call("save-blend")).should be_true
          editor.frame(1440_f32, 1200_f32)
          draft.call.raw.should be_nil
          mode.monitor.should be(monitor)
          monitor.tracks.size.should eq(1)
          mode.save
          saved = A::MixerConfig.from_json(File.read(file.path))
          snap = saved.snapshots["Twilight"]
          snap.should eq(saved.blend(weights).copy_with(name: "Twilight"))
          snap.bus_gains["sfx"].should be_close(0.8, 1e-6)
          snap.curves.size.should eq(2)
          doc.undo.should be_true
          doc.to_json.should eq(original)
          doc.redo.should be_true
        ensure
          router.try(&.close)
          player.try(&.engine.mixer.close)
        end
      end

      it "auditions relative weights by dragging the mixer sliders and resets at zero" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry","scope":"music"},
             {"op":"set_gain","bus":"music","gain":0},
             {"op":"capture_snapshot","name":"Low","scope":"music"}]
            JSON
          before = doc.to_json
          editor.frame(1440_f32, 1200_f32)
          editor.run_command("sound.mix_automation").should be_true
          router = Garnet::UI::Router.new
          drag = ->(name : String, fraction : Float32) do
            frame = editor.frame(1440_f32, 1200_f32)
            router.present(frame)
            bounds = frame.accessibility.find!(&.test_id.==("sound-slider:weight:#{name}")).bounds
            bounds.width.should be > 42
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width / 2, y)
            router.down
            router.move(bounds.x + bounds.width * fraction, y)
            router.up
            mode.mode_state["audition"]["blend"]
          end
          drag.call("Dry", 1_f32)["shares"]["Dry"].as_f.should eq(1.0)
          blend = drag.call("Low", 1_f32)
          blend["shares"]["Dry"].as_f.should eq(0.5)
          blend["target"]["bus_gains"]["music"].as_f.should eq(0.5)
          drag.call("Low", 0_f32)["shares"]["Low"].as_f.should eq(0.0)
          drag.call("Dry", 0_f32).raw.should be_nil
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should eq(0)
          doc.to_json.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "rejects stale blend requests and preserves the last valid weights until reset" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(%([{"op":"capture_snapshot","name":"A"},{"op":"capture_snapshot","name":"B"}])).as_a)
          editor.frame(1280_f32, 960_f32)
          editor.run_command("sound.mix_automation").should be_true
          editor.run_command("sound.preview_blend").should be_false
          mode.preview_sound_blend("mix", {"A" => 0.25, "B" => 0.5})
          state = -> { mode.mode_state["audition"]["blend"] }
          draft = state.call
          draft["shares"]["B"].as_f.should be_close(2.0 / 3, 1e-6)
          expect_raises(ArgumentError) { mode.preview_sound_blend("other", {"A" => 1.0}) }
          expect_raises(ArgumentError) { mode.preview_sound_blend("mix", {"A" => 0.0}) }
          expect_raises(ArgumentError) { mode.preview_sound_blend("mix", {"missing" => 1.0}) }
          expect_raises(ArgumentError) { mode.preview_sound_blend("mix", {"A" => 1.1}) }
          state.call.should eq(draft)
          editor.run_command("sound.preview_blend").should be_true
          editor.run_command("sound.reset_mix").should be_true
          state.call.raw.should be_nil
          doc.apply_json(JSON.parse(%([{"op":"remove_snapshot","name":"B"}])).as_a)
          expect_raises(ArgumentError) { mode.preview_sound_blend("mix", {"B" => 1.0}) }
        end
      end

      it "applies linked trim to authored faders and optionally to captured gains without clipping" do
        kind = E::SoundDocumentType.new("mixer")
        doc = kind.create_blank(D::Registry.new)
        kind.operations_schema(D::Registry.new).to_json.should contain("trim_buses")
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"capture_snapshot","name":"Full","scope":"music"},
           {"op":"set_gain","bus":"master","gain":0.5},{"op":"set_gain","bus":"music","gain":0.25},
           {"op":"set_gain","bus":"sfx","gain":0},{"op":"set_send","bus":"music","target":"dialogue","gain":0.5},
           {"op":"capture_snapshot","name":"Night"}]
          JSON
        before = doc.to_json
        op = ->(db : Float64, snapshots : Bool) do
          JSON.parse({op: "trim_buses", buses: %w[master music sfx], db: db, snapshots: snapshots}.to_json)
        end
        doc.apply_json([op.call(0.0, true)]).should be_empty
        expect_raises(D::Error) { doc.apply_json([op.call(1.0, true)]) }
        expect_raises(D::Error) { doc.apply_json([op.call(6.1, false)]) }
        expect_raises(D::Error) { doc.apply_json([op.call(-97.0, false)]) }
        [Array(String).new, %w[music music], %w[music absent]].each do |buses|
          expect_raises(D::Error) { doc.apply_json([JSON.parse({op: "trim_buses", buses: buses, db: -3}.to_json)]) }
        end
        doc.to_json.should eq(before)
        doc.apply_json([op.call(6.0, false)])
        mix = A::MixerConfig.from_json(doc.to_json)
        mix.master_gain.should be_close(0.997631, 0.00001)
        mix.buses.first.gain.should eq(mix.master_gain / 2)
        mix.snapshots["Night"].bus_gains["music"].should eq(0.25)
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.apply_json([op.call(-6.0, true)])
        mix = A::MixerConfig.from_json(doc.to_json)
        mix.master_gain.should be_close(0.250594, 0.00001)
        mix.buses.first.gain.should eq(mix.master_gain / 2)
        mix.buses[1].gain.should eq(0)
        mix.snapshots["Full"].bus_gains.keys.should eq(["music"])
        mix.snapshots["Full"].bus_gains["music"].should be_close(0.501187, 0.00001)
        mix.snapshots["Night"].bus_gains["music"].should eq(mix.buses.first.gain)
        mix.snapshots["Night"].bus_gains["dialogue"].should eq(1)
        mix.snapshots["Night"].sends.values.should eq([0.5])
        doc.undo.should be_true
        doc.to_json.should eq(before)
      end

      it "auditions linked trim through the mixer and cancels or commits a single drag" do
        SoundSpec.project(second_mixer: true) do |editor, session, mode|
          mode.open_asset("mix").should be_true
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"music","gain":0.25},{"op":"capture_snapshot","name":"Low","scope":"music"},
             {"op":"set_gain","bus":"music","gain":0.5}]
            JSON
          before = doc.to_json
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1440_f32, 1200_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            router.activate(present.call.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          click.call("bus:music")
          editor.run_command("sound.toggle_trim_bus").should be_true
          click.call("trim:sfx")
          trim = -> { mode.mode_state["audition"]["trim"] }
          trim.call["buses"].should eq(%w[music sfx])
          trim.call["max_db"].as_f.should eq(0)
          gain = ->(name : String) { mode.monitor.mixer.gain(mode.monitor.buses[name]) }
          drag = -> do
            bounds = present.call.accessibility.find!(&.test_id.==("sound-slider:trim")).bounds
            y = bounds.y + bounds.height / 2
            router.move(bounds.x + bounds.width - 1, y)
            router.down
            router.move(bounds.x + bounds.width / 2, y)
          end
          mode.monitor.preview_mix(mode.monitor.config.snapshots["Low"], A::Tween.instant)
          drag.call
          gain.call("sfx").should be_close(0.501187, 0.005)
          gain.call("music").should eq(gain.call("sfx") / 2)
          doc.to_json.should eq(before)
          router.escape.should be_true
          gain.call("music").should eq(0.25)
          gain.call("sfx").should eq(1)
          click.call("mute:sfx")
          click.call("trim-snapshots")
          trim.call["snapshots"].as_bool.should be_true
          drag.call
          gain.call("sfx").should eq(0)
          router.up
          present.call
          mix = A::MixerConfig.from_json(doc.tree)
          mix.buses[1].gain.should be_close(0.501187, 0.005)
          mix.snapshots["Low"].bus_gains["music"].should eq(mix.buses.first.gain / 2)
          doc.undo.should be_true
          doc.to_json.should eq(before)
          present.call
          editor.run_command("sound.clear_trim").should be_true
          editor.run_command("sound.clear_trim").should be_false
          click.call("trim:music")
          trim.call["max_db"].as_f.should be_close(6.02, 0.01)
          trim.call["snapshots"].as_bool.should be_false
          compact = editor.frame(1024_f32, 768_f32)
          compact.accessibility.find!(&.test_id.==("sound-input:Trim dB")).bounds.width.should be >= 60
          field = present.call.accessibility.find!(&.test_id.==("sound-input:Trim dB"))
          field.bounds.width.should be >= 60
          router.focus_entity(field.entity).should be_true
          router.text_input("3.25").should be_true
          click.call("apply-trim")
          present.call
          gain.call("music").should be_close(0.726892, 0.00001)
          mode.open_asset("second").should be_true
          present.call
          trim.call.raw.should be_nil
        ensure
          router.try(&.close)
        end
      end

      it "restores snapshot audition when linked trim returns to zero inside the slider range" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Loud","scope":"music"},
             {"op":"set_gain","bus":"music","gain":0.5}]
            JSON
          before = doc.to_json
          router = Garnet::UI::Router.new
          frame = editor.frame(1440_f32, 1100_f32)
          router.present(frame)
          router.activate(frame.accessibility.find!(&.test_id.==("sound-trim:music")).entity).should be_true
          frame = editor.frame(1440_f32, 1100_f32)
          router.present(frame)
          mode.monitor.preview_mix(mode.monitor.config.snapshots["Loud"], A::Tween.instant)
          bounds = frame.accessibility.find!(&.test_id.==("sound-slider:trim")).bounds
          y = bounds.y + bounds.height / 2
          router.move(bounds.x + 1, y)
          router.down
          router.move(bounds.x + bounds.width / 2, y)
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should be < 0.5
          # Range is −12 to +6 dB. The 0.1 dB step is inexact in Float32.
          router.move(bounds.x + bounds.width * 2 / 3, y)
          router.up
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should eq(1)
          doc.to_json.should eq(before)
        ensure
          router.try(&.close)
        end
      end

      it "offers safe bus outputs across creation order in Sound and agent state" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix").should be_true
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_bus","name":"World"},{"op":"add_bus","name":"Bed","parent":"World"},
             {"op":"set_send","bus":"sfx","target":"music","gain":0.2},
             {"op":"set_duck","bus":"sfx","source":"dialogue"}]
            JSON
          mode.choose_item("music")
          router = Garnet::UI::Router.new
          frame = editor.frame(1440_f32, 1100_f32)
          router.present(frame)
          ids = frame.accessibility.map(&.test_id)
          ids.should contain("sound-parent:Bed")
          ids.should_not contain("sound-parent:dialogue")
          ids.should_not contain("sound-parent:sfx")
          ids.should_not contain("sound-send:dialogue")
          ids.should_not contain("sound-send:sfx")
          route = mode.mode_state["audition"]["routing"]
          route["outputs"].should eq(%w[master ambience World Bed])
          route["siblings"].should eq(%w[sfx ambience dialogue World])
          before = doc.to_json
          router.activate(frame.accessibility.find!(&.test_id.==("sound-parent:Bed")).entity).should be_true
          config = A::MixerConfig.from_json(doc.tree)
          config.buses.map(&.name).should eq(%w[World Bed music sfx ambience dialogue])
          config.buses[2].parent.should eq("Bed")
          changed = doc.to_json
          [{"World", "music"}, {"Bed", "music"}, {"music", "sfx"}, {"music", "dialogue"}, {"music", "music"}, {"music", "missing"}].each do |key, target|
            expect_raises(D::Error) { doc.apply_json([JSON.parse({op: "set_parent", bus: key, parent: target}.to_json)]) }
            doc.to_json.should eq(changed)
          end
          doc.undo.should be_true
          doc.to_json.should eq(before)
          doc.redo.should be_true
          doc.to_json.should eq(changed)
          # Reverse a parent relationship atomically. The first edit alone would cycle.
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_parent","bus":"Bed","parent":"music"},
             {"op":"set_parent","bus":"music","parent":"World"}]
            JSON
          mode.save
          saved = A::MixerConfig.from_json(File.read(session.document("mix").path))
          saved.buses.first(3).map(&.name).should eq(%w[World music Bed])
          saved.buses.first(3).map(&.parent).should eq(%w[master World music])
        ensure
          router.try(&.close)
        end
      end

      it "groups sibling strips through the palette and inspector in one undoable edit" do
        SoundSpec.project do |editor, session, mode|
          mode.open_asset("mix").should be_true
          doc = session.document("mix").document
          before = doc.to_json
          router = Garnet::UI::Router.new
          present = -> do
            frame = editor.frame(1440_f32, 1100_f32)
            router.present(frame)
            frame
          end
          click = ->(id : String) do
            router.activate(present.call.accessibility.find!(&.test_id.==("sound-#{id}")).entity).should be_true
          end
          click.call("bus:sfx")
          editor.run_command("sound.group_buses").should be_true
          click.call("cancel-group")
          doc.to_json.should eq(before)
          click.call("group-buses")
          router.focus_entity(present.call.accessibility.find!(&.test_id.==("sound-input:Group name")).entity).should be_true
          router.text_input("World").should be_true
          click.call("group-member:ambience")
          click.call("create-group")
          present.call
          mode.mode_state["audition"]["routing"]["bus"].should eq("World")
          mode.monitor.config.buses.select(&.parent.==("World")).map(&.name).should eq(%w[sfx ambience])
          doc.undo.should be_true
          doc.to_json.should eq(before)
          present.call
          editor.run_command("sound.group_buses").should be_false
        ensure
          router.try(&.close)
        end
      end

      it "groups sibling strips without losing the parent, sends or snapshots" do
        kind = E::SoundDocumentType.new("mixer")
        doc = kind.create_blank(D::Registry.new)
        kind.operations_schema(D::Registry.new).to_json.should contain("group_buses")
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_parent","bus":"ambience","parent":"music"},{"op":"set_parent","bus":"sfx","parent":"music"},
           {"op":"set_send","bus":"sfx","target":"dialogue","gain":0.25,"pre_fader":true},
           {"op":"capture_snapshot","name":"Day"}]
          JSON
        before = doc.to_json
        group = ->(name : String, buses : Array(String)) { doc.apply_json([JSON.parse({op: "group_buses", name: name, buses: buses}.to_json)]) }
        [Array(String).new, %w[sfx sfx], %w[missing], %w[master], %w[dialogue sfx]].each do |members|
          expect_raises(D::Error) { group.call("Bed", members) }
        end
        expect_raises(D::Error) { group.call("dialogue", ["sfx"]) }
        doc.to_json.should eq(before)
        group.call("Bed", %w[ambience sfx])
        config = A::MixerConfig.from_json(doc.to_json)
        config.buses.map(&.name).should eq(%w[music Bed sfx ambience dialogue])
        config.buses.map(&.parent).should eq(%w[master music Bed Bed master])
        config.buses[2].sends.first.pre_fader.should be_true
        config.snapshots["Day"].bus_gains["sfx"].should eq(1)
        doc.apply_json(JSON.parse(%([{"op":"set_gain","bus":"Bed","gain":0.5}])).as_a)
        mixer = A::Mixer.new
        buses = A::MixerConfig.from_json(doc.to_json).apply_to(mixer)
        mixer.play(A::Sound.new(Slice(Float32).new(512, 0.5_f32)), buses["sfx"])
        samples = Slice(Float32).new(128)
        mixer.render(samples)
        samples.last.should be_close(0.375, 0.0001)
      ensure
        mixer.try(&.close)
      end

      it "combines solo strips, reveals their routes and clears them from the mixer, palette and MCP" do
        SoundSpec.project(second_mixer: true) do |editor, session, mode|
          mode.open_asset("mix").should be_true
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(%([{"op":"set_send","bus":"sfx","target":"music","gain":0.5}])).as_a)
          before = doc.to_json
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1440_f32, 1100_f32)
            router.present(frame)
            item = frame.accessibility.find!(&.test_id.==("sound-#{id}"))
            router.activate(item.entity).should be_true
          end
          state = -> { mode.mode_state["audition"] }
          click.call("solo:music")
          state.call["solo_paths"]["sfx"].should eq("source")
          state.call["solo_paths"]["master"].should eq("return")
          state.call["solo_paths"]["dialogue"].should eq("excluded")
          click.call("solo:dialogue")
          state.call["solos"].should eq(%w[music dialogue])
          click.call("solo-only:dialogue")
          state.call["solo"].should eq("dialogue")
          click.call("clear-solos")
          state.call["solos"].as_a.should be_empty
          mode.choose_item("music")
          editor.run_command("sound.solo").should be_true
          mode.choose_item("sfx")
          editor.run_command("sound.toggle_solo").should be_true
          state.call["solos"].should eq(%w[music sfx])
          editor.run_command("sound.clear_solos").should be_true
          editor.run_command("sound.clear_solos").should be_false
          tool = editor.mcp_tools.find!(&.name.==("set_sound_solos"))
          replies = [] of E::MCP::Reply
          deliver = ->(result : E::MCP::Reply) { replies << result; nil }
          tool.run.call(JSON.parse({document: "mix", buses: %w[music dialogue]}.to_json).as_h, deliver)
          replies.last.structured.try(&.["solo_paths"]).should eq(state.call["solo_paths"])
          expect_raises(ArgumentError) { mode.set_sound_solos("other", %w[sfx]) }
          expect_raises(ArgumentError) { mode.set_sound_solos("mix", %w[sfx missing]) }
          expect_raises(ArgumentError) { mode.set_sound_solos("mix", %w[sfx sfx]) }
          state.call["solos"].should eq(%w[music dialogue])
          doc.to_json.should eq(before)
          doc.apply_json(JSON.parse(%([{"op":"remove_bus","bus":"dialogue"}])).as_a)
          editor.frame(1440_f32, 1100_f32)
          state.call["solos"].should eq(["music"])
          mode.set_sound_solos("mix", [] of String)
          state.call["solo_paths"]["sfx"].should eq("open")
          mode.set_sound_solos("mix", %w[music])
          mode.open_asset("second").should be_true
          editor.frame(1440_f32, 1100_f32)
          state.call["solos"].as_a.should be_empty
        ensure
          router.try(&.close)
        end
      end

      it "edits the sidechain in the workspace and auditions both sides of a mix without authoring the preview" do
        SoundSpec.project do |editor, session, mode|
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 820_f32)
          end
          click.call("bus:music")
          click.call("duck:dialogue")
          click.call("routing")
          click.call("source:music:duck")
          mode.selected.should eq("dialogue")
          file = session.document("mix")
          file.document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry"},
             {"op":"set_gain","bus":"music","gain":0.2},
             {"op":"capture_snapshot","name":"Low"},
             {"op":"set_parameter","name":"depth","from":"Dry","to":"Low","transition_ms":0}]
            JSON
          click.call("automation")
          click.call("easing:depth:ease_out")
          mode.save
          config = A::MixerConfig.from_json(File.read(file.path))
          config.parameters["depth"].from.should eq("Dry")
          config.parameters["depth"].curve.should eq("ease_out")
          config.buses.first.duck.try(&.source).should eq("dialogue")
          expect_raises(D::Error) { file.document.apply_json(JSON.parse(%([{"op":"remove_snapshot","name":"Low"}])).as_a) }
          expect_raises(D::Error) { file.document.apply_json(JSON.parse(%([{"op":"set_duck","bus":"dialogue","source":"music"}])).as_a) }
          click.call("from:depth")
          mode.choose_item("music")
          mode.audition(output: false)
          mode.choose_item("dialogue")
          mode.layer(output: false)
          mode.monitor.tracks.map(&.bus).should eq(%w[music dialogue])
          mode.monitor.mixer.render(Slice(Float32).new(512, 0_f32))
          mode.mode_state["audition"]["meters"]["music"]["duck_gain"].as_f.should be < 1
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should eq(1_f32)
          mode.monitor.mute("music")
          mode.monitor.preview_parameter("depth", 0.5)
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should eq(0_f32)
          mode.monitor.mute("music")
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should be_close(0.6, 1e-5)
          editor.run_command("sound.reset_mix")
          mode.monitor.mixer.gain(mode.monitor.buses["music"]).should be_close(0.2, 1e-5)
          file.dirty?.should be_false
        ensure
          router.try(&.close)
        end
      end
    end

    describe E::SoundMonitor do
      it "carries mixer delays across passage repeats and keeps playing after ending a recording" do
        monitor = E::SoundMonitor.new
        monitor.mixer.add_effect(monitor.mixer.master, A::DelayEffect.new(0.01, feedback: 0_f32, mix: 1_f32))
        # A pulse at frame 510 echoes 480 frames later, in the second cycle.
        pulse = Slice(Float32).new(1024, 0_f32)
        pulse[1020] = 0.75_f32
        passage = E::SoundTake.new(512, patch_first: 3500_i64)
        passage.append(pulse)
        passage.finish
        monitor.preview_patch_view(passage, true, "master")
        monitor.take = recording = E::SoundTake.new(2048)
        pcm = Slice(Float32).new(2048)
        monitor.mixer.render(pcm[0, 1024])
        monitor.finish_take
        monitor.mixer.render(pcm[1024..])
        pcm[0, 1980].all?(&.zero?).should be_true
        pcm[1980].should eq(0.75_f32)
        recording.frames.should eq(512)
        monitor.patch_playhead.should eq(3500)
        monitor.mixer.stop(monitor.tracks.first.voice)
        monitor.sweep
        monitor.patch_preview.should be_nil
        expect_raises(ArgumentError) { passage.source }
      ensure
        monitor.try(&.close)
        recording.try(&.release)
      end

      it "matches game output sample for sample during overlapping sounds and parameter changes" do
        config = A::MixerConfig.from_json(<<-JSON)
          {"version":1,"buses":[{"name":"music","duck":{"source":"sfx","attack_ms":4,"release_ms":20}},{"name":"sfx"}],
           "snapshots":{"calm":{"name":"calm","bus_gains":{"music":0.25}},
                        "active":{"name":"active","bus_gains":{"music":0.9}}},
           "parameters":{"danger":{"from":"calm","to":"active","transition_ms":12}}}
          JSON
        monitor = E::SoundMonitor.new(config)
        output = A::Output.new(mixer_config: config)
        player = A::Headless.new(output)
        bed = A::Sound.new(Slice(Float32).new(12288, 0.4_f32))
        key = A::Sound.new(Slice(Float32).new(2400, 0.2_f32))
        output.play(bed, :music)
        monitor.play_clip(bed, "bed", "music")
        buffer = Slice(Float32).new(512, 0_f32)
        22.times do |index|
          if index == 2
            output.play(key)
            monitor.layer(key, "key", "sfx")
          end
          if index.in?(0, 4, 10)
            amount = index == 0 ? 0.0 : (index == 4 ? 1.0 : 0.5)
            output.mix_parameter("danger", amount)
            monitor.preview_parameter("danger", amount)
          end
          monitor.mixer.render(buffer)
          (buffer == player.render(256)).should be_true
          monitor.mixer.duck_gain(monitor.buses["music"]).should be < 0.6 if index == 5
        end
        # A 20 ms exponential release still has a tail at the last block.
        # The key starts at block 2, lasts 1200 frames and attacks over 4 ms.
        depth = 1.0 - 10.0**(-12.0 / 20.0)
        reduction = depth * (1.0 - ::Math.exp(-1200.0 / 192.0))
        released_frames = (21 - 2) * 256 - 1200 + 1
        expected = 0.4 * 0.575 * (1.0 - reduction * ::Math.exp(-released_frames / 960.0))
        buffer.first.should be_close(expected, 1e-6)
      ensure
        monitor.try(&.close)
        player.try(&.engine.mixer.close)
      end

      it "runs a sample-timed bank sequence across render blocks, preserving cooldown decisions and stopping cleanly" do
        sound = A::Sound.new(Slice(Float32).new(480, 0.5_f32))
        sounds = {"low" => sound, "high" => sound}
        group = A::SfxGroup.new("tap", [A::VariationEntry.new("low"), A::VariationEntry.new("high")],
          mode: :sequence, cooldown_seconds: 0.075)
        monitor = E::SoundMonitor.new
        monitor.run_pattern(A::SfxBank.new({"tap" => group}), sounds, "tap", settings: A::BankPattern.new(count: 5, interval: 0.05))
        samples = Slice(Float32).new(20000, 0_f32)
        monitor.mixer.render(samples[0, 4800])
        monitor.mixer.render(samples[4800, 122])
        monitor.mixer.render(samples[4922..])
        monitor.events.map(&.frame).should eq([0, 2400, 4800, 7200, 9600])
        monitor.events.map(&.clip).should eq(["low", nil, "high", nil, "low"])
        monitor.events[1].skipped.should eq("Cooldown")
        monitor.skipped.should eq(2)
        monitor.attempts.should eq(5)
        samples[4800].should eq(0)
        samples[9600].should be > 0
        monitor.repeating?.should be_false
        monitor.run_pattern(A::SfxBank.new({"tap" => group}), sounds, "tap", settings: A::BankPattern.new(count: 0, interval: 0.05))
        monitor.repeating?.should be_true
        monitor.stop
        monitor.mixer.render(samples)
        samples.max.should eq(0)
        monitor.repeating?.should be_false
      ensure
        monitor.try(&.close)
      end

      it "repeats after the pitched clip ends, bounds history and supports reproducible random auditions" do
        monitor = E::SoundMonitor.new
        sounds = {"short" => A::Sound.new(Slice(Float32).new(4800, 0.25_f32))}
        entry = A::VariationEntry.new("short", pitch: 2_f32)
        bank = A::SfxBank.new({"tap" => A::SfxGroup.new("tap", [entry], gain_jitter: 0.25_f32, max_voices: 1)})
        monitor.run_pattern(bank, sounds, "tap", settings: A::BankPattern.new(count: 3, interval: 0.05, after_clip: true))
        monitor.mixer.render(Slice(Float32).new(20000, 0_f32))
        monitor.events.map(&.frame).should eq([0, 3600, 7200])
        monitor.events.none?(&.skipped).should be_true
        trials = Array.new(2) do
          start = monitor.mixer.sample_clock
          monitor.run_pattern(bank, sounds, "tap", settings: A::BankPattern.new(count: 48, interval: 0.05, jitter: 0.5, seed: 123_i64))
          monitor.mixer.render(Slice(Float32).new(400000, 0_f32))
          monitor.events.size.should eq(32)
          monitor.events.map { |event| {event.frame - start, event.gain} }
        end
        trials.first.should eq(trials.last)
        trials.first.each_cons_pair { |left, right| (1200..3600).should contain(right[0] - left[0]) }
      ensure
        monitor.try(&.close)
      end

      it "seeks a looping audition, wraps the playhead and clears meters on stop" do
        monitor = E::SoundMonitor.new
        sound = A::Sound.new(Slice(Float32).new(2048) { |i| i < 1024 ? 0_f32 : 0.5_f32 })
        monitor.toggle_loop
        monitor.play_clip(sound, "pulse", "master", 0.75_f32)
        monitor.playhead(sound).should eq(0.75_f32)
        samples = Slice(Float32).new(512, 0_f32)
        monitor.mixer.render(samples)
        samples.max.should be > 0
        monitor.playhead(sound).should eq(0_f32)
        monitor.stop
        monitor.playhead(sound).should be_nil
        monitor.meter("master").peak_left.should eq(0)
      ensure
        monitor.try(&.close)
      end

      it "isolates an effects return without leaking its dry path or voices on master" do
        sound = A::Sound.new(Slice(Float32).new(4096, 0.25_f32))
        monitor = E::SoundMonitor.new(A::MixerConfig.new(buses: [
          A::BusConfig.new("room"), A::BusConfig.new("sfx", sends: [A::SendConfig.new("room", 0.25_f32, true)]),
        ]))
        output = Slice(Float32).new(256)
        monitor.play_clip(sound, "tap", "sfx")
        monitor.layer(sound, "other", "master")
        monitor.isolate("room")
        monitor.mixer.render(output)
        output[0].should eq(0.0625_f32)
        monitor.mute("sfx")
        monitor.mixer.render(output)
        output[0].should eq(0)
        monitor.mute("sfx")
        monitor.isolate("room")
        monitor.mixer.render(output)
        output[0].should eq(0.5625_f32)
      ensure
        monitor.try(&.close)
      end

      it "routes real samples, mutes pre-fader sends, restores gain and pans in listener space" do
        sound = A::Sound.new(Slice(Float32).new(4096, 0.25_f32))
        monitor = E::SoundMonitor.new(A::MixerConfig.new(buses: [
          A::BusConfig.new("room"), A::BusConfig.new("sfx", sends: [A::SendConfig.new("room", 0.25_f32, true)]),
        ]))
        output = Slice(Float32).new(256, 0_f32)
        monitor.play_clip(sound, "tap", "sfx")
        monitor.mixer.render(output)
        monitor.meter("room").peak_left.should be > 0
        monitor.mute("sfx")
        monitor.mixer.render(output)
        monitor.meter("master").peak_left.should eq(0)
        monitor.mute("sfx")
        monitor.place(3_f32, 0_f32)
        monitor.mixer.render(output)
        monitor.meter("master").peak_right.should be > monitor.meter("master").peak_left
        monitor.place(20_f32, 0_f32)
        monitor.mixer.render(output)
        monitor.meter("master").peak_right.should eq(0)
      ensure
        monitor.try(&.close)
      end
    end

    describe E::SoundDocument do
      it "inserts a rack preset between identical effects without retargeting automation" do
        kind = E::SoundDocumentType.new("mixer")
        registry = D::Registry.new
        kind.document_schema(registry)["properties"]["rack_presets"]["type"].as_s.should eq("object")
        kind.operations_schema(registry).to_json.should contain("apply_rack_preset")
        doc = kind.create_blank(registry)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"master","effect":{"type":"reverb","params":{"mix":0.2},"note":"short"}},
           {"op":"add_effect","bus":"master","effect":{"type":"delay","bypassed":true}},
           {"op":"capture_rack_preset","name":"Hall","bus":"master"},
           {"op":"remove_effect","bus":"master","index":0},
           {"op":"add_effect","bus":"music","effect":{"type":"reverb"}},
           {"op":"add_effect","bus":"music","effect":{"type":"reverb","params":{"mix":0.8}}},
           {"op":"capture_snapshot","name":"Night","scope":"music"},
           {"op":"set_snapshot_curve","name":"Night","control":{"kind":"insert","bus":"music","index":1,"type":"reverb","param":"mix"},"curve":{"early":0,"late":1}}]
          JSON
        before = doc.to_json
        doc.apply_json(JSON.parse(%([{"op":"apply_rack_preset","name":"Hall","bus":"music","index":1}])).as_a)
        effects = doc.tree["buses"][0]["effects"].as_a
        effects.map(&.["type"].as_s).should eq(%w[reverb reverb delay reverb])
        effects[1]["note"].as_s.should eq("short")
        effects[2]["bypassed"].as_bool.should be_true
        config = A::MixerConfig.from_json(doc.tree)
        snapshot = config.snapshots["Night"]
        target = A::InsertTarget.new("music", 3, "reverb", "mix")
        snapshot.inserts[target].should eq(0.8)
        snapshot.curves.has_key?(target).should be_true
        snapshot.inserts.keys.map(&.index).uniq.sort.should eq([0, 3])
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.redo.should be_true
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"update_rack_preset","name":"Hall","bus":"master"},
           {"op":"apply_rack_preset","name":"Hall","bus":"sfx"},
           {"op":"remove_rack_preset","name":"Hall"}]
          JSON
        doc.tree["buses"][1]["effects"].as_a.size.should eq(1)
        doc.tree["buses"][0]["effects"].as_a.should eq(effects)
        doc.tree["rack_presets"]?.should be_nil
      end

      it "rejects invalid rack presets and rolls back a whole batch on conflicts" do
        kind = E::SoundDocumentType.new("mixer")
        registry = D::Registry.new
        doc = kind.create_blank(registry)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"music","effect":{"type":"volume"}},
           {"op":"capture_rack_preset","name":"Quiet","bus":"music"}]
          JSON
        before = doc.to_json
        [
          {op: "capture_rack_preset", bus: "music", name: "Quiet"},
          {op: "capture_rack_preset", bus: "master", name: "Empty"},
          {op: "apply_rack_preset", bus: "sfx", name: "Quiet", index: -1},
          {op: "apply_rack_preset", bus: "sfx", name: "Gone"},
          {op: "insert_effects", bus: "music", effects: [{type: "bogus"}]},
        ].each do |invalid|
          expect_raises(D::Error) do
            doc.apply_json([JSON.parse(%({"op":"set_gain","bus":"master","gain":0.5})), JSON.parse(invalid.to_json)])
          end
          doc.to_json.should eq(before)
        end
        expect_raises(D::Error) do
          kind.open(registry, %({"version":1,"rack_presets":{"Bad":[{"type":"missing"}]}}))
        end
      end

      it "retains curves across recapture and rack moves and removes them with their targets" do
        kind = E::SoundDocumentType.new("mixer")
        schema = kind.operations_schema(D::Registry.new)
        op = schema["items"]["oneOf"].as_a.find! { |item| item["properties"]["op"]["const"].as_s == "set_snapshot_curve" }
        op["properties"]["control"]["oneOf"].as_a.size.should eq(3)
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"music","effect":{"type":"reverb"}},
           {"op":"add_effect","bus":"music","effect":{"type":"reverb"}},
           {"op":"set_send","bus":"music","target":"sfx","gain":0.3},
           {"op":"capture_snapshot","name":"Port"},
           {"op":"set_snapshot_curve","name":"Port","control":{"kind":"gain","bus":"music"},"curve":{"early":1,"late":1}},
           {"op":"set_snapshot_curve","name":"Port","control":{"kind":"send","bus":"music","target":"sfx"},"curve":{"early":0,"late":1}},
           {"op":"set_snapshot_curve","name":"Port","control":{"kind":"insert","bus":"music","index":0,"type":"reverb","param":"mix"},"curve":{"early":0.5,"late":1,"influence":0.7}},
           {"op":"move_effect","bus":"music","index":0,"to":1},
           {"op":"capture_snapshot","name":"Port"}]
          JSON
        curves = A::MixerConfig.from_json(doc.tree).snapshots["Port"].curves
        curves.size.should eq(3)
        curves[A::InsertTarget.new("music", 1, "reverb", "mix")].influence.should eq(0.7)
        before = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_snapshot_curve","name":"Port","control":{"kind":"gain","bus":"music"},"curve":null},
             {"op":"set_snapshot_curve","name":"Port","control":{"kind":"send","bus":"music","target":"dialogue"},"curve":{"early":0,"late":1}}]
            JSON
        end
        doc.to_json.should eq(before)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"remove_send","bus":"music","target":"sfx"},
           {"op":"remove_effect","bus":"music","index":1}]
          JSON
        A::MixerConfig.from_json(doc.tree).snapshots["Port"].curves.keys.should eq(["music"])
        doc.apply_json(JSON.parse(%([{"op":"remove_bus","bus":"music"}])).as_a)
        A::MixerConfig.from_json(doc.tree).snapshots["Port"].curves.should be_empty
      end

      it "creates independent sparse blends and preserves their control selection on update" do
        kind = E::SoundDocumentType.new("mixer")
        schema = kind.operations_schema(D::Registry.new)
        op = schema["items"]["oneOf"].as_a.find! { |item| item["properties"]["op"]["const"].as_s == "capture_blend" }
        op["properties"]["weights"]["minProperties"].as_i.should eq(1)
        doc = kind.create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_gain","bus":"music","gain":0.2},
           {"op":"capture_snapshot","name":"Low","scope":"music"},
           {"op":"set_gain","bus":"music","gain":1},
           {"op":"capture_snapshot","name":"High","scope":"sfx"},
           {"op":"capture_blend","name":"Middle","weights":{"Low":1,"High":3}},
           {"op":"remove_snapshot","name":"Low"},{"op":"remove_snapshot","name":"High"}]
          JSON
        snapshot = -> { A::MixerConfig.from_json(doc.tree).snapshots["Middle"] }
        snapshot.call.bus_gains.should eq({"music" => 0.8_f32, "sfx" => 1_f32})
        before = doc.to_json
        ["{}", %({"Middle":0}), %({"Middle":-1}), %({"Missing":1}), %({"Middle":"1"})].each do |weights|
          expect_raises(D::Error) do
            doc.apply_json(JSON.parse(%([{"op":"set_gain","bus":"music","gain":0},{"op":"capture_blend","name":"New","weights":#{weights}}])).as_a)
          end
          doc.to_json.should eq(before)
        end
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(%([{"op":"capture_blend","name":"Middle","weights":{"Middle":1}}])).as_a)
        end
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"sfx","effect":{"type":"volume"}},
           {"op":"set_gain","bus":"music","gain":0.5},
           {"op":"capture_snapshot","name":"Middle"}]
          JSON
        snapshot.call.bus_gains.should eq({"music" => 0.5_f32, "sfx" => 1_f32})
        snapshot.call.inserts.should be_empty
      end

      it "updates scoped captures without claiming the other strips" do
        doc = E::SoundDocumentType.new("mixer").create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"master","effect":{"type":"reverb"}},
           {"op":"add_effect","bus":"music","effect":{"type":"volume"}},
           {"op":"set_send","bus":"music","target":"master","gain":0.1},
           {"op":"capture_snapshot","name":"Distant","scope":"music"},
           {"op":"set_gain","bus":"music","gain":0.3},
           {"op":"capture_snapshot","name":"Distant"},
           {"op":"set_gain","bus":"master","gain":0.7},
           {"op":"set_gain","bus":"music","gain":1},
           {"op":"recall_snapshot","name":"Distant"}]
          JSON
        config = A::MixerConfig.from_json(doc.tree)
        snap = config.snapshots["Distant"]
        snap.bus_gains.should eq({"music" => 0.3_f32})
        snap.sends.keys.map(&.bus).should eq(["music"])
        snap.inserts.keys.map(&.bus).should eq(["music"])
        config.master_gain.should eq(0.7_f32)
        config.buses.first.gain.should eq(0.3_f32)
        expect_raises(D::Error) { doc.apply_json(JSON.parse(%([{"op":"remove_bus","bus":"music"}])).as_a) }
        expect_raises(D::Error) { doc.apply_json(JSON.parse(%([{"op":"capture_snapshot","name":"Lost","scope":"missing"}])).as_a) }
      end

      it "follows identical inserts across reorder and removal, recalls defaults and undoes the whole mix" do
        doc = E::SoundDocumentType.new("mixer").create_blank(D::Registry.new)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_effect","bus":"master","effect":{"type":"reverb"}},
           {"op":"add_effect","bus":"master","effect":{"type":"reverb","params":{"mix":0.8}}},
           {"op":"set_send","bus":"sfx","target":"music","gain":0.4},
           {"op":"capture_snapshot","name":"Port"},
           {"op":"move_effect","bus":"master","index":1,"to":0},
           {"op":"set_effect","bus":"master","index":1,"effect":{"type":"reverb","params":{"mix":0.1},"bypassed":true}},
           {"op":"set_send","bus":"sfx","target":"music","gain":0.9,"pre_fader":true}]
          JSON
        before = doc.to_json
        doc.apply_json(JSON.parse(%([{"op":"recall_snapshot","name":"Port"}])).as_a)
        config = A::MixerConfig.from_json(doc.tree)
        config.master_effects.map(&.params["mix"].as_f).should eq([0.8, 0.25])
        config.master_effects.last.bypassed.should be_true
        config.buses.find!(&.name.==("sfx")).sends.first.should eq(A::SendConfig.new("music", 0.4_f32, true))
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"remove_effect","bus":"master","index":0},
           {"op":"remove_send","bus":"sfx","target":"music"},
           {"op":"recall_snapshot","name":"Port"}]
          JSON
        config = A::MixerConfig.from_json(doc.tree)
        config.snapshots["Port"].sends.should be_empty
        config.master_effects.first.params["mix"].as_f.should eq(0.25)
        doc.apply_json(JSON.parse(%([{"op":"set_effect","bus":"master","index":0,"effect":{"type":"delay"}}])).as_a)
        A::MixerConfig.from_json(doc.tree).snapshots["Port"].inserts.should be_empty
      end

      it "places from Sound, shows selectable handles and commits or cancels a range drag" do
        SoundSpec.project(spatial: true) do |editor, _, mode|
          editor.run_command("sound.place_loop")
          editor.mode.should eq("scenes")
          editor.viewport.camera_distance.should be > 40
          id = editor.selected_ids.first
          doc = editor.document
          doc.apply(D::Operation.set(id, "garnet.audio_loop3d", "range", JSON::Any.new(2.0)))
          editor.frame(1280_f32, 820_f32)
          view = editor.viewport.scene_view.not_nil!
          view.markers.map(&.first).should contain(id)
          handles = view.handles.select { |handle| handle.gizmo == "sound.range" }
          handles.size.should eq(4)
          gizmo = mode.context.contributions.gizmos.find!(&.id.==("sound.range"))
          c = E::GizmoContext.new(doc, id, doc.preview[id], view.projection)
          start = handles.first.point
          origin = view.projection.project(c.origin).not_nil!
          larger = {2 * start[0] - origin[0], 2 * start[1] - origin[1]}
          clip = doc.preview[id][A::Scene::LoopSource].sound
          [false, true].each do |commit|
            drag = gizmo.drag.call(c, handles.first.id, start).not_nil!
            drag.move(start)
            drag.move(larger)
            doc.preview[id][A::Scene::LoopSource].range.should be_close(4.0, 0.001)
            doc.preview[id][A::Scene::LoopSource].sound.same?(clip).should be_true
            if commit
              drag.commit
              doc.undo.should be_true
            else
              drag.cancel
            end
            doc.preview[id][A::Scene::LoopSource].range.should eq(2)
          end
        end
      end

      it "drops a sound as an undoable 3D loop, then plays the saved scene through its listener" do
        SoundSpec.project(spatial: true) do |editor, session, mode|
          doc = editor.document
          entry = session.database.entry("tap")
          payload = E::AssetDrag.payload(session.database, [entry.guid.to_s])
          id = editor.drop_assets(payload, point: Garnet::Math::Vec3.new(2_f32, 0_f32, 0_f32)).first
          editor.selected_ids.should eq([id])
          doc.preview[id][A::Scene::LoopSource].range.should eq(18)
          doc.undo.should be_true
          doc.preview[id]?.should be_nil
          doc.redo.should be_true
          doc.apply([
            D::Operation.add_component("world", "garnet.audio_listener3d", {} of String => JSON::Any),
            D::Operation.set(id, "garnet.audio_loop3d", "range", JSON::Any.new(4.0)),
          ])
          doc.apply(D::Operation.set(id, "garnet.audio_loop3d", "falloff", JSON::Any.new("room")))
          doc.preview[id][A::Scene::LoopSource].falloff.inner.should eq(0.5)
          session.registry.build_with_assets(doc.to_json, "falloff")[1].should eq(["room"])
          doc.undo.should be_true
          instance, assets = session.registry.build_with_assets(doc.to_json, "sound")
          assets.should eq([entry.reference])
          world = Garnet::World.new
          mixer = A::Mixer.new
          world.add_plugin(A::Scene::Plugin.new(mixer, three_dimensional: true))
          world.adopt(instance.root)
          world.frame(0_f32)
          block = Slice(Float32).new(16)
          mixer.render(block)
          block[0].should be_close(0.006, 0.0001)
          block[1].should be_close(0.05, 0.0001)
          world.destroy(instance[id])
          mixer.voice_count.should eq(0)
        ensure
          world.try &.close
          mixer.try &.close
        end
      end

      it "matches the game mixer for an authored loop and moves a temporary listener without restarting it" do
        SoundSpec.project(spatial: true) do |editor, session, mode|
          doc = editor.document
          payload = E::AssetDrag.payload(session.database, [session.database.entry("tap").guid.to_s])
          id = editor.drop_assets(payload, point: Garnet::Math::Vec3.new(3_f32, 0_f32, 0_f32)).first
          doc.apply([
            D::Operation.add_component("world", "garnet.audio_listener3d", {} of String => JSON::Any),
            D::Operation.set(id, "garnet.audio_loop3d", "range", JSON::Any.new(4.0)),
            D::Operation.set(id, "garnet.audio_loop3d", "gain", JSON::Any.new(0.7)),
            D::Operation.set(id, "garnet.audio_loop3d", "occlusion", JSON::Any.new(0.4)),
            D::Operation.set(id, "garnet.audio_loop3d", "falloff", JSON::Any.new("room")),
          ])
          session.document("mix").document.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"capture_snapshot","name":"Dry"},
             {"op":"set_gain","bus":"ambience","gain":0.4},
             {"op":"capture_snapshot","name":"Indoor"},
             {"op":"set_gain","bus":"ambience","gain":1},
             {"op":"set_acoustics","value":{"outside":"Dry","transition_ms":0,"zones":{
               "Hall":{"snapshot":"Indoor","center":[0,0,0],"radius":2}}}}]
            JSON
          editor.frame(1280_f32, 820_f32)
          original = doc.to_json
          instance, _ = session.registry.build_with_assets(original, "sound")
          world = Garnet::World.new
          config = A::MixerConfig.from_json(session.document("mix").document.tree)
          audio = world.add_plugin(A::Plugin.new(device: false, mixer_config: config))
          world.add_plugin(A::Scene::Plugin.new(three_dimensional: true))
          world.adopt(instance.root)
          world.frame(0.002_f32)
          expected = audio.headless.not_nil!.last
          expected.max.should be > 0

          editor.run_command("sound.scene_loops").should be_true
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.any?(&.test_id.==("sound-scene-stage")).should be_true
          mode.monitor.mixer.voice_count.should eq(0)
          mode.audition(output: false)
          actual = Slice(Float32).new(expected.size)
          mode.monitor.mixer.render(actual)
          actual.should eq(expected)
          mode.mode_state["audition"]["scene"]["weights"]["Indoor"].should eq(1)
          voice = mode.monitor.tracks.first.voice
          attachment = JSON.parse(mode.attachment_sources.last.capture.text)
          attachment["id"].should eq(id)
          attachment["clip"].should eq(session.database.entry("tap").reference)
          router = Garnet::UI::Router.new
          router.present(frame)
          bounds = frame.accessibility.find!(&.test_id.==("sound-scene-stage")).bounds
          router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
          router.down
          router.up
          mode.mode_state["audition"]["scene"]["weights"]["Dry"].should eq(1)
          mode.mode_state["audition"]["scene"]["free_listener"].should eq(true)
          mode.monitor.tracks.first.gain.should eq(0.7_f32)
          editor.run_command("sound.scene_listeners").should be_true
          mode.monitor.tracks.first.voice.should eq(voice)
          mode.monitor.tracks.first.gain.should be < 0.7_f32
          doc.to_json.should eq(original)
          editor.run_command("sound.stop")
          mode.monitor.mixer.voice_count.should eq(0)
        ensure
          world.try(&.close)
        end
      end

      it "only enables Scene Loops for spatial projects and stops when the last source disappears" do
        SoundSpec.project do |editor, _, _|
          editor.frame(1280_f32, 820_f32).accessibility.any?(&.test_id.==("sound-scene-loops")).should be_false
        end
        SoundSpec.project(spatial: true) do |editor, session, mode|
          editor.run_command("sound.scene_loops")
          mode.audition(output: false)
          mode.monitor.scene_playing?.should be_false
          payload = E::AssetDrag.payload(session.database, [session.database.entry("tap").guid.to_s])
          editor.drop_assets(payload, point: Garnet::Math::Vec3.new)
          editor.frame(1280_f32, 820_f32)
          editor.run_command("sound.scene_center").should be_true
          mode.audition(output: false)
          mode.monitor.mixer.voice_count.should eq(1)
          editor.document.undo.should be_true
          editor.frame(1280_f32, 820_f32)
          mode.monitor.scene_playing?.should be_false
          mode.monitor.mixer.voice_count.should eq(0)
        end
      end

      it "keeps silent scenes armed across range changes and follows solo, undo and tab switches" do
        SoundSpec.project(spatial: true) do |editor, session, mode|
          payload = E::AssetDrag.payload(session.database, [session.database.entry("tap").guid.to_s])
          first = editor.drop_assets(payload, point: Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32)).first
          second = editor.drop_assets(payload, point: Garnet::Math::Vec3.new(40_f32, 0_f32, 0_f32)).first
          editor.run_command("sound.scene_loops")
          router = Garnet::UI::Router.new
          center = -> do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            router.activate(frame.accessibility.find!(&.test_id.==("sound-scene-center")).entity).should be_true
          end
          mode.audition(output: false)
          mode.monitor.scene_playing?.should be_true
          mode.monitor.tracks.should be_empty
          center.call
          mode.monitor.tracks.map(&.name).should eq([first])
          editor.run_command("sound.scene_solo").should be_true
          editor.run_command("sound.next")
          mode.monitor.mixer.voice_count.should eq(0)
          center.call
          mode.monitor.tracks.map(&.name).should eq([second])
          editor.document.undo.should be_true
          editor.frame(1280_f32, 820_f32)
          mode.monitor.mixer.voice_count.should eq(0)
          mode.mode_state["audition"]["scene"]["solo"].should eq(false)
          center.call
          mode.monitor.tracks.map(&.name).should eq([first])
          editor.document.apply([D::Operation.set_active(first, false)])
          editor.frame(1280_f32, 820_f32)
          mode.monitor.mixer.voice_count.should eq(0)
          editor.document.undo.should be_true
          editor.frame(1280_f32, 820_f32)
          mode.audition(output: false)
          mode.monitor.mixer.voice_count.should eq(1)
          editor.run_command("sound.show_emitter").should be_true
          editor.selected_ids.should eq([first])
          mode.monitor.scene_playing?.should be_false
          mode.monitor.mixer.voice_count.should eq(0)
        end
      end

      it "auditions the selected clip under the budget while streamed layers stay independent" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(%([{"op":"set_clip_budget","value":1}])).as_a)
          frame = editor.frame(1280_f32, 820_f32)
          frame.accessibility.any? { |entry| entry.test_id == "sound-layer-pcm" }.should be_true
          mode.choose_item("music")
          mode.layer(output: false, pcm: true)
          mode.choose_item("dialogue")
          mode.layer(output: false, pcm: true)
          mode.layer(output: false)
          block = Slice(Float32).new(64)
          mode.monitor.mixer.render(block)
          block.first.should be_close(0.4, 0.001)
          state = mode.mode_state["audition"]
          state["voices"].as_a.map(&.["virtual"].as_bool).should eq([false, true, false])
          doc.apply_json(JSON.parse(%([{"op":"set_clip_priority","bus":"dialogue","value":1}])).as_a)
          editor.frame(1280_f32, 820_f32)
          mode.monitor.mixer.render(block)
          mode.mode_state["audition"]["voices"].as_a.map(&.["virtual"].as_bool).should eq([true, false, false])
        end
      end

      it "edits the audible clip limit live and matches game playback across priorities and undo" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            frame = editor.frame(1280_f32, 820_f32)
            router.present(frame)
            item = frame.accessibility.find { |entry| entry.test_id == "sound-#{id}" } || fail "Missing #{id}"
            router.activate(item.entity).should be_true
            editor.frame(1280_f32, 820_f32)
          end
          click.call("bus:master")
          click.call("budget-16")
          mode.monitor.mixer.max_real_clips.should eq(16)
          click.call("budget-off")
          doc.tree.as_h.has_key?("max_real_clips").should be_false
          monitor = mode.monitor
          bed = A::Sound.new(Slice(Float32).new(8192, 0.5_f32))
          line = A::Sound.new(Slice(Float32).new(8192, 0.125_f32))
          monitor.play_clip(bed, "bed", "sfx")
          monitor.layer(line, "line", "dialogue")
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_clip_budget","value":1},{"op":"set_clip_priority","bus":"dialogue","value":10}]
            JSON
          editor.frame(1280_f32, 820_f32)
          mode.monitor.same?(monitor).should be_true
          output = A::Output.new(mixer_config: A::MixerConfig.from_json(doc.tree))
          player = A::Headless.new(output)
          output.play(bed)
          output.play(line, :dialogue)
          block = Slice(Float32).new(64)
          monitor.mixer.render(block)
          block.should eq(player.render(32))
          block.first.should eq(0.125_f32)
          state = mode.mode_state["audition"]
          state["max_real_clips"].as_i.should eq(1)
          state["virtual_clips"].as_i.should eq(1)
          state["voices"][0]["virtual"].as_bool.should be_true
          doc.undo.should be_true
          editor.frame(1280_f32, 820_f32)
          monitor.mixer.render(block)
          block.first.should eq(0.625_f32)
          monitor.mixer.virtual_voice_count.should eq(0)
          doc.redo.should be_true
          editor.frame(1280_f32, 820_f32)
          monitor.mixer.render(block)
          block.should eq(player.render(32))
          expect_raises(D::Error) { doc.apply_json(JSON.parse(%([{"op":"set_clip_budget","value":0}])).as_a) }
          doc.tree["max_real_clips"].as_i.should eq(1)
        ensure
          player.try(&.close)
          router.try(&.close)
        end
      end

      it "keeps playback live on recall and matches the game during curved pre-fader and insert automation" do
        SoundSpec.project do |editor, session, mode|
          doc = session.document("mix").document
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"set_gain","bus":"sfx","gain":0},
             {"op":"set_send","bus":"sfx","target":"music","pre_fader":true,"gain":0.2},
             {"op":"add_effect","bus":"sfx","effect":{"type":"volume"}},
             {"op":"capture_snapshot","name":"A"},
             {"op":"set_send","bus":"sfx","target":"music","pre_fader":true,"gain":0.8},
             {"op":"set_effect","bus":"sfx","index":0,"effect":{"type":"volume","params":{"gain":0.4}}},
             {"op":"capture_snapshot","name":"B"},
             {"op":"set_snapshot_curve","name":"B","control":{"kind":"send","bus":"sfx","target":"music"},"curve":{"early":0,"late":0}},
             {"op":"set_snapshot_curve","name":"B","control":{"kind":"insert","bus":"sfx","index":0,"type":"volume","param":"gain"},"curve":{"early":1,"late":1}},
             {"op":"set_parameter","name":"depth","from":"A","to":"B","curve":"smooth","transition_ms":10}]
            JSON
          editor.frame(1280_f32, 820_f32)
          monitor = mode.monitor
          output = A::Output.new(mixer_config: monitor.config)
          player = A::Headless.new(output)
          tone = A::Sound.new(Slice(Float32).new(8192, 0.5_f32))
          monitor.play_clip(tone, "test", "sfx")
          output.play(tone)
          before = doc.to_json
          [0.0, 0.9, 0.25].each do |amount|
            output.mix_parameter("depth", amount)
            monitor.preview_parameter("depth", amount)
            [17, 130, 221].each do |frames|
              block = Slice(Float32).new(2 * frames, 0_f32)
              monitor.mixer.render(block)
              block.should eq(player.render(frames))
            end
          end
          monitor.mute("sfx")
          monitor.preview_parameter("depth", 0.5)
          monitor.mixer.sends(monitor.buses["sfx"]).first.gain.should eq(0)
          monitor.mute("sfx")
          mode.mode_state["audition"]["controls"]["sends"][0]["gain"].as_f.should be_close(0.5, 1e-5)
          monitor.preview_control(A::SendTarget.new("sfx", "music"), 0.15_f32)
          monitor.preview_control(A::InsertTarget.new("sfx", 0, "volume", "gain"), 0.3_f32)
          state = mode.mode_state["audition"]["controls"]
          state["sends"][0]["gain"].as_f.should be_close(0.15, 1e-5)
          state["inserts"][0]["value"].as_f.should be_close(0.3, 1e-5)
          monitor.reset_mix
          mode.mode_state["audition"]["controls"]["inserts"][0]["value"].as_f.should be_close(0.4, 1e-5)
          doc.to_json.should eq(before)
          doc.apply_json(JSON.parse(%([{"op":"recall_snapshot","name":"A"}])).as_a)
          editor.frame(1280_f32, 820_f32)
          mode.monitor.same?(monitor).should be_true
          mode.monitor.tracks.size.should eq(1)
          mode.mode_state["audition"]["controls"]["inserts"][0]["value"].as_f.should eq(1)
        ensure
          player.try(&.engine.mixer.close)
        end
      end

      it "edits routing atomically with undo, revision checks and send cycle rejection" do
        doc = E::SoundDocumentType.new("mixer").create_blank(D::Registry.new)
        before = doc.to_json
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_bus","name":"Hall"},{"op":"set_send","bus":"sfx","target":"Hall","gain":0.4,"pre_fader":true},
           {"op":"add_effect","bus":"Hall","effect":{"type":"reverb"}},{"op":"capture_snapshot","name":"Day"}]
          JSON
        config = A::MixerConfig.from_json(doc.tree)
        config.buses.find!(&.name.==("sfx")).sends.first.pre_fader.should be_true
        config.snapshots["Day"].bus_gains["Hall"].should eq(1)
        changed = doc.to_json
        expect_raises(D::Error) do
          doc.apply_json(JSON.parse(%([{"op":"set_gain","bus":"master","gain":0.1},{"op":"set_send","bus":"Hall","target":"sfx","gain":0.2}])).as_a)
        end
        doc.to_json.should eq(changed)
        expect_raises(D::Error) { doc.apply_json([] of JSON::Any, 0_u64) }
        doc.undo.should be_true
        doc.to_json.should eq(before)
        doc.redo.should be_true
        doc.to_json.should eq(changed)
      end
    end
  end
{% end %}

{% if flag?(:sound_editor) && flag?(:garnet_profile) %}
  describe Garnet::Editor::Profiler::AudioProfile do
    it "reads an actual mixer session without inventing device samples in a headless game" do
      world = Garnet::World.new
      world.add_plugin(Garnet::Audio::Plugin.new(device: false))
      recorder = Garnet::Profile::Recorder.new(window: 8)
      recorder.attach(world)
      output = world.resource(Garnet::Audio::Output)
      sound = Garnet::Audio::Sound.new(Slice(Float32).new(960, 0.5_f32))
      dialogue = output.play(sound, :dialogue)
      output.profile_emitter(dialogue, world.spawn(Garnet::Name.new("Harbor Master")))
      output.play(sound, :music, delay: 1.second)
      [0.005_f32, 0_f32].each do |seconds|
        start = Time.instant
        world.frame(seconds)
        recorder.end_frame(world, start)
      end
      io = IO::Memory.new
      recorder.session.write(io)
      io.rewind
      session = Garnet::Profile::Session.read(io)
      series = Garnet::Editor::Profiler::AudioProfile.new(session, Set{0_u32, 1_u32}).series
      traces = Garnet::Editor::Profiler::VoiceTrace.collect(session, Set{0_u32, 1_u32},
        Garnet::Editor::Profiler::ActivityFilter.new("harbor"))
      traces.size.should eq(1)
      trace = traces.first
      trace.key.cue.should eq(dialogue.id)
      trace.title.should eq("Harbor Master")
      trace.indices.map { |index| session.audio_voices[index].frame }.should eq([0, 1])
      trace.last(session).state.playing?.should be_true
      series["voices"].average.should eq(2)
      series["virtual_clips"].peak.should eq(0)
      series["scheduled"].average.should eq(1)
      series["render_frames"].sum.should eq(240)
      series["clip_bytes"].peak.should eq(3840)
      series["dialogue_peak"].values.should eq([0.5])
      series["dialogue_peak"].metric.format(0.5).should eq("-6.0 dBFS")
      series["music_peak"].values.should eq([0.0])
      series.has_key?("underrun_frames").should be_false
    ensure
      world.try &.close
    end
  end
{% end %}
