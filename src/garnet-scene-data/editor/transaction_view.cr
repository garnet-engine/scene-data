require "./workspace"

# Multi-document transactions in the editor (see
# `ProjectSession#transact`): how Undo and Redo route to them, their
# commands, and the MCP tools agents use for renames and reference fix-ups.
#
# Undo routing: each document's own history also holds its part of a
# transaction. When the newest transaction includes the document the
# active mode's Undo acts on (`EditorMode#history_document`, or the open
# scene for modes that leave Undo to the editor) and every document it
# touched is unchanged since, Undo reverts the whole transaction. Otherwise
# Undo acts on that one document as usual, and the transaction can only be
# undone part by part from then on. Redo mirrors this.
class Garnet::Editor::Workspace
  # The asset Undo acts on in the active mode: the mode's own
  # `history_document`, or the open scene when the mode leaves history to
  # the editor.
  def history_target : String?
    session = @project_session || return
    return session.active_id unless @mode_context
    mode = active_mode
    mode.history_document || (mode.history_state.nil? ? session.active_id : nil)
  end

  # Undoes (or redoes) the newest transaction when it includes
  # `#history_target` and can still be undone as a whole. Returns whether it did.
  private def transaction_history(undo : Bool) : Bool
    session = @project_session || return false
    history = session.transactions
    transaction = undo ? history.last_undo : history.last_redo
    return false unless transaction && transaction.includes?(history_target) && history.current?(transaction)
    viewport.cancel
    undo ? history.undo : history.redo
    transaction_applied(transaction, undo ? "Undid" : "Redid")
    true
  end

  private def transaction_applied(transaction : E::Transaction, verb : String) : Nil
    @data_seen = nil
    @inspector_dirty = true
    @hierarchy_dirty = true
    log("#{verb} \"#{transaction.label}\" in #{transaction.steps.size} document#{transaction.steps.size == 1 ? "" : "s"}")
    build_toolbar
  end

  # Applies *parts* as one transaction (see `ProjectSession#transact`) and
  # refreshes what shows the documents.
  def transact(label : String, parts : Array(E::TransactionPart)) : E::Transaction
    session = @project_session || raise ArgumentError.new("Transactions need an open project")
    viewport.cancel
    transaction = session.transact(label, parts)
    transaction_applied(transaction, "Applied")
    transaction
  end

  # Undoes the newest transaction as a whole, whatever the mode.
  def undo_transaction : E::Transaction?
    step_transaction(true)
  end

  # Redoes the newest undone transaction as a whole, whatever the mode.
  def redo_transaction : E::Transaction?
    step_transaction(false)
  end

  private def step_transaction(undo : Bool) : E::Transaction?
    session = @project_session || raise ArgumentError.new("Transactions need an open project")
    viewport.cancel
    transaction = undo ? session.transactions.undo : session.transactions.redo
    transaction.try { |done| transaction_applied(done, undo ? "Undid" : "Redid") }
    transaction
  end

  protected def register_transaction_commands : Nil
    session = @project_session || return
    @commands.register("transaction.undo", "Undo Last Multi-Document Edit", category: "Edit",
      enabled: -> { !session.transactions.last_undo.nil? }) { undo_transaction }
    @commands.register("transaction.redo", "Redo Last Multi-Document Edit", category: "Edit",
      enabled: -> { !session.transactions.last_redo.nil? }) { redo_transaction }
  end

  private def transaction_tools : Array(MCP::Tool)
    part = {"type" => "object", "required" => ["document", "operations"],
            "properties" => {"document" => {"type" => "string", "description" => "A scene or editable asset id"},
                             "operations" => {"type" => "array", "items" => {"type" => "object"}, "description" => "Scene operations for a scene, the kind's operations otherwise"},
                             "revision" => {"type" => "integer", "description" => "Fail with revision_conflict unless the document is at this revision"}}}
    [
      tool("apply_transaction", "Applies operations to several documents (scenes, data, materials, plugin kinds) as one all-or-nothing edit " \
                                "with one undo step, for renames and reference fix-ups. Every part is checked first; a failure names its " \
                                "document in the error path (document:path). dry_run returns the resulting documents without changing anything.",
        {"label"     => {"type" => "string", "description" => "What the edit does, shown in the console and history"},
         "documents" => {"type" => "array", "items" => part},
         "dry_run"   => {"type" => "boolean"}}, ["documents"]) do |args, reply|
        label, parts = E::TransactionPart.parse_batch(JSON::Any.new(args))
        if args["dry_run"]?.try(&.as_bool?)
          session = asset_session
          trees = session.check_transaction(parts)
          documents = parts.map_with_index do |item, index|
            target = session.target(item.document)
            JSON::Any.new({"document" => JSON::Any.new(target.reference), "kind" => JSON::Any.new(target.kind), "value" => trees[index]})
          end
          next reply.call(MCP::Reply.json(JSON::Any.new({"dry_run" => JSON::Any.new(true), "documents" => JSON::Any.new(documents)})))
        end
        transaction = transact(label || "Agent edit", parts)
        reply.call(MCP::Reply.json(JSON.parse(transaction.to_json)))
      end,
      tool("undo_transaction", "Undoes the newest multi-document transaction in every document it edited. Fails with revision_conflict " \
                               "(naming the document) if one changed since; its parts are then undone per document.") do |_args, reply|
        transaction = undo_transaction || raise ArgumentError.new("There is no transaction to undo")
        reply.call(MCP::Reply.json(JSON.parse(transaction.to_json)))
      end,
      tool("redo_transaction", "Redoes the newest undone multi-document transaction.") do |_args, reply|
        transaction = redo_transaction || raise ArgumentError.new("There is no transaction to redo")
        reply.call(MCP::Reply.json(JSON.parse(transaction.to_json)))
      end,
      tool("list_transactions", "The session's multi-document transactions, oldest first: undo (applied) and redo (undone), " \
                                "and whether the newest of each can still be undone or redone as a whole.") do |_args, reply|
        history = asset_session.transactions
        reply.call(MCP::Reply.json(JSON::Any.new({
          "undo"           => JSON.parse(history.undo_entries.to_json),
          "redo"           => JSON.parse(history.redo_entries.to_json),
          "can_undo"       => JSON::Any.new(history.last_undo.try { |entry| history.current?(entry) } || false),
          "can_redo"       => JSON::Any.new(history.last_redo.try { |entry| history.current?(entry) } || false),
          "history_target" => JSON::Any.new(history_target),
        })))
      end,
    ]
  end
end
