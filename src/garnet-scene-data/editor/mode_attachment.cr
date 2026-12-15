require "uri"

module Garnet::Editor
  # Snapshot the user explicitly chose. Files are the selected source files
  # to link, while source_path identifies the origin of a text-only excerpt.
  record ModeAttachment, name : String, text : String,
    files : Array(String) = [] of String, source_path : String? = nil, target : String? = nil do
    # Keep logical identifiers separate even when they contain '/' or '#'.
    # A label can be shortened, translated or duplicated, never used as an ID.
    def self.link(mode : String, parts : Enumerable(String)) : String?
      path = parts.join("/") { |part| URI.encode_path_segment(part) }
      url = "garnet://#{mode}/#{path}"
      url if url.bytesize <= 4096
    end
  end
end
