require "./workspace"

module Garnet::Editor
  # Marker components for the editor's buttons, for its stylesheet: every
  # command button is a `Button`, and `Primary`, `Quiet` and `Danger` pick
  # a variant. A marked button (the current tool or mode) has `UI::Current`.
  struct Button < Garnet::Component
  end

  # :ditto:
  struct Primary < Garnet::Component
  end

  # :ditto:
  struct Quiet < Garnet::Component
  end

  # :ditto:
  struct Danger < Garnet::Component
  end

  class Workspace
    # The editor's look on top of `UI::StyleSheet.standard`: its buttons in
    # each variant and state. Projects can add a nested `UI::Styles` on an
    # editor panel, or replace this, to change it.
    def self.stylesheet : U::StyleSheet
      background, foreground, muted = THEME.color(:background), THEME.color(:foreground), THEME.color(:muted)
      primary, accent, border, danger = THEME.color(:primary), THEME.color(:accent), THEME.color(:border), THEME.color(:destructive)
      edge, ring = U::Border.new(1_f32, border), U::Border.new(1_f32, primary)
      U.stylesheet do
        rule ".Button" { |style| style.foreground(foreground).box(fill: background, radius: 4_f32, border: edge) }
        rule(".Button:hovered", &.box(fill: border, radius: 4_f32, border: edge))
        rule(".Button:pressed", &.box(fill: border, radius: 4_f32, border: edge))
        rule(".Button:focused", &.box(fill: background, radius: 4_f32, border: ring))
        rule(".Button:current", &.box(fill: accent, radius: 4_f32, border: ring))
        rule(".Button.Quiet", &.box(radius: 4_f32))
        rule(".Button.Quiet:hovered", &.box(fill: border, radius: 4_f32))
        rule(".Button.Quiet:pressed", &.box(fill: border, radius: 4_f32))
        rule(".Button.Quiet:focused", &.box(radius: 4_f32, border: ring))
        rule(".Button.Quiet:current", &.box(fill: accent, radius: 4_f32, border: ring))
        rule ".Button.Danger" { |style| style.foreground(danger).box(radius: 4_f32) }
        rule(".Button.Danger:hovered", &.box(fill: border, radius: 4_f32))
        rule ".Button.Primary" { |style| style.foreground(background).box(fill: primary, radius: 4_f32) }
        rule(".Button.Primary:pressed", &.box(fill: muted, radius: 4_f32))
        rule ".Button:disabled" { |style| style.foreground(muted).box(radius: 4_f32) }
      end
    end
  end
end
