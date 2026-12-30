module Garnet::Editor
  class SoundMode
    # The change stays at zero. Freeze the scale and the edited side for
    # the gesture so dragging through zero makes a cut instead of a pickup.
    private def transition_timing(gui, rule, effective)
      span = {2.0, rule.lead_beats.ceil, rule.fade_beats.ceil}.max
      strip = gui.panel(height: 56, shrink: 0, box: CARD)
      label = rule.accent ? "Drag left for pickup lead or right for fade length" : "Drag on the right to adjust fade length"
      strip << U::Semantics.new(:slider, label, test_id: "sound-transition-timing")
      preview = rule
      strip << U::ContentPaint.new do |canvas, width, height|
        paint_transition(canvas, width, height, preview, span, effective)
      end
      bind_timing_strip(strip, rule, span) { |value| preview = value }
    end

    private def timing_side(event, rule)
      return if event.target_width < 136
      point = event.local_position || return
      return :fade if point[0] >= event.target_width / 2
      :lead if rule.accent
    end

    private def bind_timing_strip(strip, rule, span, &show : Audio::MusicTransition ->)
      file = current || return
      revision = file.document.revision
      strip << U::Interactive.new
      state = strip[U::Interactive].state
      side = nil.as(Symbol?)
      state.on(:pointer_down) do |event|
        side = timing_side(event, rule)
      end
      state.on(:pointer_move) do |event|
        part = side || next
        point = event.local_position || next
        next unless event.target_width > 0
        show.call(drag_transition(rule, part, point[0] / event.target_width, span))
      end
      state.on(:pointer_cancel) { |_| side = nil; show.call(rule) }
      state.on(:pointer_up) do |event|
        part = side
        side = nil
        point = event.local_position
        show.call(rule)
        next unless part && point && event.target_width > 0
        edited = drag_transition(rule, part, point[0] / event.target_width, span)
        next if edited == rule
        event.defer do
          update_transition(edited) if current == file && file.document.revision == revision
          nil
        end
      end
    end

    private def drag_transition(rule, part, fraction, span)
      distance = (fraction.to_f64 * 2 - 1) * (part == :lead ? -1 : 1)
      beats = (distance.clamp(0.0, 1.0) * span * 8).round / 8
      part == :lead ? rule.copy_with(lead_beats: beats) : rule.copy_with(fade_beats: beats)
    end

    private def transition_playhead(rule, effective)
      player = @monitor.player || return
      frame = player.transition_frame || return
      return unless @monitor.music_rule == effective
      return unless rule.from == "*" || rule.from == @monitor.music_from
      return unless rule.to == "*" || rule.to == player.current_state
      rate = @monitor.mixer.sample_rate
      (@monitor.mixer.sample_clock.to_f64 - frame.to_f64) / player.music.frames_per_beat(rate)
    end

    private def paint_transition(canvas, width, height, rule, span, effective)
      return if width < 136 || height < 42
      middle = width / 2
      left = middle * (1 - rule.lead_beats / span).to_f32
      right = middle * (1 + rule.fade_beats / span).to_f32
      y = height - 25_f32
      quad(canvas, 4, y, width - 8, 14, TRACK)
      ticks = span.clamp(2.0, 16.0).to_i
      (1...ticks).each do |i|
        offset = middle * i / ticks
        quad(canvas, middle - offset, y - 2, 1, 18, ScopeDraw::GRID_LINE)
        quad(canvas, middle + offset, y - 2, 1, 18, ScopeDraw::GRID_LINE)
      end
      if rule.accent
        quad(canvas, left, y + 5, middle - left, 4, PRIMARY)
        quad(canvas, (left - 2).clamp(1_f32, middle - 5), y - 2, 4, 18, PRIMARY)
      end
      quad(canvas, middle, y + 5, right - middle, 4, SIGNAL)
      quad(canvas, (right - 2).clamp(middle + 1, width - 5), y - 2, 4, 18, SIGNAL)
      quad(canvas, middle - 1, y - 6, 2, 26, MUTED)
      timing_labels(canvas, middle, rule)
      if (at = transition_playhead(rule, effective)) && at.abs <= span
        x = (middle * (1 + at / span)).to_f32.clamp(4_f32, width - 4)
        quad(canvas, x - 1, y - 2, 2, 21, ScopeDraw::FG)
        ScopeDraw.fill_triangle(canvas, x - 4, y - 6, x + 4, y - 6, x, y, ScopeDraw::FG)
      end
    end

    private def timing_labels(canvas, middle, rule)
      room = middle - 36_f32
      unit = room >= 106 ? " beats" : ""
      lead = rule.accent ? "Lead  #{rule.lead_beats.round(3)}#{unit}" : "No pickup"
      fade = rule.fade_beats.zero? ? "Cut" : "Fade  #{rule.fade_beats.round(3)}#{unit}"
      ScopeDraw.draw_text(canvas, context.font, lead, 7_f32, 7_f32, room, color: rule.accent ? PRIMARY : MUTED)
      ScopeDraw.draw_text(canvas, context.font, "Change", middle - 18, 7_f32, 48_f32)
      ScopeDraw.draw_text(canvas, context.font, fade, middle + 29, 7_f32, room, color: SIGNAL)
    end
  end
end
