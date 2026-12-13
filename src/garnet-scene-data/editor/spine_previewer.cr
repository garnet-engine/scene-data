{% if Garnet.has_constant?(:Spine) %}
  module Garnet::Editor
    # Built-in previewer: Spine 4.2 rigs animated live on a square canvas with
    # an animation selector dropdown, play/pause toggle, and scrubbable mini
    # timeline bar showing loop position.
    @[Plugin(id: "assets.preview.spine")]
    class SpinePreviewer < AssetPreviewer
      private alias U = Garnet::UI
      private alias L = Garnet::Layout
      private alias G = Garnet::Graphics
      private alias Entity = Garnet::Entity

      private THEME = U::Theme.palette(0x1e2228, 0x262a30, 0xfbf8f2, 0xb8c0ce, 0xf6b47c, 0x795c4d, 0x3b424d, 0xf5a18e)

      private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
        path.move_to(0, 0); path.line_to(8, 0); path.line_to(4, 8); path.close
      end
      private PLAY_ICON = Garnet::Vector::Path.build do |path|
        path.move_to(1, 0); path.line_to(9, 5); path.line_to(1, 10); path.close
      end
      private PAUSE_ICON = Garnet::Vector::Path.build do |path|
        path.rect(1, 0, 3, 10)
        path.rect(6, 0, 3, 10)
      end

      # Holds a live Spine asset + instance and advances/draws its looping pose.
      private class Session
        getter animations : Array(Garnet::Spine::AnimationInfo)
        getter current_index : Int32 = 0
        getter revision : UInt64 = 0_u64
        getter pose : Garnet::Spine::Pose?
        @bounds : {Float32, Float32, Float32, Float32} = {-64_f32, -64_f32, 64_f32, 64_f32}

        def initialize(@asset : Garnet::Spine::Asset)
          @instance = @asset.instantiate
          @animations = @asset.animations
          @current_index = pick_default_animation(@animations)
          play_current
        end

        def paused? : Bool
          @instance.paused?
        end

        def current_name : String
          @animations[@current_index]?.try(&.name) || "None"
        end

        def duration : Float32
          @animations[@current_index]?.try(&.duration) || 0_f32
        end

        def loop_time : Float32
          dur = duration
          return 0_f32 unless dur > 0_f32
          raw = @instance.time(0).try(&.total_seconds.to_f32) || 0_f32
          raw % dur
        end

        def progress : Float32
          dur = duration
          return 0_f32 unless dur > 0_f32
          (loop_time / dur).clamp(0_f32, 1_f32)
        end

        def time_label : String
          dur = duration
          return "0.00s" unless dur > 0_f32
          "#{sprintf("%.2f", loop_time)} / #{sprintf("%.2f", dur)}s"
        end

        def select_animation(index : Int32) : Nil
          return unless index >= 0 && index < @animations.size
          @current_index = index
          @instance.resume if @instance.paused?
          play_current
        end

        def toggle_pause : Nil
          @instance.paused? ? @instance.resume : @instance.pause
          @revision &+= 1
        end

        def scrub(fraction : Float32) : Nil
          dur = duration
          return unless dur > 0_f32 && !@instance.closed?
          target = (fraction.clamp(0_f32, 1_f32) * dur).seconds
          @instance.seek(target, 0)
          @pose = @instance.snapshot
          @revision &+= 1
        rescue Garnet::Spine::Error
        end

        def advance(delta : Time::Span) : Nil
          return if @instance.closed? || @instance.paused? || @animations.empty?
          clamped = delta > 50.milliseconds ? 50.milliseconds : delta
          return unless clamped > Time::Span.zero
          @instance.advance(clamped)
          @pose = @instance.snapshot
          @revision &+= 1
        end

        def draw(canvas : G::Recorder, width : Float32, height : Float32) : Nil
          current = @pose || return
          return unless width > 2_f32 && height > 2_f32
          min_x, min_y, max_x, max_y = @bounds
          span_x = {max_x - min_x, 1_f32}.max
          span_y = {max_y - min_y, 1_f32}.max
          scale = {(width * 0.82_f32) / span_x, (height * 0.82_f32) / span_y}.min
          center_x = (min_x + max_x) * 0.5_f32
          center_y = (min_y + max_y) * 0.5_f32
          canvas.save do
            canvas.translate(width * 0.5_f32, height * 0.5_f32)
            canvas.scale(scale, -scale)
            canvas.translate(-center_x, -center_y)
            canvas.draw(current.drawing)
          end
        end

        def close : Nil
          @pose = nil
          @instance.close unless @instance.closed?
          @asset.close unless @asset.closed?
        end

        private def pick_default_animation(list : Array(Garnet::Spine::AnimationInfo)) : Int32
          list.index { |anim| anim.name.downcase == "idle" } ||
            list.index { |anim| anim.duration > 0_f32 } ||
            0
        end

        private def play_current : Nil
          if anim = @animations[@current_index]?
            @instance.reset
            @instance.play(anim.name, loop: true)
            @bounds = sample_bounds(anim.duration)
            @instance.seek(Time::Span.zero, 0)
            @pose = @instance.snapshot
          else
            @instance.evaluate_pose
            @pose = @instance.snapshot
            @bounds = pose_bounds(@pose) || {-64_f32, -64_f32, 64_f32, 64_f32}
          end
          @revision &+= 1
        end

        private def sample_bounds(dur : Float32) : {Float32, Float32, Float32, Float32}
          samples = dur > 0_f32 ? 8 : 1
          acc : {Float32, Float32, Float32, Float32}? = nil
          samples.times do |step|
            if dur > 0_f32
              t = (dur * step / samples).seconds
              @instance.seek(t, 0)
            else
              @instance.evaluate_pose
            end
            if box = pose_bounds(@instance.snapshot)
              acc = merge_box(acc, box)
            end
          end
          acc || {-64_f32, -64_f32, 64_f32, 64_f32}
        end

        private def pose_bounds(pose : Garnet::Spine::Pose?) : {Float32, Float32, Float32, Float32}?
          current = pose || return nil
          min_x = Float32::INFINITY
          min_y = Float32::INFINITY
          max_x = -Float32::INFINITY
          max_y = -Float32::INFINITY
          found = false
          current.drawing.each do |op|
            next unless op.is_a?(G::PrimitiveOp)
            op.primitive.each_draw do |draw|
              coords = draw.mesh.positions.to_a
              idx = 0
              while idx + 1 < coords.size
                px, py = coords[idx], coords[idx + 1]
                min_x = px if px < min_x
                min_y = py if py < min_y
                max_x = px if px > max_x
                max_y = py if py > max_y
                found = true
                idx += 2
              end
            end
          end
          found ? {min_x, min_y, max_x, max_y} : nil
        end

        private def merge_box(acc : {Float32, Float32, Float32, Float32}?,
                              box : {Float32, Float32, Float32, Float32}) : {Float32, Float32, Float32, Float32}
          return box unless acc
          { {acc[0], box[0]}.min, {acc[1], box[1]}.min, {acc[2], box[2]}.max, {acc[3], box[3]}.max }
        end
      end

      def priority : Int32
        10
      end

      def previews?(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Bool
        return true if entry.kind == "spine"
        !SpinePreviewer.resolve_pair(database, entry).nil?
      end

      def open(context : Context, entry : Content::AssetDatabase::Entry) : AssetPreview
        database = context.assets || raise ArgumentError.new("Previewing a Spine asset needs an open project")
        skeleton_path, atlas_path = SpinePreviewer.resolve_pair(database, entry) ||
                                    raise ArgumentError.new("Missing companion Spine skeleton or atlas for #{entry.path}")
        asset = load_spine_asset(context, skeleton_path, atlas_path)
        session = Session.new(asset)

        scope = U::Scope.new
        scope.on_frame { |delta| session.advance(delta) }
        scope.on_close { session.close }

        view = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
          clip: true, rounded_clip: false))
        view << U::Retained.new(scope)
        view << U::Semantics.new(:image, entry.path, test_id: "asset-preview-spine")
        view << U::ContentPaint.new { |canvas, width, height| session.draw(canvas, width, height) }

        menus = [] of Entity
        controls = build_controls(context, session, menus)

        close_proc = -> do
          menus.each { |menu| menu.kill! unless menu.dead? }
          menus.clear
          scope.close
          nil
        end

        AssetPreview.new(view, controls: controls, close: close_proc)
      end

      # Returns `{skeleton_path, atlas_path}` on disk when *entry* is a Spine rig.
      def self.resolve_pair(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : {String, String}?
        full = File.join(database.root, entry.path)
        ext = File.extname(full).downcase
        dir = File.dirname(full)
        stem = File.basename(full, File.extname(full))
        case ext
        when ".skel", ".json"
          atlas = File.join(dir, "#{stem}.atlas")
          {full, atlas} if File.file?(full) && File.file?(atlas)
        when ".atlas"
          skel = File.join(dir, "#{stem}.skel")
          json = File.join(dir, "#{stem}.json")
          if File.file?(skel)
            {skel, full}
          elsif File.file?(json)
            {json, full}
          end
        end
      end

      private def load_spine_asset(context : Context, skeleton_path : String, atlas_path : String) : Garnet::Spine::Asset
        dir = File.dirname(atlas_path)
        Garnet::Spine::Asset.load(
          Garnet::Content::FileSource.new(skeleton_path),
          Garnet::Content::FileSource.new(atlas_path)) do |page|
          page_path = File.join(dir, page.name)
          load_page_texture(context, page_path, page.premultiplied?)
        end
      end

      private def load_page_texture(context : Context, path : String, premultiplied : Bool) : G::Texture
        unless premultiplied
          if tex = context.load_image(path)
            return tex
          end
        end
        {% if Garnet::Graphics.has_constant?(:STBDecoder) %}
          decoder = G::STBDecoder.new
          if premultiplied
            image = File.open(path) { |io| decoder.decode(io) }
            pma = premultiply_rgba(image.bytes)
            return G::Texture.new(G::Image.new(image.width, image.height, pma, image.row_stride, image.color_space, G::AlphaMode::Premultiplied))
          end
          return G::Texture.load(Garnet::Content::FileSource.new(path), decoder)
        {% else %}
          raise Garnet::Spine::Error.new("Unable to load Spine atlas texture #{path}")
        {% end %}
      end

      private def premultiply_rgba(bytes : Bytes) : Bytes
        out = Bytes.new(bytes.size)
        idx = 0
        while idx + 3 < bytes.size
          alpha = bytes[idx + 3].to_u32
          out[idx] = ((bytes[idx].to_u32 * alpha + 127_u32) // 255_u32).to_u8
          out[idx + 1] = ((bytes[idx + 1].to_u32 * alpha + 127_u32) // 255_u32).to_u8
          out[idx + 2] = ((bytes[idx + 2].to_u32 * alpha + 127_u32) // 255_u32).to_u8
          out[idx + 3] = bytes[idx + 3]
          idx += 4
        end
        out
      end

      private def build_controls(context : Context, session : Session, menus : Array(Entity)) : Entity
        wrapper = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(gap: 6_f32, shrink: 0_f32)))
        wrapper << build_timeline_bar(session)
        wrapper << build_animation_row(context, session, menus)
        wrapper
      end

      private def build_timeline_bar(session : Session) : Entity
        bar = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(16_f32), shrink: 0_f32),
          clip: true, rounded_clip: false))
        bar << U::Interactive.new
        bar << U::CursorHint.new(:hand)
        bar << U::Semantics.new(:slider, "Animation timeline", test_id: "spine-preview-timeline")

        bar << U::ContentPaint.new do |canvas, width, height|
          paint_timeline(canvas, width, height, session.progress)
        end

        state = bar[U::Interactive].state
        scrub_at = ->(event : U::Event) do
          if (pt = event.local_position) && event.target_width > 0_f32
            frac = (pt[0] / event.target_width).clamp(0_f32, 1_f32)
            event.defer { session.scrub(frac); nil }
          end
        end
        state.on(:pointer_down) { |event| scrub_at.call(event) }
        state.on(:pointer_move) { |event| scrub_at.call(event) if state.pressed? }
        bar
      end

      private def paint_timeline(canvas : G::Recorder, width : Float32, height : Float32, fraction : Float32) : Nil
        return unless width > 4_f32 && height > 4_f32
        rail_h = 6_f32
        rail_y = (height - rail_h) * 0.5_f32
        rail_bg = Garnet::Color.new(0.06_f32, 0.07_f32, 0.09_f32, 1_f32)
        fill_col = THEME.color(:primary)
        knob_col = THEME.color(:foreground)

        draw_quad(canvas, 0_f32, rail_y, width, rail_h, rail_bg)
        fill_w = (width * fraction.clamp(0_f32, 1_f32))
        draw_quad(canvas, 0_f32, rail_y, fill_w, rail_h, fill_col) if fill_w > 0.5_f32

        knob_w = 3_f32
        knob_h = 12_f32
        knob_x = (fill_w - knob_w * 0.5_f32).clamp(0_f32, {width - knob_w, 0_f32}.max)
        draw_quad(canvas, knob_x, (height - knob_h) * 0.5_f32, knob_w, knob_h, knob_col)
      end

      private def draw_quad(canvas : G::Recorder, x : Float32, y : Float32, w : Float32, h : Float32, color : Garnet::Color) : Nil
        return unless w > 0_f32 && h > 0_f32
        canvas.save do
          canvas.translate(x, y)
          canvas.scale(w, h)
          canvas.draw_mesh(G::Drawing::QUAD,
            G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
        end
      end

      private def build_animation_row(context : Context, session : Session, menus : Array(Entity)) : Entity
        row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, align: :center, gap: 6_f32, shrink: 0_f32)))

        row << build_play_button(session)
        row << build_animation_dropdown(context, session, menus)

        time_label = U::Widgets.label(context.font, 11_f32, THEME.color(:muted),
          U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.time_label }
        row << time_label
        row
      end

      private def build_play_button(session : Session) : Entity
        btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            align: :center, justify: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        btn << U::CursorHint.new(:hand)
        btn << Button.new
        btn << U::Semantics.new(:button, "Play or pause animation", test_id: "spine-preview-play-toggle")
        icon = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(9_f32), height: L::Length.points(10_f32), shrink: 0_f32)))
        icon << U::Bind.apply(-> { session.paused? }, -> { session.revision }) do |node, paused|
          node << U::Icon.new(paused ? PLAY_ICON : PAUSE_ICON, :foreground)
        end
        btn << icon
        btn[U::Interactive].state.on(:click) { |event| event.defer { session.toggle_pause; nil } }
        btn
      end

      private def build_animation_dropdown(context : Context, session : Session, menus : Array(Entity)) : Entity
        anchor = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(26_f32),
            padding: 5_f32, gap: 5_f32, grow: 1_f32, min_width: 0_f32, basis: 0_f32),
          clip: true, rounded_clip: false))
        anchor << U::CursorHint.new(:hand)
        anchor << Button.new
        anchor << U::Semantics.new(:combo_box, "Animation", test_id: "spine-preview-animation")

        name_lbl = U::Widgets.label(context.font, 12_f32, THEME.color(:foreground),
          U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.current_name }
        anchor << name_lbl

        chevron = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(5_f32), shrink: 0_f32)))
        chevron << U::Icon.new(DISCLOSURE_DOWN, :muted)
        anchor << chevron

        actions = session.animations.map_with_index do |anim, index|
          label = anim.duration > 0_f32 ? "#{anim.name} (#{sprintf("%.2f", anim.duration)}s)" : anim.name
          U::MenuAction.new(
            U::Label.new(label, context.font, 12_f32, THEME.color(:foreground)),
            -> { session.select_animation(index); nil })
        end
        unless actions.empty?
          menus << U::Widgets.dropdown_menu(context.workspace.view.entity, anchor, actions, width: 190_f32)
        end
        anchor
      end
    end
  end
{% end %}
