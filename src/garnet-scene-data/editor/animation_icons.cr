require "garnet-vector"

module Garnet::Editor
  # Crisp 16x16 vector icons for the Animation authoring mode.
  # Combines clean stroked outlines with solid arrowheads, dots, and fills so
  # every glyph stays legible and immediately recognizable at 10-13 px inside
  # framed editor buttons.
  module AnimationIcons
    private alias Path = Garnet::Vector::Path
    private alias Stroke = Garnet::Vector::Stroke
    private alias Cap = Garnet::Vector::LineCap
    private alias Join = Garnet::Vector::LineJoin

    private def self.stroke(width : Float64 = 1.4, &block : Path::Builder ->) : Path
      raw = Path.build { |pen| block.call(pen) }
      Stroke.new(width: width, cap: Cap::Round, join: Join::Round).outline(raw, 0.2)
    end

    private def self.combine(*parts : Path) : Path
      Path.build do |pen|
        parts.each do |part|
          part.contours(0.15).each do |pts|
            next if pts.size < 2
            pen.move_to(pts[0][0], pts[0][1])
            pts[1..].each { |point| pen.line_to(point[0], point[1]) }
            pen.close
          end
        end
      end
    end

    private def self.diamond(pen : Path::Builder, cx : Float64, cy : Float64, r : Float64) : Nil
      pen.move_to(cx, cy - r)
      pen.line_to(cx + r, cy)
      pen.line_to(cx, cy + r)
      pen.line_to(cx - r, cy)
      pen.close
    end

    # One source branches to two output channels.
    DRIVER = combine(
      stroke(1.4) do |pen|
        pen.move_to(3, 8); pen.line_to(7, 8)
        pen.move_to(11, 4); pen.line_to(7, 4); pen.line_to(7, 12); pen.line_to(11, 12)
      end,
      Path.circle(3, 8, 2), Path.circle(12, 4, 2), Path.circle(12, 12, 2)
    )

    # --- Transport ------------------------------------------------------------

    PLAY = Path.build do |pen|
      pen.move_to(4.2, 2.6); pen.line_to(13.2, 8.0); pen.line_to(4.2, 13.4); pen.close
    end

    PAUSE = Path.build do |pen|
      pen.round_rect(3.2, 2.8, 3.4, 10.4, 0.8)
      pen.round_rect(9.4, 2.8, 3.4, 10.4, 0.8)
    end

    JUMP_START = Path.build do |pen|
      pen.round_rect(2.4, 3.0, 2.0, 10.0, 0.6)
      pen.move_to(13.4, 3.2); pen.line_to(5.6, 8.0); pen.line_to(13.4, 12.8); pen.close
    end

    JUMP_END = Path.build do |pen|
      pen.move_to(2.6, 3.2); pen.line_to(10.4, 8.0); pen.line_to(2.6, 12.8); pen.close
      pen.round_rect(11.6, 3.0, 2.0, 10.0, 0.6)
    end

    STEP_BACK = Path.build do |pen|
      pen.move_to(10.4, 3.4); pen.line_to(3.6, 8.0); pen.line_to(10.4, 12.6); pen.close
      pen.round_rect(11.6, 4.0, 1.8, 8.0, 0.6)
    end

    STEP_FORWARD = Path.build do |pen|
      pen.round_rect(2.6, 4.0, 1.8, 8.0, 0.6)
      pen.move_to(5.6, 3.4); pen.line_to(12.4, 8.0); pen.line_to(5.6, 12.6); pen.close
    end

    LOOP = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.6, 7.6); pen.line_to(2.6, 5.4); pen.curve_to(2.6, 4.3, 3.4, 3.8, 4.6, 3.8); pen.line_to(10.8, 3.8)
        pen.move_to(13.4, 8.4); pen.line_to(13.4, 10.6); pen.curve_to(13.4, 11.7, 12.6, 12.2, 11.4, 12.2); pen.line_to(5.2, 12.2)
      end,
      Path.build do |pen|
        pen.move_to(10.0, 1.6); pen.line_to(13.8, 3.8); pen.line_to(10.0, 6.0); pen.close
        pen.move_to(6.0, 10.0); pen.line_to(2.2, 12.2); pen.line_to(6.0, 14.4); pen.close
      end,
    )

    # Classic concentric record target: thin outer ring + solid center dot.
    RECORD = combine(
      stroke(1.3, &.circle(8.0, 8.0, 5.8)),
      Path.circle(8.0, 8.0, 3.1),
    )

    KEYFRAME = Path.build do |pen|
      diamond(pen, 8.0, 8.0, 5.6)
    end

    KEYFRAME_OUTLINE = stroke(1.5) do |pen|
      diamond(pen, 8.0, 8.0, 5.2)
    end

    # --- Gizmo & Stage --------------------------------------------------------

    # Horizontal operations followed by their vertical counterparts.
    ARRANGE = Array.new(8) do |index|
      axis = index % 4
      stroke(1.35) do |pen|
        line = ->(x1 : Int32, y1 : Int32, x2 : Int32, y2 : Int32) {
          if index < 4
            pen.move_to(x1, y1)
            pen.line_to(x2, y2)
          else
            pen.move_to(y1, x1)
            pen.line_to(y2, x2)
          end
        }
        if axis == 3
          {2, 8, 14}.each { |pos| line.call(pos, 3, pos, 13) }
          line.call(4, 8, 6, 8)
          line.call(10, 8, 12, 8)
        else
          pos = 2 + axis * 6
          line.call(pos, 1, pos, 15)
          line.call(2 + axis, 5, 12 + axis, 5)
          line.call(2 + axis * 3, 11, 8 + axis * 3, 11)
        end
      end
    end

    RESIZE_HORIZONTAL = stroke(1.5) do |pen|
      pen.move_to(2, 8)
      pen.line_to(14, 8)
      pen.move_to(5, 5)
      pen.line_to(2, 8)
      pen.line_to(5, 11)
      pen.move_to(11, 5)
      pen.line_to(14, 8)
      pen.line_to(11, 11)
    end

    MOVE = combine(
      stroke(1.3) do |pen|
        pen.move_to(8.0, 3.8); pen.line_to(8.0, 12.2)
        pen.move_to(3.8, 8.0); pen.line_to(12.2, 8.0)
      end,
      Path.build do |pen|
        pen.move_to(8.0, 1.4); pen.line_to(10.4, 4.4); pen.line_to(5.6, 4.4); pen.close
        pen.move_to(8.0, 14.6); pen.line_to(10.4, 11.6); pen.line_to(5.6, 11.6); pen.close
        pen.move_to(1.4, 8.0); pen.line_to(4.4, 5.6); pen.line_to(4.4, 10.4); pen.close
        pen.move_to(14.6, 8.0); pen.line_to(11.6, 5.6); pen.line_to(11.6, 10.4); pen.close
      end,
    )

    ROTATE = combine(
      stroke(1.5) do |pen|
        pen.move_to(12.6, 5.2)
        pen.curve_to(11.0, 2.2, 5.4, 2.0, 3.4, 5.2)
        pen.curve_to(1.8, 7.9, 3.0, 12.2, 6.6, 13.2)
        pen.curve_to(9.5, 14.0, 12.4, 12.4, 13.4, 9.6)
      end,
      Path.build do |pen|
        pen.move_to(14.0, 6.8); pen.line_to(9.6, 5.6); pen.line_to(13.2, 2.4); pen.close
      end,
    )

    # Small anchor box expanding diagonally toward an outer corner frame.
    SCALE = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.4, 6.2); pen.line_to(2.4, 2.4); pen.line_to(13.6, 2.4); pen.line_to(13.6, 13.6); pen.line_to(9.8, 13.6)
        pen.move_to(6.6, 9.4); pen.line_to(11.2, 4.8)
      end,
      Path.build do |pen|
        pen.round_rect(2.2, 9.2, 4.6, 4.6, 0.7)
        pen.move_to(12.2, 3.8); pen.line_to(8.4, 4.2); pen.line_to(11.8, 7.6); pen.close
      end,
    )

    WORLD_SPACE = stroke(1.25) do |pen|
      pen.circle(8.0, 8.0, 5.8)
      pen.move_to(2.2, 8.0); pen.line_to(13.8, 8.0)
      pen.move_to(8.0, 2.2); pen.curve_to(11.0, 4.8, 11.0, 11.2, 8.0, 13.8)
      pen.move_to(8.0, 2.2); pen.curve_to(5.0, 4.8, 5.0, 11.2, 8.0, 13.8)
    end

    LOCAL_SPACE = stroke(1.3) do |pen|
      pen.move_to(8.0, 2.0); pen.line_to(13.4, 5.0); pen.line_to(13.4, 11.0); pen.line_to(8.0, 14.0)
      pen.line_to(2.6, 11.0); pen.line_to(2.6, 5.0); pen.close
      pen.move_to(8.0, 8.0); pen.line_to(8.0, 14.0)
      pen.move_to(8.0, 8.0); pen.line_to(13.4, 5.0)
      pen.move_to(8.0, 8.0); pen.line_to(2.6, 5.0)
    end

    PICK_MODEL = combine(
      stroke(1.3) do |pen|
        pen.move_to(8.0, 2.0); pen.line_to(13.4, 5.0); pen.line_to(8.0, 8.0); pen.line_to(2.6, 5.0); pen.close
        pen.move_to(2.6, 5.0); pen.line_to(2.6, 11.0); pen.line_to(8.0, 14.0); pen.line_to(13.4, 11.0); pen.line_to(13.4, 5.0)
        pen.move_to(8.0, 8.0); pen.line_to(8.0, 14.0)
      end,
    )

    RESET = combine(
      stroke(1.5) do |pen|
        pen.move_to(3.8, 5.4)
        pen.curve_to(5.4, 2.4, 10.8, 2.4, 12.6, 5.6)
        pen.curve_to(14.0, 8.2, 12.6, 12.4, 9.2, 13.2)
        pen.curve_to(6.4, 13.8, 3.6, 12.2, 2.8, 9.6)
      end,
      Path.build do |pen|
        pen.move_to(2.2, 6.8); pen.line_to(6.6, 5.8); pen.line_to(3.0, 2.4); pen.close
      end,
    )

    # --- Unified Timeline & Curves --------------------------------------------

    # Horizontal timeline tracks with diamond keyframes.
    DOPESHEET = combine(
      stroke(1.2) do |pen|
        pen.move_to(1.8, 4.6); pen.line_to(14.2, 4.6)
        pen.move_to(1.8, 11.4); pen.line_to(14.2, 11.4)
      end,
      Path.build do |pen|
        diamond(pen, 5.2, 4.6, 2.3)
        diamond(pen, 11.4, 4.6, 2.3)
        diamond(pen, 8.2, 11.4, 2.3)
      end,
    )

    # Smooth S-curve with solid key dots at both endpoints.
    CURVES = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.4, 12.4); pen.curve_to(7.2, 12.4, 8.8, 3.6, 13.6, 3.6)
      end,
      Path.build do |pen|
        pen.circle(2.6, 12.4, 1.8)
        pen.circle(13.4, 3.6, 1.8)
      end,
    )

    PLUS = stroke(1.6) do |pen|
      pen.move_to(8.0, 2.8); pen.line_to(8.0, 13.2)
      pen.move_to(2.8, 8.0); pen.line_to(13.2, 8.0)
    end

    MINUS = stroke(1.6) do |pen|
      pen.move_to(2.8, 8.0); pen.line_to(13.2, 8.0)
    end

    CLOSE_X = stroke(1.6) do |pen|
      pen.move_to(3.6, 3.6); pen.line_to(12.4, 12.4)
      pen.move_to(12.4, 3.6); pen.line_to(3.6, 12.4)
    end

    ZOOM_IN = stroke(1.4) do |pen|
      pen.circle(6.8, 6.8, 4.6)
      pen.move_to(10.2, 10.2); pen.line_to(13.8, 13.8)
      pen.move_to(6.8, 4.6); pen.line_to(6.8, 9.0)
      pen.move_to(4.6, 6.8); pen.line_to(9.0, 6.8)
    end

    ZOOM_OUT = stroke(1.4) do |pen|
      pen.circle(6.8, 6.8, 4.6)
      pen.move_to(10.2, 10.2); pen.line_to(13.8, 13.8)
      pen.move_to(4.6, 6.8); pen.line_to(9.0, 6.8)
    end

    # Horseshoe magnet with distinct separated pole caps.
    SNAP = combine(
      stroke(1.9) do |pen|
        pen.move_to(4.2, 6.4); pen.line_to(4.2, 9.0)
        pen.curve_to(4.2, 13.4, 11.8, 13.4, 11.8, 9.0)
        pen.line_to(11.8, 6.4)
      end,
      Path.build do |pen|
        pen.round_rect(3.0, 2.2, 2.4, 2.4, 0.5)
        pen.round_rect(10.6, 2.2, 2.4, 2.4, 0.5)
      end,
    )

    # Ripple shift: vertical cut line pushing downstream clips rightward.
    RIPPLE = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.8, 2.6); pen.line_to(2.8, 13.4)
        pen.move_to(5.2, 8.0); pen.line_to(9.8, 8.0)
      end,
      Path.build do |pen|
        pen.move_to(13.4, 8.0); pen.line_to(9.2, 5.4); pen.line_to(9.2, 10.6); pen.close
        pen.round_rect(5.4, 2.8, 8.0, 2.0, 0.6)
        pen.round_rect(5.4, 11.2, 8.0, 2.0, 0.6)
      end,
    )

    FIT_ALL = stroke(1.4) do |pen|
      pen.move_to(2.2, 5.6); pen.line_to(2.2, 2.2); pen.line_to(5.6, 2.2)
      pen.move_to(10.4, 2.2); pen.line_to(13.8, 2.2); pen.line_to(13.8, 5.6)
      pen.move_to(13.8, 10.4); pen.line_to(13.8, 13.8); pen.line_to(10.4, 13.8)
      pen.move_to(5.6, 13.8); pen.line_to(2.2, 13.8); pen.line_to(2.2, 10.4)
      pen.rect(5.8, 5.8, 4.4, 4.4)
    end

    FIT_SEL = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.2, 5.6); pen.line_to(2.2, 2.2); pen.line_to(5.6, 2.2)
        pen.move_to(10.4, 2.2); pen.line_to(13.8, 2.2); pen.line_to(13.8, 5.6)
        pen.move_to(13.8, 10.4); pen.line_to(13.8, 13.8); pen.line_to(10.4, 13.8)
        pen.move_to(5.6, 13.8); pen.line_to(2.2, 13.8); pen.line_to(2.2, 10.4)
      end,
      Path.build { |pen| diamond(pen, 8.0, 8.0, 2.8) },
    )

    # Marker flag with previous / next chevron.
    MARKER_PREV = combine(
      Path.build do |pen|
        pen.move_to(8.8, 2.6); pen.line_to(13.6, 2.6); pen.line_to(13.6, 9.0)
        pen.line_to(11.2, 12.6); pen.line_to(8.8, 9.0); pen.close
        pen.move_to(2.2, 8.0); pen.line_to(6.8, 4.6); pen.line_to(6.8, 11.4); pen.close
      end,
    )

    MARKER_NEXT = combine(
      Path.build do |pen|
        pen.move_to(2.4, 2.6); pen.line_to(7.2, 2.6); pen.line_to(7.2, 9.0)
        pen.line_to(4.8, 12.6); pen.line_to(2.4, 9.0); pen.close
        pen.move_to(13.8, 8.0); pen.line_to(9.2, 4.6); pen.line_to(9.2, 11.4); pen.close
      end,
    )

    # --- Interpolation & Handle Icons -----------------------------------------

    INTERP_STEP = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.4, 12.2); pen.line_to(8.2, 12.2); pen.line_to(8.2, 3.8); pen.line_to(13.6, 3.8)
      end,
      Path.build do |pen|
        pen.circle(2.6, 12.2, 1.6)
        pen.circle(13.4, 3.8, 1.6)
      end,
    )

    INTERP_LINEAR = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.6, 12.4); pen.line_to(13.4, 3.6)
      end,
      Path.build do |pen|
        pen.circle(2.6, 12.4, 1.6)
        pen.circle(13.4, 3.6, 1.6)
      end,
    )

    INTERP_BEZIER = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.4, 12.4); pen.curve_to(8.4, 12.4, 7.6, 3.6, 13.6, 3.6)
      end,
      Path.build do |pen|
        pen.circle(2.6, 12.4, 1.6)
        pen.circle(13.4, 3.6, 1.6)
      end,
    )

    HANDLE_AUTO = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.2, 12.2); pen.curve_to(4.6, 4.2, 11.4, 4.2, 13.8, 12.2)
      end,
      Path.circle(8.0, 5.8, 2.0),
    )

    HANDLE_FLAT = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.4, 8.0); pen.line_to(13.6, 8.0)
      end,
      Path.build do |pen|
        pen.circle(2.4, 8.0, 1.3)
        diamond(pen, 8.0, 8.0, 2.3)
        pen.circle(13.6, 8.0, 1.3)
      end,
    )

    HANDLE_STRAIGHT = combine(
      stroke(1.4) do |pen|
        pen.move_to(2.4, 12.4); pen.line_to(8.0, 4.2); pen.line_to(13.6, 12.4)
      end,
      Path.build { |pen| diamond(pen, 8.0, 4.4, 2.1) },
    )

    HANDLE_ALIGNED = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.6, 11.8); pen.line_to(13.4, 4.2)
      end,
      Path.build do |pen|
        pen.circle(2.6, 11.8, 1.5)
        diamond(pen, 8.0, 8.0, 2.2)
        pen.circle(13.4, 4.2, 1.5)
      end,
    )

    HANDLE_FREE = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.6, 4.8); pen.line_to(8.0, 11.2); pen.line_to(13.4, 4.0)
      end,
      Path.build do |pen|
        pen.circle(2.6, 4.8, 1.5)
        diamond(pen, 8.0, 11.2, 2.2)
        pen.circle(13.4, 4.0, 1.5)
      end,
    )

    # --- Hierarchy & State Machine --------------------------------------------

    STATE_MACHINE = combine(
      stroke(1.3) do |pen|
        pen.round_rect(1.8, 2.6, 5.2, 4.2, 1.0)
        pen.round_rect(9.0, 9.2, 5.2, 4.2, 1.0)
        pen.move_to(7.0, 4.7); pen.curve_to(10.8, 4.7, 7.2, 11.3, 9.0, 11.3)
      end,
      Path.build do |pen|
        pen.move_to(9.8, 11.3); pen.line_to(6.8, 9.8); pen.line_to(6.8, 12.8); pen.close
      end,
    )

    CLIP_ASSET = combine(
      stroke(1.3) do |pen|
        pen.round_rect(2.2, 2.8, 11.6, 10.4, 1.2)
        pen.move_to(2.2, 6.0); pen.line_to(13.8, 6.0)
        pen.move_to(5.8, 2.8); pen.line_to(5.8, 6.0)
        pen.move_to(10.2, 2.8); pen.line_to(10.2, 6.0)
      end,
      Path.build { |pen| diamond(pen, 8.0, 9.6, 2.1) },
    )

    PARAMETERS = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.2, 4.2); pen.line_to(13.8, 4.2)
        pen.move_to(2.2, 8.0); pen.line_to(13.8, 8.0)
        pen.move_to(2.2, 11.8); pen.line_to(13.8, 11.8)
      end,
      Path.build do |pen|
        pen.circle(5.8, 4.2, 1.7)
        pen.circle(10.8, 8.0, 1.7)
        pen.circle(4.8, 11.8, 1.7)
      end,
    )

    CHEVRON_DOWN = stroke(1.7) do |pen|
      pen.move_to(3.6, 5.8); pen.line_to(8.0, 10.4); pen.line_to(12.4, 5.8)
    end

    CHEVRON_RIGHT = stroke(1.7) do |pen|
      pen.move_to(5.8, 3.6); pen.line_to(10.4, 8.0); pen.line_to(5.8, 12.4)
    end

    BLEND_1D = combine(
      stroke(1.3) do |pen|
        pen.move_to(2.4, 8.0); pen.line_to(13.6, 8.0)
      end,
      Path.build do |pen|
        pen.circle(3.0, 8.0, 1.8)
        diamond(pen, 8.0, 8.0, 2.5)
        pen.circle(13.0, 8.0, 1.8)
      end,
    )

    BLEND_2D = combine(
      stroke(1.2) do |pen|
        pen.round_rect(2.2, 2.2, 11.6, 11.6, 1.0)
        pen.move_to(8.0, 2.2); pen.line_to(8.0, 13.8)
        pen.move_to(2.2, 8.0); pen.line_to(13.8, 8.0)
      end,
      Path.build do |pen|
        pen.circle(5.2, 5.2, 1.5)
        pen.circle(11.0, 5.4, 1.5)
        pen.circle(10.6, 10.8, 1.5)
      end,
    )
  end
end
