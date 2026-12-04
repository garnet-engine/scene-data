require "random/secure"

module Garnet::Editor
  # Writes and removes several files as one unit: all of them change, or,
  # as far as the filesystem allows, none does.
  #
  # `#write` writes each file's new content to a temporary file next to it
  # straight away, so a failure while producing content (a full disk, an
  # exception from the block) changes no target. `#commit` then publishes
  # them: it keeps each existing target as a hard-linked (or, where links
  # are unsupported, copied) backup, renames the temporary file over it,
  # and deletes the backups once every target is in place. If any step
  # fails it renames the backups back over the targets already published,
  # removes new targets that had none, and re-raises.
  #
  # The guarantee, honestly: each file is replaced by one rename, so no
  # reader ever sees a partly written file, and a failure part way through
  # rolls the other files back. The files are not replaced in one atomic
  # step, though. Another process can see some files new and others old
  # during the commit, and a crash or power loss in the middle of it
  # (rather than an error the program survives) leaves the files mixed,
  # with `.garnet-*` backups beside them. Callers that need to detect that
  # (see `AssetFile`'s side files) stamp the dependent files with the
  # revision of the one they depend on and publish that file last.
  #
  # ```
  # commit = Garnet::Editor::FileCommit.new
  # begin
  #   commit.write("a.json") { |io| io << a }
  #   commit.write("b.json") { |io| io << b }
  #   commit.commit
  # ensure
  #   commit.discard
  # end
  # ```
  class FileCommit
    private record Staged, target : String, temp : String?

    @staged = [] of Staged
    @committed = false

    # The target paths staged so far, in commit order.
    def paths : Array(String)
      @staged.map(&.target)
    end

    def empty? : Bool
      @staged.empty?
    end

    # Writes *path*'s new content to a temporary file beside it. Staging a
    # path twice replaces its earlier content.
    def write(path : String, & : IO ->) : Nil
      check_open
      temp = File.join(File.dirname(path), ".garnet-#{Random::Secure.hex(8)}.tmp")
      begin
        File.open(temp, "wb") do |file|
          yield file
          file.flush
          file.fsync
        end
      rescue error
        File.delete?(temp)
        raise error
      end
      replace(Staged.new(path, temp))
    end

    # Writes *bytes* as *path*'s new content (see `#write`).
    def write(path : String, bytes : Bytes) : Nil
      write(path, &.write(bytes))
    end

    # Removes *path* when the commit lands, if it exists then.
    def delete(path : String) : Nil
      check_open
      replace(Staged.new(path, nil))
    end

    # Publishes every staged write and removal, rolling the published ones
    # back if one fails (see the class documentation for the guarantee).
    # Raises the failure; when a rollback step fails too, the message names
    # the targets left changed and the backups kept for them.
    def commit : Nil
      check_open
      @committed = true
      applied = [] of {String, String?}
      begin
        @staged.each do |staged|
          backup = backup(staged.target)
          applied << {staged.target, backup}
          if temp = staged.temp
            File.rename(temp, staged.target)
          elsif backup
            File.delete(staged.target)
          end
        end
      rescue error
        failed = rollback(applied)
        discard_temps
        raise error if failed.empty?
        raise IO::Error.new("#{error.message}; could not roll back #{failed.join(", ")}", cause: error)
      end
      applied.each { |(_, backup)| backup.try { |path| File.delete?(path) } }
    end

    # Removes temporary files of a commit that did not run. Safe to call
    # after `#commit`.
    def discard : Nil
      discard_temps unless @committed
      @committed = true
    end

    private def replace(staged : Staged) : Nil
      if index = @staged.index { |existing| existing.target == staged.target }
        @staged[index].temp.try { |temp| File.delete?(temp) }
        @staged[index] = staged
      else
        @staged << staged
      end
    end

    # Keeps the current *target*, if any, as a backup beside it.
    private def backup(target : String) : String?
      return unless File.exists?(target)
      raise IO::Error.new("#{target} is not a file") unless File.file?(target)
      backup = File.join(File.dirname(target), ".garnet-#{Random::Secure.hex(8)}.bak")
      begin
        File.link(target, backup)
      rescue File::Error
        begin
          File.copy(target, backup)
        rescue error
          File.delete?(backup)
          raise error
        end
      end
      backup
    end

    # Restores the targets in *applied* newest first. Returns descriptions
    # of the ones it could not restore.
    private def rollback(applied : Array({String, String?})) : Array(String)
      failed = [] of String
      applied.reverse_each do |(target, backup)|
        begin
          if backup
            File.rename(backup, target)
          else
            File.delete?(target)
          end
        rescue
          failed << (backup ? "#{target} (its previous content is in #{backup})" : target)
        end
      end
      failed
    end

    private def discard_temps : Nil
      @staged.each { |staged| staged.temp.try { |temp| File.delete?(temp) } }
    end

    private def check_open : Nil
      raise ArgumentError.new("This file commit already ran") if @committed
    end
  end
end
