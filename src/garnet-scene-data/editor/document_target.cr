require "garnet-ui"
require "./session"

module Garnet::Editor
  # A `UI::Target` for a value inside an editable asset document
  # (`SceneData::AssetDocument`: a data table, a material, any registered
  # kind) open in a `ProjectSession`, so a widget in the editor's UI World
  # shows and edits a document that Preview, the material library or a
  # sandbox stage draw in another World:
  #
  # ```
  # cutoff = DocumentTarget.data_number(session, "mat.crate", "cutoff")
  # UI.build(inspector, font) { |gui| gui.slider(minimum: 0, maximum: 1, bind: cutoff) }
  # ```
  #
  # **Reads** take the document's `revision` (mixed with which document
  # object is open, so a reload counts as a change): an unchanged document
  # costs a lookup and no read, which is what keeps `ui.bindings` cheap.
  #
  # **Writes** never touch the document directly. They go through
  # `ProjectSession#transact`, the document's undoable edit path, so they
  # are validated, recorded in the document's history and the session's
  # transactions, and undone by Undo like any edit; an undo then shows in
  # the widget on the next sync. With *gesture*, writes made while it
  # holds (a slider being dragged) collapse into one undo step: each write
  # of the same gesture replaces the previous one when it is still the
  # newest transaction.
  class DocumentTarget(T)
    include UI::Target(T)
    getter session : ProjectSession
    # The document's asset reference (or anything `ProjectSession#document` takes).
    getter document : String
    getter label : String
    @subject : SceneData::AssetDocument? = nil
    @epoch = 0_u64
    @gesture : GestureHistory

    # *read* returns the value from the document; *operations* returns the
    # document kind's JSON operations that store a value. *gesture*, when
    # given, says whether the user is still in one continuous edit.
    def initialize(@session : ProjectSession, @document : String, *, @read : Proc(SceneData::AssetDocument, T),
                   @operations : Proc(T, Array(JSON::Any)), @label : String = "Edit #{@document}",
                   gesture_held : Proc(Bool)? = nil)
      @gesture = GestureHistory.new(@session, gesture_held)
    end

    # A target for the value at *path* in the document's JSON tree (object
    # keys and array indexes), decoded by *decode* (which gets nil when the
    # path is absent); *operations* stores a value.
    def self.path(session : ProjectSession, document : String, path : Array(String | Int32), *,
                  decode : Proc(JSON::Any?, T), operations : Proc(T, Array(JSON::Any)),
                  label : String = "Edit #{document}", gesture : Proc(Bool)? = nil) : self
      new(session, document, read: ->(doc : SceneData::AssetDocument) { decode.call(DocumentTarget.dig(doc.tree, path)) },
        operations: operations, label: label, gesture_held: gesture)
    end

    # A target for field *key* of a data document (`"data"` or
    # `"material"`), in *row* for a table. Reading decodes the authored
    # value, or nil when the field isn't set; writing `set`s it.
    def self.data_field(session : ProjectSession, document : String, key : String, *, row : String? = nil,
                        decode : Proc(JSON::Any?, T), encode : Proc(T, JSON::Any),
                        label : String = "Edit #{key}", gesture : Proc(Bool)? = nil) : self
      read = ->(doc : SceneData::AssetDocument) do
        data = doc.as?(SceneData::DataDocument) || raise ArgumentError.new("#{document} is not a data document")
        decode.call(data.values(row)[key]?)
      end
      operations = ->(value : T) do
        operation = {"op" => JSON::Any.new("set"), "key" => JSON::Any.new(key), "value" => encode.call(value)}
        row.try { |id| operation["row"] = JSON::Any.new(id) }
        [JSON::Any.new(operation)]
      end
      new(session, document, read: read, operations: operations, label: label, gesture_held: gesture)
    end

    # A number field of a data document as a `Float32` (for a slider's
    # `Amount`); an unset field reads as *fallback*'s result.
    def self.data_number(session : ProjectSession, document : String, key : String, *, row : String? = nil,
                         fallback : Proc(Float32) = -> { 0_f32 }, label : String = "Edit #{key}",
                         gesture : Proc(Bool)? = nil) : DocumentTarget(Float32)
      DocumentTarget(Float32).data_field(session, document, key, row: row, label: label, gesture: gesture,
        decode: ->(raw : JSON::Any?) { raw.try { |value| value.as_f?.try(&.to_f32) || value.as_i64?.try(&.to_f32) } || fallback.call },
        encode: ->(value : Float32) { JSON::Any.new(value.to_f64.round(6)) })
    end

    # A boolean field of a data document (for a checkbox's `Checked`); an
    # unset field reads as *fallback*'s result.
    def self.data_flag(session : ProjectSession, document : String, key : String, *, row : String? = nil,
                       fallback : Proc(Bool) = -> { false }, label : String = "Edit #{key}") : DocumentTarget(Bool)
      DocumentTarget(Bool).data_field(session, document, key, row: row, label: label,
        decode: ->(raw : JSON::Any?) do
          flag = raw.try(&.as_bool?)
          flag.nil? ? fallback.call : flag
        end,
        encode: ->(value : Bool) { JSON::Any.new(value) })
    end

    # The value at *path* in *tree*, or nil.
    def self.dig(tree : JSON::Any, path : Array(String | Int32)) : JSON::Any?
      path.reduce(tree.as(JSON::Any?)) do |node, step|
        case step
        in String then node.try(&.as_h?).try(&.[step]?)
        in Int32  then node.try(&.as_a?).try(&.[step]?)
        end
      end
    end

    # The open document, opening it if needed.
    def asset_document : SceneData::AssetDocument
      @session.document(@document).asset_document
    end

    def revision : UInt64?
      @gesture.track
      current = asset_document
      unless current.same?(@subject)
        @subject = current
        @epoch &+= 1
      end
      (@epoch &* 0x9E3779B97F4A7C15_u64) ^ current.revision
    end

    def read : T
      @read.call(asset_document)
    end

    def writable? : Bool
      true
    end

    # Stores *value* through `ProjectSession#transact` as one undoable edit
    # (or in place of this gesture's previous one).
    def write(value : T) : Nil
      @gesture.transact(@label, [TransactionPart.new(@document, @operations.call(value))])
    end
  end

  # A `UI::Target` for one value across several editable asset documents
  # of the same kind, such as one import setting of every selected asset:
  # it reads the first document's value, `#mixed?` says whether the others
  # differ, and a write stores the value in every document as **one**
  # `ProjectSession#transact` transaction, so a single Undo reverts it
  # everywhere. *gesture* collapses a drag's writes as in `DocumentTarget`.
  #
  # ```
  # sidecars = selection.map { |guid| session.sidecar_reference(guid) }
  # target = DocumentsTarget(Bool).path(session, sidecars, ["mipmaps"],
  #   decode: ->(raw : JSON::Any?) { raw.try(&.as_bool?) || false },
  #   operations: ->(value : Bool) { [JSON.parse({op: "set", key: "mipmaps", value: value}.to_json)] })
  # target.mixed? # => true while the selection disagrees
  # ```
  class DocumentsTarget(T)
    include UI::Target(T)
    getter session : ProjectSession
    # The documents' asset references.
    getter documents : Array(String)
    getter label : String
    @gesture : GestureHistory
    @subjects = [] of SceneData::AssetDocument
    @epoch = 0_u64

    # *read* returns one document's value; *operations* returns the JSON
    # operations that store a value in one document.
    def initialize(@session : ProjectSession, @documents : Array(String), *, @read : Proc(SceneData::AssetDocument, T),
                   @operations : Proc(T, Array(JSON::Any)), @label : String = "Edit #{@documents.size} documents",
                   gesture_held : Proc(Bool)? = nil)
      raise ArgumentError.new("DocumentsTarget needs at least one document") if @documents.empty?
      @gesture = GestureHistory.new(@session, gesture_held)
    end

    # A target for the value at *path* in each document's JSON tree (see
    # `DocumentTarget.path`).
    def self.path(session : ProjectSession, documents : Array(String), path : Array(String | Int32), *,
                  decode : Proc(JSON::Any?, T), operations : Proc(T, Array(JSON::Any)),
                  label : String = "Edit #{documents.size} documents", gesture : Proc(Bool)? = nil) : self
      new(session, documents, read: ->(doc : SceneData::AssetDocument) { decode.call(DocumentTarget.dig(doc.tree, path)) },
        operations: operations, label: label, gesture_held: gesture)
    end

    # The open documents, opening them if needed.
    def asset_documents : Array(SceneData::AssetDocument)
      @documents.map { |reference| @session.document(reference).asset_document }
    end

    def revision : UInt64?
      @gesture.track
      current = asset_documents
      unless current.size == @subjects.size && current.zip(@subjects).all? { |(now, before)| now.same?(before) }
        @subjects = current
        @epoch &+= 1
      end
      current.reduce(@epoch &* 0x9E3779B97F4A7C15_u64) { |hash, document| (hash &* 31_u64) &+ document.revision }
    end

    # The first document's value.
    def read : T
      @read.call(asset_documents.first)
    end

    # Each document's value, in order.
    def values : Array(T)
      asset_documents.map { |document| @read.call(document) }
    end

    # Whether the documents hold different values.
    def mixed? : Bool
      values.uniq!.size > 1
    end

    def writable? : Bool
      true
    end

    # Stores *value* in every document as one undoable transaction (or in
    # place of this gesture's previous one).
    def write(value : T) : Nil
      operations = @operations.call(value)
      @gesture.transact(@label, @documents.map { |reference| TransactionPart.new(reference, operations) })
    end
  end

  # The undo collapsing `DocumentTarget` and `DocumentsTarget` share: while
  # *held* says a gesture (a slider drag) continues, each transaction
  # replaces the gesture's previous one when that is still the newest.
  class GestureHistory
    @last : Transaction? = nil
    @gesture = 0_u64
    @last_gesture : UInt64? = nil
    @held = false
    @closing = false

    def initialize(@session : ProjectSession, @gesture_held : Proc(Bool)?)
    end

    # Runs *parts* as one transaction labelled *label*, first undoing this
    # gesture's previous transaction when it is still the newest.
    def transact(label : String, parts : Array(TransactionPart)) : Transaction
      history = @session.transactions
      if (last = @last) && @gesture_held && (@held || @closing) && @last_gesture == @gesture &&
         history.last_undo.same?(last) && history.current?(last)
        history.undo
      end
      transaction = @session.transact(label, parts)
      @last = transaction
      @last_gesture = @gesture
      close if @closing
      transaction
    end

    # Notes when the gesture starts and ends. `UI::ValueSync` asks for the
    # revision before it writes, so the write that follows a release still
    # joins the gesture; a release with no write ends it on the next sync.
    def track : Nil
      held = @gesture_held.try(&.call) || false
      close if @closing
      @gesture &+= 1 if held && !@held
      @closing = true if @held && !held
      @held = held
    end

    private def close : Nil
      @gesture &+= 1
      @closing = false
    end
  end
end
