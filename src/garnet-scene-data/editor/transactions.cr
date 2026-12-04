require "json"
require "./project"

module Garnet::Editor
  # One document's operations in a multi-document transaction: the asset
  # reference of a scene or a registered editable asset, its JSON
  # operations (scene operations for a scene, the kind's own otherwise), and
  # optionally the revision it must still be at.
  record TransactionPart, document : String, operations : Array(JSON::Any), revision : UInt64? = nil do
    # Parses `{"document": ID, "operations": [...], "revision": N}`; *index*
    # names the part in errors.
    def self.parse(value : JSON::Any, index : Int32 = 0) : self
      object = value.as_h? || raise SceneData::Error.new("Transaction part #{index} must be an object", code: "invalid_json", path: "documents.#{index}")
      document = object["document"]?.try(&.as_s?) ||
                 raise SceneData::Error.new("Transaction part #{index} needs a document id", code: "missing_property", path: "documents.#{index}.document")
      operations = object["operations"]?.try(&.as_a?) ||
                   raise SceneData::Error.new("Transaction part #{index} needs an operations array", code: "missing_property", path: "documents.#{index}.operations")
      revision = object["revision"]?.try do |raw|
        raw.as_i64?.try { |number| number.to_u64 if number >= 0 } ||
          raise SceneData::Error.new("revision must be a non-negative integer", code: "invalid_value", path: "documents.#{index}.revision", actual: SceneData::Error.describe(raw))
      end
      new(document, operations, revision)
    end

    # Parses a batch: `{"label": ..., "documents": [part, ...]}` or a bare
    # array of parts. Returns the label (nil when absent) and the parts.
    def self.parse_batch(value : JSON::Any) : {String?, Array(TransactionPart)}
      label = nil.as(String?)
      list = value.as_a? || begin
        object = value.as_h? || raise SceneData::Error.new("A transaction is an object or an array of parts", code: "invalid_json")
        label = object["label"]?.try(&.as_s?)
        object["documents"]?.try(&.as_a?) || raise SceneData::Error.new("A transaction needs a documents array", code: "missing_property", path: "documents")
      end
      {label, list.map_with_index { |part, index| parse(part, index) }}
    end
  end

  # A document a transaction edits: a scene or any `SceneData::AssetDocument`.
  abstract class TransactionTarget
    # The asset reference.
    abstract def reference : String
    abstract def kind : String
    abstract def revision : UInt64
    # The live document object, which identifies the target across lookups.
    abstract def subject : Reference
    # Applies *operations* to a scratch copy and returns its resulting
    # tree; raises as `#apply` would, leaving the document untouched.
    abstract def check(operations : Array(JSON::Any)) : JSON::Any
    # Applies *operations* as one undoable edit; returns the inverse operations.
    abstract def apply(operations : Array(JSON::Any)) : Array(JSON::Any)
    abstract def undo : Bool
    abstract def redo : Bool
    abstract def tree : JSON::Any
  end

  # A scene in a transaction.
  class SceneTarget < TransactionTarget
    getter file : SceneFile

    def initialize(@file : SceneFile)
    end

    def reference : String
      @file.reference
    end

    def kind : String
      "scene"
    end

    def revision : UInt64
      @file.document.revision
    end

    def subject : Reference
      @file.document
    end

    def check(operations : Array(JSON::Any)) : JSON::Any
      parsed = operations.map { |item| SceneData::Operation.parse(item) }
      scratch = SceneData::Document.new(@file.document.registry, @file.document.to_json)
      begin
        scratch.apply(parsed)
        scratch.tree
      ensure
        scratch.preview.root.kill! unless scratch.preview.root.dead?
      end
    end

    def apply(operations : Array(JSON::Any)) : Array(JSON::Any)
      parsed = operations.map { |item| SceneData::Operation.parse(item) }
      JSON.parse(@file.document.apply(parsed).to_json).as_a
    end

    def undo : Bool
      @file.document.undo
    end

    def redo : Bool
      @file.document.redo
    end

    def tree : JSON::Any
      @file.document.tree
    end
  end

  # An editable asset document in a transaction.
  class AssetTarget < TransactionTarget
    getter file : EditableFile

    def initialize(@file : EditableFile, @type : SceneData::DocumentType, @registry : SceneData::Registry)
    end

    def reference : String
      @file.reference
    end

    def kind : String
      @file.kind
    end

    def revision : UInt64
      @file.asset_document.revision
    end

    def subject : Reference
      @file.asset_document
    end

    def check(operations : Array(JSON::Any)) : JSON::Any
      scratch = @type.open(@registry, @file.asset_document.tree)
      scratch.apply_json(operations)
      scratch.tree
    end

    def apply(operations : Array(JSON::Any)) : Array(JSON::Any)
      @file.asset_document.apply_json(operations)
    end

    def undo : Bool
      @file.asset_document.undo
    end

    def redo : Bool
      @file.asset_document.redo
    end

    def tree : JSON::Any
      @file.asset_document.tree
    end
  end

  # One undo step that spans several documents (see `ProjectSession#transact`).
  #
  # Each document's own history also holds its part, so undoing in one
  # document's mode undoes only that part. The transaction as a whole stays
  # undoable while every document is still the same open object, with the
  # contents the session's own transactions, undos and redos last left it
  # at (an outside edit that was itself undone doesn't count); afterwards
  # each part is undone in its own document.
  class Transaction
    # One document's part: its target, the revision the transaction (or
    # its last undo or redo) left it at, and the document's tree without
    # and with the part, which tell whether an undo or redo stepped the
    # document's own history through this part.
    class Step
      getter target : TransactionTarget
      getter inverse : Array(JSON::Any)
      property revision : UInt64
      getter before : JSON::Any
      getter after : JSON::Any

      def initialize(@target : TransactionTarget, @inverse : Array(JSON::Any), @revision : UInt64,
                     @before : JSON::Any, @after : JSON::Any)
      end
    end

    getter id : UInt64
    getter label : String
    getter steps : Array(Step)

    def initialize(@id : UInt64, @label : String, @steps : Array(Step))
    end

    # The references of the documents it edited, in order.
    def documents : Array(String)
      @steps.map(&.target.reference)
    end

    def includes?(reference : String?) : Bool
      !reference.nil? && documents.includes?(reference)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", @id
        json.field "label", @label
        json.field "documents" do
          json.array do
            @steps.each do |step|
              json.object do
                json.field "document", step.target.reference
                json.field "kind", step.target.kind
                json.field "revision", step.revision
                json.field "inverse", step.inverse
              end
            end
          end
        end
      end
    end
  end

  # The multi-document transactions of a session, newest last, with their
  # own undo and redo stacks beside each document's history.
  #
  # Undoing or redoing a transaction raises each document's revision, so
  # the history tells its own steps apart from other edits by tracking each
  # document it touched: the revision and tree it left the document at, and
  # which of its transactions sit on top of the document's own undo and
  # redo stacks.
  #
  # A document at another revision changed outside the session (an edit, or
  # the document's own Undo). When its tree is still the one the session
  # left, the outside change was reverted (say, an edit and then its Undo),
  # and the session's transactions still undo and redo as a whole; from then
  # on each step checks the document lands on the tree its part recorded,
  # and puts the document back and refuses when the document's own history
  # held something else on top. A document whose contents differ can no
  # longer be undone or redone as a whole.
  class TransactionHistory
    # How many transactions Undo keeps.
    LIMIT = 100

    # One document as the session last left it: its target (whose subject
    # is the live document object), its revision then, and the ids of the session's transactions on top of
    # its own undo and redo stacks, newest last. Older entries in the
    # document's history were made outside the session.
    private class Track
      getter target : TransactionTarget
      getter revision : UInt64
      # The document's tree at `#revision`.
      getter tree : JSON::Any
      getter undo = [] of UInt64
      getter redo = [] of UInt64
      # Whether the document was found back at `#tree` after changes outside
      # the session, so its own history may hold entries between the
      # session's: undos and redos then check where they land.
      property? drifted = false

      def initialize(@target : TransactionTarget, @revision : UInt64, @tree : JSON::Any)
      end

      def subject : Reference
        @target.subject
      end

      # Records the document as the session leaves it now.
      def note(revision : UInt64, tree : JSON::Any) : Nil
        @revision = revision
        @tree = tree
      end

      # Whether *target* is the same open document with the contents the
      # session left it at, marking the track drifted when only an outside
      # change and its reversal separate them.
      def matches?(target : TransactionTarget) : Bool
        return false unless subject.same?(target.subject)
        return true if target.revision == @revision
        return false unless target.tree == @tree
        @revision = target.revision
        @drifted = true
      end
    end

    @undo = [] of Transaction
    @redo = [] of Transaction
    @next_id = 1_u64
    @tracks = {} of String => Track

    # Optional wrapper around multi-document undo/redo stepping, used by
    # `ProjectSession` so cross-document `DataReference` checks see target
    # post-step table states during atomic undo/redo.
    property wrap_step : Proc(Transaction, Bool, Proc(Nil), Nil)?

    # Finds the open target for a reference, or nil when it isn't open.
    def initialize(&@resolve : String -> TransactionTarget?)
    end

    def undo_entries : Array(Transaction)
      @undo.dup
    end

    def redo_entries : Array(Transaction)
      @redo.dup
    end

    # The transaction Undo would revert, if any.
    def last_undo : Transaction?
      @undo.last?
    end

    # The transaction Redo would reapply, if any.
    def last_redo : Transaction?
      @redo.last?
    end

    protected def next_id : UInt64
      id = @next_id
      @next_id += 1
      id
    end

    protected def record(transaction : Transaction) : Nil
      @undo << transaction
      @undo.shift if @undo.size > LIMIT
      @redo.clear
    end

    # Forgets every transaction, such as after the session reloads its documents.
    def clear : Nil
      @undo.clear
      @redo.clear
      @tracks.clear
    end

    # Whether *transaction* can still be undone (or redone) as a whole:
    # every document is the same open object at its recorded revision.
    def current?(transaction : Transaction) : Bool
      stale(transaction, undo: !@redo.includes?(transaction)).nil?
    end

    # Reverts the newest transaction in every document it edited. Returns
    # nil when there is none. Raises `SceneData::Error` (`revision_conflict`,
    # naming the document) and forgets it when a document changed since.
    def undo : Transaction?
      transaction = @undo.last? || return
      step(transaction, @undo, @redo, undo: true)
    end

    # Reapplies the newest undone transaction. See `#undo`.
    def redo : Transaction?
      transaction = @redo.last? || return
      step(transaction, @redo, @undo, undo: false)
    end

    private def step(transaction : Transaction, from : Array(Transaction), to : Array(Transaction), *, undo : Bool) : Transaction
      if problem = stale(transaction, undo: undo)
        from.pop
        raise problem
      end
      order = undo ? transaction.steps.reverse : transaction.steps
      done = [] of Transaction::Step
      begin
        execute_step_batch(transaction, order, done, undo)
      rescue error
        # Put back the parts already stepped. Their documents' histories
        # are as they were, so the session still knows them.
        done.reverse_each do |part|
          undo ? part.target.redo : part.target.undo
          part.revision = part.target.revision
          @tracks[part.target.reference]?.try(&.note(part.revision, part.target.tree))
        end
        from.pop
        raise error
      end
      transaction.steps.each do |part|
        track = @tracks[part.target.reference]
        (undo ? track.undo : track.redo).pop
        (undo ? track.redo : track.undo) << transaction.id
        track.note(part.revision, undo ? part.before : part.after)
      end
      from.pop
      to << transaction
      transaction
    end

    private def execute_step_batch(transaction : Transaction, order : Array(Transaction::Step),
                                   done : Array(Transaction::Step), undo : Bool) : Nil
      run_steps = -> do
        order.each do |part|
          reference = part.target.reference
          changed = undo ? part.target.undo : part.target.redo
          raise SceneData::Error.new("#{reference} has no history to #{undo ? "undo" : "redo"}", code: "revision_conflict", path: reference) unless changed
          check_landing(transaction, part, undo: undo)
          done << part
          part.revision = part.target.revision
        end
        nil
      end
      if wrapper = @wrap_step
        wrapper.call(transaction, undo, run_steps)
      else
        run_steps.call
      end
    end

    # After a drifted document (see `Track#drifted?`) stepped *part*,
    # raises unless it landed on the tree the part recorded, first putting
    # back the step, which undid or redid another edit of its own history.
    private def check_landing(transaction : Transaction, part : Transaction::Step, *, undo : Bool) : Nil
      track = @tracks[part.target.reference]
      return if !track.drifted? || part.target.tree == (undo ? part.before : part.after)
      undo ? part.target.redo : part.target.undo
      track.note(part.target.revision, part.target.tree)
      raise SceneData::Error.new("#{part.target.reference} has other edits in its own history since \"#{transaction.label}\"; #{undo ? "undo" : "redo"} its part in that document",
        code: "revision_conflict", path: part.target.reference)
    end

    # Why *transaction* can't be undone (or redone) as a whole, or nil when
    # it can: each document must be the same open object, with the contents
    # the session last left it at, and this transaction's part on top of
    # the session's record of its undo (or redo) stack.
    private def stale(transaction : Transaction, *, undo : Bool) : SceneData::Error?
      transaction.steps.each do |part|
        reference = part.target.reference
        current = @resolve.call(reference)
        track = @tracks[reference]?
        unless current && current.subject.same?(part.target.subject) && track && track.subject.same?(current.subject)
          return SceneData::Error.new("#{reference} was closed or reloaded since \"#{transaction.label}\"", code: "revision_conflict", path: reference)
        end
        unless track.matches?(current)
          return SceneData::Error.new("#{reference} changed since \"#{transaction.label}\"; #{undo ? "undo" : "redo"} its part in that document",
            code: "revision_conflict", path: reference, expected: track.revision.to_s, actual: current.revision.to_s)
        end
        unless (undo ? track.undo : track.redo).last? == transaction.id
          return SceneData::Error.new("#{reference} has a newer multi-document edit than \"#{transaction.label}\"",
            code: "revision_conflict", path: reference)
        end
      end
      nil
    end

    # Applies *parts* to their *targets* as one transaction: checks every
    # revision guard, then every batch on a scratch copy, then applies them
    # in order. Nothing changes unless every part succeeds; should a part
    # still fail while applying, the parts already applied are undone.
    def apply(label : String, parts : Array(TransactionPart), targets : Array(TransactionTarget)) : Transaction
      prepare(parts, targets)
      # What the session knew of each document before this edit, while
      # every document is still as the session last left it.
      known = targets.map do |target|
        @tracks[target.reference]?.try { |track| track if track.matches?(target) }
      end
      steps = [] of Transaction::Step
      begin
        parts.each_with_index do |part, index|
          target = targets[index]
          before = target.tree
          inverse = target.apply(part.operations)
          steps << Transaction::Step.new(target, inverse, target.revision, before, target.tree)
        end
      rescue error
        steps.reverse_each(&.target.undo)
        raise error
      end
      transaction = Transaction.new(next_id, label, steps)
      steps.each_with_index do |part, index|
        track = known[index] || Track.new(part.target, part.revision, part.after)
        track.undo << transaction.id
        track.undo.shift if track.undo.size > LIMIT
        # A new edit clears the document's own redo stack.
        track.redo.clear
        track.note(part.revision, part.after)
        @tracks[part.target.reference] = track
      end
      record(transaction)
      transaction
    end

    # Checks *parts* without applying them and returns each document's tree
    # as it would be.
    def check(parts : Array(TransactionPart), targets : Array(TransactionTarget)) : Array(JSON::Any)
      prepare(parts, targets)
    end

    private def prepare(parts : Array(TransactionPart), targets : Array(TransactionTarget)) : Array(JSON::Any)
      raise SceneData::Error.new("A transaction needs at least one document", code: "missing_property", path: "documents") if parts.empty?
      seen = Set(String).new
      targets.each_with_index do |target, index|
        unless seen.add?(target.reference)
          raise SceneData::Error.new("#{target.reference} appears twice in one transaction; merge its operations", code: "duplicate", path: "documents.#{index}.document", actual: target.reference)
        end
        if (expected = parts[index].revision) && expected != target.revision
          raise SceneData::Error.new("#{target.reference} changed since the transaction was prepared", code: "revision_conflict",
            path: target.reference, expected: expected.to_s, actual: target.revision.to_s)
        end
      end
      parts.map_with_index do |part, index|
        targets[index].check(part.operations)
      rescue error : SceneData::Error
        raise SceneData::Error.new("#{targets[index].reference}: #{error.message}", code: error.code,
          path: error.path.try { |inner| "#{targets[index].reference}:#{inner}" } || targets[index].reference,
          expected: error.expected, actual: error.actual, domain: error.domain, domain_code: error.domain_code)
      end
    end
  end
end
