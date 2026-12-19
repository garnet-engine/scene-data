module Garnet::Editor
  # Prefer literal matches. Only infer a pair when both skeletons have a
  # single candidate, and keep the side as part of the normalized name.
  record RetargetProfile, source : String, target : String, mapping : Hash(String, String),
    mirror : Bool = false, distance : Float32 = 1_f32 do
    include JSON::Serializable

    private def self.token(name)
      leaf = name.split(/[|:]/).last.downcase.sub(/^mixamorig\d*/, "")
      base = leaf.gsub(/[^a-z0-9]/, "")
      if side = leaf.match(/[._ -]([lr])$/)
        return side[1] + base.rchop
      end
      if side = base.match(/(left|right)$/)
        return side[1][0].to_s + base.rchop(side[1])
      end
      base.sub(/^left/, "l").sub(/^right/, "r")
    end

    def self.match(from, to)
      destinations = to.group_by { |name| token(name) }
      pairs = {} of String => String
      from.group_by { |name| token(name) }.each do |key, names|
        candidates = destinations[key]? || next
        names.each { |name| pairs[name] = name if candidates.includes?(name) }
        next if key.empty? || names.size != 1 || candidates.size != 1
        pairs[names.first] = candidates.first
      end
      pairs
    end

    def transfer(pose : Model::Pose, rig : Model::RigMotion)
      raise ArgumentError.new("Map a joint before transferring motion") if mapping.empty?
      Model::RigPose.capture(pose, mapping.keys.to_set).apply(rig.asset, mapping: mapping, mirror: mirror, distance: distance)
    end

    def bake(from, to, clip)
      raise ArgumentError.new("Choose a shorter range before baking this skeleton") if clip.duration * clip.frame_rate * to.joints.size > 500_000
      from.bake(clip, destination: to) { |pose| transfer(pose, to) }
    end
  end

  class AnimationMode
    getter comparison : AnimationPreview?
    getter profile : RetargetProfile?
    @comparison_view : Entity?
    @retarget_name = "Default"
    @baked_ref : String?
    @baked_target : String?

    def stop_comparison
      @comparison_view.try &.kill!
      @comparison_view = nil
      @comparison.try &.close(context)
      @comparison = nil
      @profile = nil
      @ui_revision &+= 1
    end

    private def target_rig(reference)
      context.workspace.animation_library.rig?(reference) || raise ArgumentError.new("No skeleton for #{reference}")
    end

    def compare_skeleton(reference : String, saved : RetargetProfile? = nil)
      source = @preview.model_asset || raise ArgumentError.new("Select a source model")
      from = target_rig(source)
      to = target_rig(reference)
      pair = saved || RetargetProfile.new(source, reference, RetargetProfile.match(from.joints.keys, to.joints.keys))
      raise ArgumentError.new("Profile belongs to a different skeleton") unless pair.source == source && pair.target == reference
      pair.transfer(from.rest, to) if saved
      slot = @stage_slot || raise ArgumentError.new("Open the preview first")
      other = AnimationPreview.new
      other.model_asset = reference
      stage = other.ensure_stage(context) || raise ArgumentError.new("Preview unavailable")
      view = context.sandbox_view(stage)
      stop_comparison
      @comparison = other
      @profile = pair
      view << U::Semantics.new(:image, "Retargeted motion · #{reference}", test_id: "anim-retarget-view")
      @comparison_view = view
      slot << view
      @rig_error = nil
      @ui_revision &+= 1
    rescue error : Exception
      other.close(context) if other && !@comparison.same?(other)
      @rig_error = error.message
      @ui_revision &+= 1
    end

    private def tick_comparison(clip)
      other = @comparison || return
      pair = @profile || return
      subject = other.stage.try(&.instance).try(&.[AnimationPreview::SUBJECT_ID]?) || return
      rig = target_rig(pair.target)
      source = @preview.rig.pose || target_rig(pair.source).pose(clip, @playhead.time)
      pose = pair.mapping.empty? ? rig.rest : pair.transfer(source, rig)
      diagnostics = [] of String
      other.rig.preview_pose(subject, context.workspace.animation_library, pose, diagnostics)
      other.fit_subject
      raise ArgumentError.new(diagnostics.first) unless diagnostics.empty?
    rescue error : Exception
      return if @rig_error == error.message
      @rig_error = error.message
      @ui_revision &+= 1
    end

    private def profiles
      context.setting("animation", "profiles").try(&.as_h?).try(&.dup) || {} of String => JSON::Any
    end

    def save_profile(name)
      pair = @profile || return
      raise ArgumentError.new("Name this profile") if name.strip.empty?
      pair.transfer(target_rig(pair.source).rest, target_rig(pair.target))
      all = profiles
      all[name.strip] = JSON.parse(pair.to_json)
      context.settings["animation", "profiles"] = JSON::Any.new(all)
      @ui_revision &+= 1
    rescue error : Exception
      @rig_error = error.message
      @ui_revision &+= 1
    end

    def load_profile(name)
      pair = RetargetProfile.from_json(profiles[name].to_json)
      @retarget_name = name
      compare_skeleton(pair.target, pair)
    rescue error : Exception
      @rig_error = error.message
      @ui_revision &+= 1
    end

    def bake_comparison
      pair = @profile || return
      session = context.session || return
      doc = active_clip_doc || return
      raise ArgumentError.new("Wait for asset import to finish") if session.refreshing?
      raise ArgumentError.new("Save the source clip before baking") if active_file.try(&.dirty?)
      motion = pair.bake(target_rig(pair.source), target_rig(pair.target), doc.clip)
      name, path = next_asset_path(session, "animations", "retargeted", ".anim.json")
      id = "anim.#{name}"
      session.create_document(id, D::AnimClipDocument::KIND, path, {"source_clip" => motion.with(name: name).to_json_any})
      @pending_open_ref = @baked_ref = id
      @baked_target = pair.target
      @pending_open_kind = D::AnimClipDocument::KIND
      @ui_revision &+= 1
    rescue error : Exception
      @rig_error = error.message
      @ui_revision &+= 1
    end

    private def compare_controls(card, font, cb, rig)
      card << UIHelp.action_button(font, "Compare model…", test_id: "anim-compare-model") do
        context.pick_asset("Compare skeleton", kinds: ["model"]) { |id| compare_skeleton(id) }
      end
      profiles.each do |name, data|
        next unless data["source"]? == @preview.model_asset
        row = UIHelp.row
        row << UIHelp.action_button(font, "Load · #{name}", variant: :quiet) { load_profile(name) }
        row << UIHelp.icon_button(Icons::CLOSE_X, "Remove profile #{name}", size: 20_f32) do
          saved = profiles
          saved.delete(name)
          context.settings["animation", "profiles"] = JSON::Any.new(saved)
          @ui_revision &+= 1
        end
        card << row
      end
      pair = @profile || return
      card << UIHelp.text_label(font, "#{pair.target} · #{pair.mapping.size}/#{rig.joints.size} mapped")
      line = UIHelp.row
      line << UIHelp.action_button(font, "Auto match") { compare_skeleton(pair.target) }
      line << UIHelp.action_button(font, "Close") { stop_comparison }
      card << line
      line = UIHelp.row
      line << UIHelp.action_button(font, pair.mirror ? "Mirror on" : "Mirror off") do
        @profile = pair.copy_with(mirror: !pair.mirror)
        @ui_revision &+= 1
      end
      line << UIHelp.text_label(font, "Scale")
      line << UIHelp.input_field(font, pair.distance.to_s, width: 58_f32) do |text|
        scale = text.to_f32?
        if scale && scale.finite? && scale >= 0
          @profile = pair.copy_with(distance: scale)
          @rig_error = nil
        else
          @rig_error = "Scale must be finite and nonnegative"
        end
        @ui_revision &+= 1
      end
      card << line
      line = UIHelp.row
      line << UIHelp.input_field(font, @retarget_name, width: 115_f32) { |text| @retarget_name = text }
      line << UIHelp.action_button(font, "Save profile") { save_profile(@retarget_name) }
      card << line
      if active_file.try(&.dirty?)
        card << UIHelp.action_button(font, "Save source and bake new clip", enabled: !pair.mapping.empty?) { bake_comparison if save }
      else
        card << UIHelp.action_button(font, "Bake mapped joints to new clip", enabled: !pair.mapping.empty?) { bake_comparison }
      end
      card << UIHelp.text_label(font, "Target names · clear to skip", muted: true)
      UIHelp.inspector_page(card, font, "joint mapping", rig.joints.keys, cb, &.to_s).each do |name|
        line = UIHelp.row
        line << UIHelp.flex_label(font, name)
        line << UIHelp.input_field(font, pair.mapping[name]? || "", width: 118_f32, placeholder: "Unmapped") do |text|
          update_mapping(name, text.strip)
        end
        card << line
      end
    end

    private def update_mapping(name, text)
      pair = @profile || return
      mapping = pair.mapping.dup
      mapping.delete(name)
      unless text.empty?
        raise ArgumentError.new("Unknown target #{text}") unless target_rig(pair.target).joints.has_key?(text)
        raise ArgumentError.new("#{text} already mapped") if mapping.has_value?(text)
        mapping[name] = text
      end
      @profile = pair.copy_with(mapping: mapping)
      @rig_error = nil
      @ui_revision &+= 1
    rescue error : Exception
      @rig_error = error.message
      @ui_revision &+= 1
    end
  end
end
