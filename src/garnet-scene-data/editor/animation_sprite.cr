module Garnet::Editor
  module AnimationInspector
    private def sprite_card(font, clip, time, cb) : Entity
      section_card(font, "Sprite sheet", cb) do |card|
        sheet = clip.sprite || next
        pose = sheet.pose(time, cb.preview.direction)
        header = row
        header << flex_label(font, sheet.texture)
        header << icon_button(AnimationIcons::CLOSE_X, "Remove sprite sequence", size: 22_f32) do
          cb.apply_clip_ops.call([JSON.parse({op: "set_sprite", sprite: nil}.to_json)])
        end
        card << header
        grid_fields(card, font, clip, sheet, cb)
        direction_fields(card, font, sheet, cb)
        compare_directions(card, sheet, cb.preview, time) if sheet.directions.size > 1
        onion_view(card, font, sheet, pose, cb)
        attachment_fields(card, font, sheet, pose, cb)
        frame_fields(card, font, sheet, pose, cb)
      end
    end

    private def compare_directions(card, sheet, preview, time)
      poses = sheet.directions.keys.first(4).map { |name| sheet.pose(time, name) }
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(50_f32), shrink: 0_f32), background: INPUT_BG, clip: true))
      pad << U::ContentPaint.new do |canvas, width, height|
        span = width / poses.size
        poses.each_with_index do |pose, index|
          region = preview.sprite_region(pose.frame.column, pose.frame.region, pose.row) || next
          scale = {span / region.width, height / region.height}.min
          w, h = region.width * scale, region.height * scale
          canvas.save do
            canvas.translate(index * span + (span - w) / 2, (height - h) / 2)
            paint_cell(canvas, preview, pose, pose.pivot, w, h, Garnet::Color::WHITE)
          end
        end
      end
      card << pad
    end

    private def onion_view(card, font, sheet, pose, cb)
      preview = cb.preview
      line = row
      line << action_button(font, "Onion skin", marked: preview.onion_skin?, test_id: "anim-onion") do
        preview.onion_skin = !preview.onion_skin?
        cb.on_param_changed.call
      end
      line << action_button(font, "1:1", marked: preview.pixel_scale?, tooltip: "One pixel per point") do
        preview.pixel_scale = !preview.pixel_scale?
        cb.on_param_changed.call
      end
      card << line
      if preview.onion_skin?
        options = row(wrap: true)
        options << text_label(font, "Depth", muted: true)
        options << number_box(font, preview.onion_depth.to_f64, "anim-onion-depth") { |value| preview.onion_depth = value.clamp(1, 8).to_i }
        options << text_label(font, "Opacity", muted: true)
        options << number_box(font, preview.onion_opacity.to_f64, "anim-onion-opacity") { |value| preview.onion_opacity = value.clamp(0.0, 1.0).to_f32 }
        card << options
      end
      drag = SpriteHandles.new(pose)
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(148_f32), shrink: 0_f32), background: INPUT_BG, clip: true))
      pad << U::ContentPaint.new do |canvas, width, height|
        if region = preview.sprite_region(pose.frame.column, pose.frame.region)
          scale = {(width - 12) / region.width, (height - 12) / region.height}.min
          scale = 1_f32 if preview.pixel_scale?
          w, h = region.width * scale, region.height * scale
          canvas.save do
            canvas.translate((width - w) / 2, (height - h) / 2)
            drag.layout(width, height, w, h)
            paint_sheet(canvas, preview, sheet, pose.copy_with(frame: drag.frame), w, h)
          end
        end
      end
      pad << U::Interactive.new
      pad << U::Semantics.new(:image, "Sprite pivot, anchors and bounds", test_id: "anim-sprite-handles")
      input = pad[U::Interactive].state
      input.on(:pointer_down) do |event|
        if point = event.local_position
          preview.pause if drag.pick(point[0], point[1])
        end
      end
      input.on(:pointer_move) do |event|
        if input.pressed? && (point = event.local_position)
          drag.move(point[0], point[1])
        end
      end
      input.on(:pointer_up) do |event|
        if frame = drag.finish
          event.defer do
            edited = A::SpriteSequence.from_json(sheet.to_json)
            edited.frames[pose.index] = frame
            store_sheet(cb, edited)
          end
        end
      end
      card << pad
    end

    # Work in unmirrored cell coordinates. Only pointer-up edits the document.
    class SpriteHandles
      getter frame : A::SpriteFrame
      @width = 0.0
      @height = 0.0
      @left = 0.0
      @top = 0.0
      @selected : Tuple(Symbol, String)?

      def initialize(@pose : A::SpritePose)
        @frame = @pose.frame
      end

      def layout(width, height, w, h)
        @left = (width - w).to_f64 / 2
        @top = (height - h).to_f64 / 2
        @width = w.to_f64
        @height = h.to_f64
      end

      def pick(x, y) : Bool
        @selected = nil
        return false unless @width > 0 && @height > 0
        @frame = @pose.frame
        handles = [{:pivot, "", @frame.pivot}]
        @frame.anchors.each { |name, point| handles << {:anchor, name, point} }
        @frame.hitboxes.each do |name, rect|
          l, t, w, h = rect
          handles << {:start, name, {@pose.mirror ? l + w : l, t}}
          handles << {:end, name, {@pose.mirror ? l : l + w, t + h}}
        end
        best = 81.0
        handles.each do |kind, name, point|
          px = @pose.mirror ? 1.0 - point[0] : point[0]
          distance = (x - @left - px * @width) ** 2 + (y - @top - point[1] * @height) ** 2
          next unless distance < best
          best = distance
          @selected = {kind, name}
        end
        !@selected.nil?
      end

      def move(x, y)
        kind, name = @selected || return
        u = ((x - @left) / @width).clamp(0.0, 1.0)
        u = 1.0 - u if @pose.mirror
        v = ((y - @top) / @height).clamp(0.0, 1.0)
        source = @pose.frame
        @frame = case kind
                 when :pivot  then source.copy_with(pivot: {u, v})
                 when :anchor then source.copy_with(anchors: source.anchors.merge({name => {u, v}}))
                 else
                   rect = resize(source.hitboxes[name], kind == :start, u, v)
                   source.copy_with(hitboxes: source.hitboxes.merge({name => rect}))
                 end
      end

      private def resize(rect, start, u, v)
        l, t, w, h = rect
        r, b = l + w, t + h
        if start != @pose.mirror
          l = {u, r - 0.001}.min
        else
          r = {u, l + 0.001}.max
        end
        if start
          t = {v, b - 0.001}.min
        else
          b = {v, t + 0.001}.max
        end
        {l, t, r - l, b - t}
      end

      def finish : A::SpriteFrame?
        return unless @selected
        @selected = nil
        @frame unless @frame == @pose.frame
      end
    end

    private def paint_sheet(canvas, preview, sheet, pose, w, h)
      if preview.onion_skin?
        (-preview.onion_depth..preview.onion_depth).each do |step|
          next if step.zero?
          index = pose.index + step
          next unless index.in?(0...sheet.frames.size)
          frame = sheet.frames[index]
          tint = (step < 0 ? Garnet::Color.hex(0x64cbea) : ACCENT).with_alpha(preview.onion_opacity / step.abs)
          paint_cell(canvas, preview, pose.copy_with(frame: frame), pose.pivot, w, h, tint)
        end
      end
      paint_cell(canvas, preview, pose, pose.pivot, w, h, Garnet::Color::WHITE)
      pose.frame.hitboxes.each_key do |name|
        if rect = pose.hitbox(name)
          {0, 1}.each do |corner|
            canvas.fill(Garnet::Vector::Path.circle((rect[0] + corner * rect[2]) * w, (rect[1] + corner * rect[3]) * h, 3), ACCENT)
          end
          collision = pose.frame.collisions.fetch(name, A::SpriteCollision.new)
          paint_collision(canvas, rect, w, h, collision)
        end
      end
      pose.frame.anchors.each_key do |name|
        if point = pose.anchor(name)
          if pose.attachments.has_value?(name)
            canvas.stroke(Garnet::Vector::Path.circle(point[0]*w, point[1]*h, 6), ACCENT, Garnet::Vector::Stroke.new(width: 1.5))
          end
          canvas.fill(Garnet::Vector::Path.circle(point[0]*w, point[1]*h, 3), ACTIVE_GRN)
        end
      end
      canvas.fill(Garnet::Vector::Path.circle(pose.pivot[0]*w, pose.pivot[1]*h, 3), ACCENT)
    end

    private def paint_collision(canvas, rect, w, h, collision)
      color = case collision.category
              when "damage"        then Garnet::Color.hex(0xf57c73)
              when "vulnerability" then Garnet::Color.hex(0x64cbea)
              else                      ACCENT
              end
      left, top, width, height = rect[0]*w, rect[1]*h, rect[2]*w, rect[3]*h
      path = if collision.shape == "ellipse"
               Garnet::Vector::Path.build do |pen|
                 48.times do |i|
                   angle = 2 * ::Math::PI * i / 48
                   x = left + width * (1 + ::Math.cos(angle)) / 2
                   y = top + height * (1 + ::Math.sin(angle)) / 2
                   i.zero? ? pen.move_to(x, y) : pen.line_to(x, y)
                 end
                 pen.close
               end
             else
               Garnet::Vector::Path.rect(left, top, width, height)
             end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: 1.5))
    end

    private def paint_cell(canvas, preview, pose, pivot, w, h, tint)
      region = preview.sprite_region(pose.frame.column, pose.frame.region, pose.row) || return
      canvas.save do
        canvas.translate((pivot[0] - pose.pivot[0]) * w, (pivot[1] - pose.pivot[1]) * h)
        canvas.translate(w, 0) if pose.mirror
        canvas.scale(pose.mirror ? -w : w, h)
        canvas.draw_mesh(Garnet::Graphics::Drawing::QUAD, Garnet::Graphics::Material.new(region, tint: tint))
      end
    end

    private def store_sheet(cb, sheet, *, fit = false)
      ops = [JSON.parse({op: "set_sprite", sprite: sheet}.to_json)]
      ops << JSON.parse({op: "set_duration", duration: sheet.duration}.to_json) if fit
      cb.apply_clip_ops.call(ops)
    end

    private def grid_fields(card, font, clip, sheet, cb)
      grid = row(wrap: true)
      grid << text_label(font, "Grid", muted: true)
      cols, col_input = text_input(font, sheet.columns.to_s, width: 46_f32, name: "Columns", test_id: "anim-columns") { }
      lines, row_input = text_input(font, sheet.rows.to_s, width: 46_f32, name: "Rows", test_id: "anim-rows") { }
      grid << col_input
      grid << text_label(font, "×", muted: true)
      grid << row_input
      grid << action_button(font, "Slice", tooltip: "Replace frames and direction rows at clip FPS", test_id: "anim-slice") do
        columns, rows = cols.buffer.text.to_i?, lines.buffer.text.to_i?
        unless columns && rows && 1 <= columns <= 32 && 1 <= rows <= 32
          cb.report.call(ArgumentError.new("Enter 1 to 32 columns and rows"))
          next
        end
        next if columns == sheet.columns && rows == sheet.rows
        store_sheet(cb, A::SpriteSequence.grid(sheet.texture, columns, rows, 1, 1, clip.frame_rate), fit: true)
      end
      card << grid
      card << action_button(font, "Slice transparent gutters", tooltip: "Replace frames in reading order. Undo restores the original sheet.", test_id: "anim-auto-slice") do
        store_sheet(cb, cb.preview.slice_sheet(sheet, clip.frame_rate), fit: true)
      rescue ex : Exception
        cb.report.call(ex)
      end
    end

    private def direction_fields(card, font, sheet, cb)
      line = row(wrap: true)
      %w[down up left right].each do |name|
        line << action_button(font, name.capitalize, marked: cb.preview.direction == name, test_id: "anim-facing:#{name}") do
          cb.preview.direction = name
          cb.on_param_changed.call
        end
      end
      card << line
      name = cb.preview.direction
      dir = sheet.directions[name]? || A::SpriteDirection.new(0)
      save = ->(value : A::SpriteDirection) {
        edited = A::SpriteSequence.from_json(sheet.to_json)
        edited.directions[name] = value
        store_sheet(cb, edited)
      }
      line = row(wrap: true)
      line << text_label(font, "Row", muted: true)
      line << number_box(font, dir.row.to_f64, "anim-sprite-row") { |v| save.call(dir.copy_with(row: v.clamp(0, sheet.rows - 1).to_i)) }
      line << action_button(font, "Mirror", marked: dir.mirror, test_id: "anim-mirror") { save.call(dir.copy_with(mirror: !dir.mirror)) }
      card << line
    end

    private def prop_picker(card, font, input, cb)
      card << action_button(font, "Choose scene prop…", variant: :quiet, test_id: "anim-pick-prop") do
        cb.preview.prop_query = cb.preview.prop_query ? nil : ""
        cb.on_param_changed.call
      end
      query = cb.preview.prop_query || return
      card << input_field(font, query, placeholder: "Filter nodes…", width: 168_f32) do |text|
        cb.preview.prop_query = text.strip.downcase
        cb.on_param_changed.call
      end
      candidates = cb.prop_targets.call(query)
      candidates.first(6).each do |id|
        card << action_button(font, id, variant: :quiet, test_id: "anim-prop:#{id}") do
          input.buffer.replace_all("@#{id}")
        end
      end
      card << text_label(font, "Filter #{candidates.size} matching nodes", muted: true) if candidates.size > 6
    end

    private def attachment_fields(card, font, sheet, pose, cb)
      return if pose.frame.anchors.empty? && sheet.attachments.empty?
      card << text_label(font, "Attachments", color: ACCENT)
      sheet.attachments.each do |key, name|
        line = row
        missing = sheet.frames.count { |frame| !frame.anchors.has_key?(name) }
        line << flex_label(font, key)
        line << text_label(font, name, color: ACTIVE_GRN)
        line << text_label(font, "#{missing} gaps", color: Garnet::Color.hex(0xf57c73)) if missing > 0
        line << icon_button(AnimationIcons::CLOSE_X, "Detach #{key}", size: 22_f32) do
          edited = A::SpriteSequence.from_json(sheet.to_json)
          edited.attachments.delete(key)
          store_sheet(cb, edited)
        end
        card << line
      end
      target = cb.preview.binding_node.try { |id| "@#{id}" } || ""
      input, field = text_input(font, target, width: 174_f32, name: "@scene ID or rig endpoint", test_id: "anim-prop") { }
      prop_picker(card, font, input, cb)
      card << text_label(font, "@scene ID or rig endpoint", muted: true)
      card << field
      line = row(wrap: true)
      pose.frame.anchors.each_key do |name|
        line << action_button(font, "Bind to #{name}", test_id: "anim-attach:#{name}") do
          key = input.buffer.text.strip
          if key.empty? || key == "@"
            cb.report.call(ArgumentError.new("Choose a scene ID or endpoint"))
            next
          end
          edited = A::SpriteSequence.from_json(sheet.to_json)
          edited.attachments[key] = name
          store_sheet(cb, edited)
        end
      end
      card << line
    end

    private def frame_fields(card, font, sheet, pose, cb)
      frame = pose.frame
      index = pose.index
      save = ->(value : A::SpriteFrame) {
        edited = A::SpriteSequence.from_json(sheet.to_json)
        edited.frames[index] = value
        store_sheet(cb, edited, fit: frame.duration != value.duration)
      }
      nav = row(wrap: true)
      nav << text_label(font, "Frame #{index + 1} / #{sheet.frames.size}", color: ACCENT)
      nav << spacer
      {"Prev" => index - 1, "Next" => index + 1}.each do |title, dest|
        nav << action_button(font, title, enabled: dest.in?(0...sheet.frames.size)) do
          cb.preview.pause
          cb.jump_to.call(sheet.frames.first(dest).sum(&.duration))
        end
      end
      card << nav
      line = row(wrap: true)
      line << text_label(font, "Cell", muted: true)
      line << number_box(font, frame.column.to_f64, "anim-cell") { |v| save.call(frame.copy_with(column: v.clamp(0, sheet.columns - 1).to_i)) }
      line << text_label(font, "Seconds", muted: true)
      line << number_box(font, frame.duration, "anim-cell-duration") { |v| save.call(frame.copy_with(duration: v)) }
      card << line
      pivot = row(wrap: true)
      pivot << text_label(font, "Pivot X / Y", muted: true)
      pivot << number_box(font, frame.pivot[0], "anim-pivot-x") { |x| save.call(frame.copy_with(pivot: {x, frame.pivot[1]})) }
      pivot << number_box(font, frame.pivot[1], "anim-pivot-y") { |y| save.call(frame.copy_with(pivot: {frame.pivot[0], y})) }
      card << pivot
      shape_fields(card, font, frame, save, cb)
      card << text_label(font, "Copy to all frames", muted: true)
      batch = row(wrap: true)
      %w[pivot anchors hitboxes].each do |field|
        batch << action_button(font, field.capitalize, test_id: "anim-copy-#{field}") { store_sheet(cb, sheet.propagate(index, field)) }
      end
      card << batch
    end

    private def shape_fields(card, font, frame, save, cb)
      tools = row(wrap: true)
      tools << action_button(font, "+ Anchor") do
        name = next_unique("anchor", frame.anchors.keys.to_set)
        save.call(frame.copy_with(anchors: frame.anchors.merge({name => {0.5, 0.5}})))
      end
      tools << action_button(font, "+ Hitbox") do
        name = next_unique("hitbox", frame.hitboxes.keys.to_set)
        save.call(frame.copy_with(hitboxes: frame.hitboxes.merge({name => {0.25, 0.25, 0.5, 0.5}})))
      end
      card << tools
      shape_rows(card, font, frame.anchors, "Anchor", cb) { |points| save.call(frame.copy_with(anchors: points)) }
      shape_rows(card, font, frame.hitboxes, "Hitbox", cb) do |boxes|
        rules = frame.collisions.dup
        if old = (frame.hitboxes.keys - boxes.keys).first?
          removed = rules.delete(old)
          if (added = (boxes.keys - frame.hitboxes.keys).first?) && removed
            rules[added] = removed
          end
        end
        save.call(frame.copy_with(hitboxes: boxes, collisions: rules))
      end
      frame.hitboxes.each_key { |name| collision_controls(card, font, frame, name, save) }
    end

    private def collision_controls(card, font, frame, name, save)
      rule = frame.collisions.fetch(name, A::SpriteCollision.new)
      line = row(wrap: true)
      line << text_label(font, name)
      %w[box ellipse damage interaction vulnerability].each do |id|
        line << action_button(font, id.capitalize, variant: :quiet, marked: rule.shape == id || rule.category == id, test_id: "anim-contact:#{name}:#{id}") do
          edited = id.in?("box", "ellipse") ? rule.copy_with(shape: id) : rule.copy_with(category: id)
          save.call(frame.copy_with(collisions: frame.collisions.merge({name => edited})))
        end
      end
      card << line
    end

    private def shape_rows(card, font, shapes : T, title, cb, &submit : T ->) forall T
      shapes.each do |name, coords|
        header = row
        header << text_label(font, title, muted: true)
        header << input_field(font, name, width: 104_f32) do |text|
          edited = shapes.dup
          edited.delete(name)
          if edited.has_key?(text)
            cb.report.call(ArgumentError.new("Name already used"))
          else
            edited[text] = coords
            submit.call(edited)
          end
        end
        header << icon_button(AnimationIcons::CLOSE_X, "Remove #{name}", size: 22_f32) do
          edited = shapes.dup
          edited.delete(name)
          submit.call(edited)
        end
        card << header
        line = row(wrap: true)
        coords.each_with_index do |value, index|
          key = %w[X Y W H][index]
          line << text_label(font, key, muted: true)
          line << number_box(font, value, "anim-#{title}:#{name}:#{key}") do |number|
            updated = coords.map_with_index { |old, i| i == index ? number : old }
            submit.call(shapes.merge({name => updated}))
          end
        end
        card << line
      end
    end
  end
end
