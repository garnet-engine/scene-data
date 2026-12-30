module Garnet::Editor
  class SoundMode
    # Keep the same node ID so every existing consumer, group and input
    # survives. The conversion and new trigger are a single history entry.
    private def add_note_off(*, convert = false)
      file = current
      id = @selected
      raise ArgumentError.new("Select an Envelope in a sound patch") unless file && file.kind == "soundpatch" && id
      graph = PatchGraph.graph(file.document.tree)
      node = graph.node(id)
      key = graph.unique_id("note_off")
      bottom = graph.nodes.max_of { |item| item.y + 120 + (graph.node_type?(item).try(&.ports.size) || 0) * 24 }
      ops = [] of JSON::Any
      ops << JSON.parse({op: "convert_to_adsr", node: id}.to_json) if convert
      ops << JSON.parse({op: "add_node", type: "trigger", id: key, position: [node.x - 240, bottom]}.to_json)
      ops << JSON.parse({op: "set_title", node: key, title: key.tr("_", " ").capitalize}.to_json)
      ops << JSON.parse({op: "connect", from: [key, "out"], to: [id, "note_off"]}.to_json)
      file.document.apply_json(ops, expected_revision: @patch_revision)
      @fit_patch = true
      @notice = ""
      @seen = nil
    rescue error
      problem(error)
    end

    private def envelope_controls(gui, patch, node)
      if node.op.envelope?
        button(gui, "Convert to ADSR", "patch-adsr") { add_note_off(convert: true) }
        return
      end
      values = node.values
      attack, decay, sustain, release = values
      label = "Attack #{(attack * 1000).round(1)} ms, decay #{(decay * 1000).round(1)} ms, sustain #{(sustain * 100).round.to_i}%, release #{(release * 1000).round(1)} ms"
      modulated = node.op.pins.each_with_index.any? { |pin, index| !pin.trigger && node.inputs[index] >= 0 }
      chart = gui.panel(height: 76, shrink: 0, box: CARD)
      chart << U::Semantics.new(:image, modulated ? "Base values: #{label}" : label, test_id: "sound-adsr-curve")
      chart << U::ContentPaint.new { |canvas, width, height| paint_adsr(canvas, width, height, values) }
      gui.label(modulated ? "Base values · before modulation" : "Highlighted span · hold until note off", size: 11, color: MUTED)
      if patch.duration > 0
        gui.label("Duration caps this note at #{patch.duration} s", size: 11, color: PRIMARY)
      end
      if node.inputs[5] < 0
        button(gui, "Add note off trigger", "patch-note-off") { add_note_off }
      end
    end

    private def paint_adsr(canvas, width, height, values)
      return if width <= 12 || height <= 12
      attack, decay, sustain, release = values
      # Leave the indefinite hold distinct from the three timed slopes.
      span = width - 12.0
      rise = height - 12.0
      scale = span * 0.72 / {attack + decay + release, 0.000001}.max
      peak = 6.0 + attack * scale
      hold = peak + decay * scale
      lift = width - 6.0 - release * scale
      quad(canvas, hold, 3, lift - hold, height - 6, TRACK)
      curve = Garnet::Vector::Path.build do |path|
        path.move_to(6, rise + 6)
        adsr_segment(path, rise, 6.0, peak, 0.0, 1.0, values[6])
        adsr_segment(path, rise, peak, hold, 1.0, sustain, values[7])
        path.line_to(lift, 6 + rise * (1 - sustain))
        adsr_segment(path, rise, lift, width - 6.0, sustain, 0.0, values[8])
      end
      canvas.stroke(curve, SIGNAL, Garnet::Vector::Stroke.new(width: 2))
      { {peak, 1.0}, {hold, sustain}, {lift, sustain} }.each do |x, level|
        canvas.fill(Garnet::Vector::Path.circle(x, 6 + rise * (1 - level), 3), PRIMARY)
      end
    end

    private def adsr_segment(path, height, x, finish, from, target, curve)
      steps = curve == 1.0 || x == finish ? 1 : 32
      1.upto(steps) do |i|
        fraction = i / steps
        level = Audio::PatchSource.adsr_level(from, target, fraction, curve)
        path.line_to(x + (finish - x) * fraction, 6 + (1 - level) * height)
      end
    end
  end
end
