require "./sound_true_peak"
require "kino-dsp/loudness_meter"

module Garnet::Editor
  alias SoundLoudness = Kino::DSP::LoudnessMeter
end
