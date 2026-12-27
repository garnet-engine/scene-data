require "uri"
require "digest/sha256"

module Garnet::Editor
  # Snapshot the user explicitly chose. Files are the selected source files
  # to link, while source_path identifies the origin of a text-only excerpt.
  record ModeAttachment, name : String, text : String,
    files : Array(String) = [] of String, source_path : String? = nil, target : String? = nil do
    def self.byte_anchor(range, text : String) : String
      "B#{range.begin}-#{range.end}-#{Digest::SHA256.hexdigest(text)}"
    end

    # The selected UTF-8 bytes must still be the same in the current draft.
    def self.resolve_bytes(anchor : String, source : String) : Tuple(Int32, Int32)?
      match = /\AB([0-9]{1,9})-([0-9]{1,9})-([0-9a-f]{64})\z/.match(anchor) || return
      first, last = match[1].to_i, match[2].to_i
      return unless first < last && last <= source.bytesize
      value = source.byte_slice(first, last - first)
      {first, last} if value.valid_encoding? && Digest::SHA256.hexdigest(value) == match[3]
    end

    # Keep logical identifiers separate even when they contain '/' or '#'.
    # A label can be shortened, translated or duplicated, never used as an ID.
    def self.link(mode : String, parts : Enumerable(String)) : String?
      path = parts.join("/") { |part| URI.encode_path_segment(part) }
      url = "garnet://#{mode}/#{path}"
      url if url.bytesize <= 4096
    end
  end
end
