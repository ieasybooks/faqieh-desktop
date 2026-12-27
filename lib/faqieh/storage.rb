require_relative "downloads"
require_relative "dialog"

module Faqieh
  class Storage
    Blocked = Class.new(StandardError)
    COPY_ENTRIES = %w[media images queue.paused queue.reserve recovery.sqlite3 library.sqlite3].freeze
    attr_reader :library, :downloads, :issue, :generation, :moving, :journal_path

    def initialize(profile, catalog, active:, &on_activate)
      @on_activate = on_activate
      @profile, @catalog, @active = profile, catalog, active
      @lock = Monitor.new
      @generation = 0
      begin
        recover_archive
        recover_mkdir
      rescue SQLite3::Exception, SystemCallError, IOError
        # Leave the intent intact for the next start or move. A cleanup
        # notice must not prevent the registered library from opening.
      end
      connect
    end

    def use(&block) = @lock.synchronize(&block)

    def moving? = !moving.nil?
    def read_only? = moving? || library.read_only?

    def stop
      use do
        downloads&.stop
        library&.close
      end
    end

    def poll
      use do
        return if moving?
        return damaged if downloads.damaged
        path = @profile.library_path
        file = File.join(path, "library.sqlite3")
        if !issue && File.file?(file) && @identity == identity(file) && File.zero?(file)
          damaged
        elsif %w[move_incomplete library_changed library_identity].include?(issue)
          connect
        elsif %w[missing library_busy journal_path journal_readonly].include?(issue)
          connect if File.file?(file)
        elsif !issue && (!File.file?(file) || writable?(path) == library.read_only? ||
            @identity != identity(file) || @copy_token != copy_identity(path))
          # An identity change can leave our own lock on the same catalog.
          stop if library.mounted?
          connect
        end
      end
    rescue SQLite3::Exception, SystemCallError
      use { replace(Library.new(nil), "missing") }
    end

    def open(folder)
      use do
        raise ArgumentError if moving?
        path = library_folder(folder)
        if !issue && library.mounted? && File.identical?(path, library.directory)
          poll if @copy_token != copy_identity(path)
          return unless issue
        end
        pending = pending_move
        retired = retired_copies
        # Profiles created before copy identities were recorded have only a path.
        leftover = retired.any? { |_, id, location| !id && location && File.identical?(path, location) } && !copy_identity(path)
        if File.basename(path).match?(/\AFaqieh Library\.[0-9a-f]+\.part\z/i) ||
            leftover || (pending && File.identical?(path, pending["staging"]))
          raise Blocked, "move_incomplete"
        end
        if pending && File.identical?(path, pending["target"]) &&
            File.identical?(@profile.library_path, pending["from"]) && library.mounted?
          recover_archive
          verify_existing(pending["from"], path)
        end
        candidate = load_existing(path) { |uuid| check_retired(path, uuid, retired, opening: true) }
        replace(candidate, opening: true)
      end
    end

    def create(parent)
      use do
        raise ArgumentError if moving?
        path = File.join(library_folder(parent), "Faqieh Library")
        raise Blocked, "destination_exists" if File.exist?(path) || File.symlink?(path)
        staging = "#{path}.#{SecureRandom.hex(6)}.part"
        Dir.mkdir(staging, 0o700)
        staged = identity(staging)
        Library.new(staging, lease: lock_library(staging)).close
        raise Blocked, "destination_exists" if File.exist?(path) || File.symlink?(path)
        raise IOError unless identity(staging) == staged
        File.rename(staging, path)
        staging = path
        sync_directory(File.dirname(path))
        candidate = load_existing(path)
        replace(candidate)
      ensure
        unless candidate && candidate.equal?(library)
          candidate&.close
          discard_copy(staging, staged) if staged
        end
      end
    end

    def move(parent)
      from, target, source = use do
        raise ArgumentError if moving? || library.read_only?
        from = File.realpath(library.directory)
        target = File.join(library_folder(parent), "Faqieh Library")
        raise ArgumentError if target.start_with?(from + File::SEPARATOR) || File.symlink?(target)
        downloads.stop
        @moving = "copy"
        [from, target, library]
      end
      begin
        id = @profile.get("library_id")
        raise IOError unless source.mounted? && copy_identity(from) == @copy_token
        recover_archive
        pending = pending_move
        if pending && pending["target"] == target && pending["from"] == from && pending["id"] == id
          # A crash may have happened on either side of the final rename.
          previous = pending.fetch("staging")
          if File.exist?(target)
            # A remount can change the file IDs. Verify both trees and the
            # library UUID before activating a completed copy in either case.
            verify_existing(from, target)
            resumed = true
          elsif File.directory?(previous) && clean_staging(previous, from, pending["identity"])
            @profile.set("move_copy", nil)
            pending = nil
          end
        end
        unless resumed
          raise Blocked, "destination_exists" if File.exist?(target)
          remember_source(from, @copy_token)
          staging = "#{target}.#{SecureRandom.hex(6)}.part"
          intent = {from:, target:, staging:, id:, token: SecureRandom.hex(16)}
          # Keep the provisional path separate from actual cleanup notices.
          recover_mkdir
          @profile.set("move_mkdir", JSON.generate([staging, identity(File.dirname(staging))]))
          begin
            Dir.mkdir(staging, 0o700)
          rescue SystemCallError
            @profile.set("move_mkdir", nil)
            raise
          end
          staged = identity(staging)
          previous_state = nil
          @profile.transaction do
            @profile.set("move_mkdir", nil)
            previous_state = %w[move_copy move_partial move_retired].to_h { |key| [key, @profile.get(key)] }
            retire_copy(pending) if pending
            @profile.set("move_copy", JSON.generate(intent.merge(identity: staged)))
          end
          # A crash during the copy must leave an identifiable folder even
          # if it is later renamed or attached at the registered drive path.
          mark_copy(staging, intent[:token], "library.id")
          copy_files(from, staging)
          raise IOError if File.exist?(target) || !source.mounted? || staged != identity(staging)
          unless copy_identity(staging) == intent[:token]
            staged = nil
            raise Blocked, "move_changed"
          end
          load_existing(staging, id).close
          mark_copy(staging, intent[:token])
          File.rename(staging, target)
          staging = target
          sync_directory(File.dirname(target))
        end
        expected_token = resumed ? pending["token"] : intent[:token]
        if expected_token && !verified_copy?(target, expected_token)
          # Even the folder number can be reused after a drive swap.
          # Leave an unrecognized destination alone on the failure path.
          staged = nil
          raise Blocked, "move_changed"
        end
        candidate = load_existing(target, id)
        source_token = @copy_token
        use do
          raise IOError unless library.equal?(source) && source.mounted? && copy_identity(from) == source_token
          replace(candidate, moved_from: from)
          staged = nil
        end
        @moving = "finish"
        # The switch is committed. A locked file on the old volume should
        # leave a cleanup notice, never report a failed move or undo it.
        begin
          if source.mounted? && candidate.mounted? && copy_identity(from) == source_token && verified_copy?(target, expected_token)
            clean_previous_library(from, target, source_token)
          end
        rescue Blocked, SQLite3::Exception, SystemCallError, IOError, ArgumentError
          # Downloads names the old folder for manual cleanup.
        end
      ensure
        begin
          candidate&.close unless candidate.equal?(library)
          if staged && library.equal?(source) && discard_copy(staging, staged)
            # Only undo retirement if this attempt's copy is safely gone.
            # A disconnected or substituted folder still needs its guard.
            @profile.transaction do
              if pending_move&.dig("staging") == intent[:staging]
                previous_state.each { |key, value| @profile.set(key, value) }
              end
            end
          end
        ensure
          use do
            @moving = nil
            activate if source.equal?(library)
            downloads.start unless library.read_only?
          end
        end
      end
    end

    def verify_existing(from, target)
      pending = pending_move
      token = pending&.dig("token")
      raise Blocked, "move_changed" if token && !verified_copy?(target, token)
      markers = token ? %w[library.copy library.id].map { File.join(target, it) } : []
      markers.concat(retained_archives(pending, from, target)) if token
      [[from, target], [target, from]].each do |original, copy|
        # Only managed entries are moved. Extra files on the source (for
        # example .DS_Store) stay there, but check the entire destination.
        each_copy(original, copy, entries: copy == from ? COPY_ENTRIES : nil, skip_links: copy == from) do |a, b|
          next if markers.include?(b)
          raise Blocked, "move_changed" unless File.file?(a) && !File.symlink?(a) && FileUtils.compare_file(a, b)
        end
      end
      # Repairing a marker after the final rename can add an archive to
      # the source. Carry it over only after verifying both libraries.
      marker_archives(from).each do |name|
        file = File.join(target, name)
        next if File.file?(file) && !File.symlink?(file)
        raise Blocked, "move_changed" unless token && verified_copy?(target, token)
        copy_archive(File.join(from, name), file)
      rescue Errno::EEXIST
        raise Blocked, "move_changed"
      end
    end

    def restore(confirmation: nil)
      use do
        raise ArgumentError if moving? || issue != "damaged"
        begin
          path, id = @profile.library_path, @profile.get("library_id")
          lease = lock_library(path)
          check_retired(path, id, restoring: true) if id
          expected = @profile.get("library_copy")
          token = copy_identity(path)
          if expected && expected != token && (token || !original_files?(path, restoring: true))
            # Bind consent to this copy. A different drive may appear at
            # the same path while the confirmation dialog is on screen.
            copy = JSON.generate([path, id, token, library_files(path)])
            return {confirmation: copy, folder: path} unless copy == confirmation
          end
          check_journal_paths(path)
          # A first launch can find a damaged default library before the
          # profile has ever registered it. Use only its own backup identity.
          if !id && path == File.join(@profile.directory, "Library")
            backup = File.join(path, Recovery::FILE)
            raise ArgumentError unless File.file?(backup) && !File.symlink?(backup)
            # Reading the UUID may first need to roll back a hot journal.
            SQLite3::Database.new(backup, readwrite: true) do |db|
              id = db.get_first_value("SELECT value FROM copy_settings WHERE key='uuid'")
            end
            raise ArgumentError if id.to_s.empty?
          end
          # The write may have failed in the attached recovery database.
          # Reopen a sound primary to repair it without rebuilding the index.
          Recovery.restore(path, id) unless healthy_catalog?(path, id)
          candidate = load_existing(path, id, lease:)
          lease = nil
          replace(candidate, opening: true)
          nil
        ensure
          lease&.close
        end
      end
    end

    def damaged
      use { replace(Library.new(nil), "damaged") }
    end

    private

    def installation_folder
      File.join(ENV.fetch("LOCALAPPDATA"), "Programs", "Faqieh") if Gem.win_platform? && ENV["LOCALAPPDATA"]
    end

    def library_folder(folder)
      path = File.realpath(folder)
      raise Blocked, "installation_folder" if installation_parents(path)
      path
    end

    def installation_parents(path)
      root = installation_folder
      return unless root && File.directory?(root)
      # Also recognize a junction, short path or different drive spelling.
      parents = []
      current = path
      until File.identical?(current, root)
        parent = File.dirname(current)
        return if current == parent
        parents << parent unless File.identical?(parent, root)
        current = parent
      end
      parents
    end

    def pending_move = JSON.parse(@profile.get("move_copy") || "null")

    def recover_mkdir
      intent = @profile.get("move_mkdir") or return
      path, parent = JSON.parse(intent)
      @profile.transaction do
        @profile.update_move_paths("move_partial") { it | [path] } unless staging_absent?(path, parent)
        @profile.set("move_mkdir", nil)
      end
    end

    def staging_absent?(path, parent)
      # Only a confirmed absence on the original drive rules out an orphan.
      return false unless identity(File.dirname(path)) == parent
      begin
        File.lstat(path)
        false
      rescue Errno::ENOENT
        true
      end
    rescue SystemCallError
      false
    end

    # A move preserves the library UUID and both databases byte for byte.
    # The folder's identity precedes the copy, its verification receipt follows it.
    def mark_copy(path, token, name = "library.copy")
      File.open(File.join(path, name), "wbx", 0o600) do |file|
        file.write("Faqieh #{token}")
        file.fsync
      end
      sync_directory(path)
    end

    def copy_token(path, name = "library.copy")
      file = File.join(path, name)
      return unless File.file?(file) && !File.symlink?(file)
      File.binread(file, 64).to_s[/\AFaqieh ([a-f0-9]{32})\z/, 1]
    end

    def copy_identity(path)
      # Older completed moves have only a receipt. Never let one hide a
      # malformed identity. A zero-byte file can precede the first write.
      file = File.join(path, "library.id")
      return copy_token(path, "library.id") if File.symlink?(file) || (File.exist?(file) && !File.zero?(file))
      copy_token(path)
    end

    def verified_copy?(path, token)
      copy_token(path) == token && copy_identity(path) == token
    end

    # A move copies both databases byte for byte. Leave a receipt on the
    # source only, so a remount can still prove which folder was active when
    # the usual markers are lost. It never participates in automatic opening.
    def remember_source(path, token)
      file = File.join(path, "library.source")
      return if !token || File.symlink?(file)
      if File.exist?(file)
        previous = copy_token(path, "library.source")
        return if !previous || previous == token
        File.rename(file, "#{file}.damaged-#{SecureRandom.hex(6)}")
      end
      mark_copy(path, token, "library.source")
    rescue SystemCallError, IOError
      # A full volume can still be moved. File IDs remain the fallback.
      nil
    end

    # Only inspect the reserved marker in a staging folder whose file ID
    # still matches the move. Keep unfamiliar bytes with the active library
    # before reclaiming the folder, even when the volumes differ.
    def clean_staged_marker(path, expected, name, token, from)
      file = File.join(path, name)
      return false if File.symlink?(file) || !File.file?(file) || identity(path) != expected
      contents = File.binread(file, 40).to_s
      return false if (found = copy_token(path, name)) && found != token
      unless "Faqieh #{token}".start_with?(contents)
        backup = File.join(from, "#{name}.damaged-#{SecureRandom.hex(6)}")
        copy_archive(file, backup)
      end
      return false unless identity(path) == expected && !File.symlink?(file) && File.binread(file, 40).to_s == contents
      return false if backup && !FileUtils.compare_file(file, backup)
      File.unlink(file)
      true
    end

    def remove_copy_marker(path, token)
      return unless token && !File.exist?(File.join(path, "library.sqlite3"))
      %w[library.copy library.id library.source].each do |name|
        file = File.join(path, name)
        File.unlink(file) if copy_token(path, name) == token
      end
    end

    # A move preserves the UUID. When both markers are missing, only let
    # the user recover the original files, never a copy at the same path.
    def library_files(path)
      [path, File.join(path, "library.sqlite3"), File.join(path, Recovery::FILE)].map do |file|
        identity(file) if File.exist?(file) && !File.symlink?(file)
      end
    end

    def original_files?(path, restoring:)
      expected = @profile.get("library_copy")
      return true if expected && copy_token(path, "library.source") == expected
      previous = JSON.parse(@profile.get("library_files") || "[]")
      current = library_files(path)
      indices = restoring ? [0, 2] : [0, 1, 2]
      indices.all? { |i| current[i] && current[i].last != 0 && current[i] == previous[i] }
    end

    def check_retired(path, uuid, retired = retired_copies, opening: false, restoring: false)
      token = copy_identity(path)
      folder_id = identity(path)
      registered = File.identical?(path, @profile.library_path)
      expected = @profile.get("library_copy") if registered && uuid == @profile.get("library_id")
      pending = pending_move
      if pending && (!pending["id"] || pending["id"] == uuid)
        if opening && File.identical?(path, pending["target"])
          # Even if the source is unavailable, a renamed partial folder
          # must not be accepted as the finished destination.
          raise Blocked, "move_changed" if pending["token"] && !verified_copy?(path, pending["token"])
        else
          retired << pending.values_at("identity", "id", "staging", "token")
        end
      end
      receipt = copy_token(path) unless retired.empty?
      retired.each do |folder, id, location, retired_token|
        next if id && uuid != id
        if retired_token
          raise Blocked, "move_incomplete" if retired_token == token || retired_token == receipt
          next if token
          # With both markers gone the registered folder could itself be
          # this unfinished copy, even after a change of drive or file IDs.
          if expected
            raise Blocked, "move_incomplete" unless original_files?(path, restoring:)
            next
          end
        elsif token
          # A path-only notice or a reused folder number cannot identify a
          # marked library. Keep older UUID and path pairs for stale copies.
          next if !id || token == expected
        end
        raise Blocked, "move_incomplete" if location == path || (!token && !registered && folder == folder_id)
      end
      # Open and Restore both validate the selected library's UUID. Only
      # those explicit actions can adopt a backup with a different marker.
      if !opening && !restoring && expected && expected != token
        marker = File.join(path, "library.id")
        raise Blocked, "library_identity" if !token && (File.exist?(marker) || File.symlink?(marker))
        raise Blocked, "library_changed"
      end
    end

    def retired_copies
      copies = JSON.parse(@profile.get("move_retired") || "[]")
      paths = @profile.move_paths("move_partial")
      return paths.map { [nil, nil, it] } if copies.empty?
      # Earlier profiles kept the latest path separately from its identity.
      copies.last << paths.last if copies.last.size == 2
      copies
    end

    def retire_copy(pending)
      retired = retired_copies
      candidates = pending.values_at("staging", "target")
      paths = candidates.select { File.directory?(it) && !File.symlink?(it) }
      previous = paths.find { identity(it) == pending["identity"] } || paths.first
      # An unplugged drive can return after the user moved elsewhere.
      # Downloads shows a notice only while the folder is actually present.
      # If it is absent we cannot tell which side of the rename it reached.
      @profile.update_move_paths("move_partial") { it | (previous ? [previous] : candidates) }
      copy = [pending["identity"], pending["id"], previous || pending["target"], pending["token"]]
      @profile.set("move_retired", JSON.generate(retired | [copy]))
    end

    def forget_verified_copy(path, uuid)
      folder_id = identity(path)
      retired = retired_copies
      remaining = retired.filter_map do |folder, id, location, token|
        next [folder, id, location, token] if token || (id && id != uuid)
        # A new move can reuse the path of a renamed copy or the inode of
        # a disconnected drive. Only retire the part known to be reused.
        location = nil if location == path
        folder = nil if folder == folder_id
        [folder, id, location] if folder || location
      end
      @profile.set("move_retired", JSON.generate(remaining)) unless remaining == retired
    end

    def clean_staging(previous, from, expected)
      return false if File.symlink?(previous) || identity(previous) != expected
      token = pending_move&.dig("token")
      # A complete receipt from a different move rules out cleaning any
      # part of this folder, even if the identity still matches.
      return false if token && (receipt_token = copy_token(previous)) && receipt_token != token
      if token && copy_identity(previous) != token
        # Before the first marker is durable no files have been copied.
        unless Dir.empty?(previous)
          return false unless Dir.children(previous) == ["library.id"]
          return false unless clean_staged_marker(previous, expected, "library.id", token, from)
        end
        return remove_empty_folder(previous, expected, nil, nil)
      end
      lock = File.join(previous, "library.lock")
      if File.exist?(lock)
        lease = lock_library(previous)
        lock_id = identity(lock)
        # Windows fstat uses the CRT device number, while stat uses the
        # drive letter. Compare file IDs on the already verified volume.
        return false unless lease.stat.ino == lock_id.last
      end
      # The source may have changed since the interrupted copy. Preserve a
      # different staged catalog under a non-openable name before reclaiming
      # the space occupied by byte-identical media. Never do this to a source.
      catalog = File.join(previous, "library.sqlite3")
      if File.file?(catalog) && !File.symlink?(catalog) && !FileUtils.compare_file(catalog, File.join(from, "library.sqlite3"))
        return false unless identity(previous) == expected
        preserve_database(catalog)
      end
      clear_source(previous, from)
      if token && !File.exist?(catalog) && identity(previous) == expected
        receipt = File.join(previous, "library.copy")
        return false if File.exist?(receipt) && !clean_staged_marker(previous, expected, "library.copy", token, from)
        remove_copy_marker(previous, token)
      end
      remove_empty_folder(previous, expected, lease, lock_id)
    rescue Blocked, SystemCallError, IOError, ArgumentError
      # A locked, unplugged or symlinked copy must not block a fresh move.
      false
    ensure
      lease&.close
    end

    def clean_previous_library(from, target, token)
      lease = lock_library(from)
      parents = installation_parents(from)
      if parents && !File.identical?(from, installation_folder)
        # Only unknown top-level entries block Setup. Leave the whole app
        # and runtime trees alone, including their nested support folders.
        parents.clear if parents.last && %w[app runtime].include?(File.basename(parents.last).downcase)
        wrappers = parents.to_h { |parent| [parent, identity(parent)] }
        folder_id = identity(from)
        lock_id = identity(File.join(from, "library.lock"))
      end
      clear_source(from, target)
      remove_copy_marker(from, token)
      if folder_id
        return unless remove_empty_folder(from, folder_id, lease, lock_id)
        wrappers.each do |folder, expected|
          unless remove_empty_folder(folder, expected, nil, nil)
            @profile.update_move_paths("move_leftover") { (it - [from]) | [folder] }
            return
          end
        end
      else
        return unless (Dir.children(from) - ["library.lock"]).empty?
      end
      @profile.update_move_paths("move_leftover") { it - [from] }
    ensure
      lease&.close
    end

    def remove_empty_folder(path, expected, lease, lock_id)
      if lease
        lock = File.join(path, "library.lock")
        return false unless lease.stat.file? && lease.stat.ino == lock_id.last && lease.size.zero?
        return false unless Dir.children(path) == ["library.lock"]
        lease.close if Gem.win_platform?
        return false if identity(path) != expected || File.symlink?(lock) || identity(lock) != lock_id || !File.zero?(lock)
        File.unlink(lock)
      end
      return false unless identity(path) == expected && Dir.empty?(path)
      Dir.rmdir(path)
      true
    end

    def healthy_catalog?(path, expected)
      file = File.join(path, "library.sqlite3")
      raise ArgumentError if File.symlink?(file)
      return false unless File.file?(file)
      SQLite3::Database.new(file, readwrite: true) do |db|
        return false unless db.get_first_value("PRAGMA quick_check") == "ok"
        return false unless db.get_first_value("SELECT 1 FROM sqlite_schema WHERE name='settings'")
        uuid = db.get_first_value("SELECT value FROM settings WHERE key='uuid'")
        raise ArgumentError if uuid && uuid != expected
        return !!uuid && !!db.get_first_value("SELECT 1 FROM sqlite_schema WHERE name='media'")
      end
    rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
      false
    end

    def connect
      path = @profile.library_path
      id = @profile.get("library_id")
      file = File.join(path, "library.sqlite3")
      @journal_path = nil
      if !id && path == File.join(@profile.directory, "Library") && writable?(path)
        FileUtils.mkdir_p(path, mode: 0o700)
        replace(initial_library(path))
      elsif !File.file?(file)
        replace(Library.new(nil), File.file?(File.join(path, Recovery::FILE)) ? "damaged" : "missing")
      else
        replace(load_existing(path, id) { |uuid| check_retired(path, uuid) })
      end
    rescue Blocked => error
      replace(Library.new(nil), error.message)
    rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
      damaged
    rescue SQLite3::Exception, SystemCallError, ArgumentError
      replace(Library.new(nil), "missing")
    end

    # The default folder can be interrupted before the first UUID is
    # committed. Never infer a blank library from a missing registered drive.
    def initial_library(path)
      lease = lock_library(path)
      check_journal_paths(path)
      files = {"library.sqlite3" => "settings", Recovery::FILE => "copy_settings"}
      initialized = File.exist?(File.join(path, "media")) || files.any? do |name, table|
        file = File.join(path, name)
        raise ArgumentError if File.symlink?(file)
        next false unless File.file?(file)
        begin
          db = SQLite3::Database.new(file, readwrite: true)
          db.get_first_value("SELECT 1 FROM sqlite_schema WHERE name=?", [table]) &&
            db.get_first_value("SELECT value FROM #{table} WHERE key='uuid'")
        ensure
          db&.close
        end
      end
      return load_existing(path, lease:, initial: true) if initialized

      files.each_key { |name| preserve_database(File.join(path, name)) }
      Library.new(path, lease:)
    rescue StandardError
      lease&.close
      raise
    end

    def preserve_database(file)
      damaged = "#{file}.damaged-#{SecureRandom.hex(6)}"
      ["", "-journal", "-wal", "-shm"].each do |suffix|
        File.rename(file + suffix, damaged + suffix) if File.exist?(file + suffix)
      end
    end

    def load_existing(path, expected = nil, lease: nil, initial: false)
      file = File.join(path, "library.sqlite3")
      backup = File.join(path, Recovery::FILE)
      recoverable = (initial || expected) && File.file?(backup) && !File.symlink?(backup)
      raise ArgumentError if File.symlink?(file)
      raise SQLite3::CorruptException if recoverable && !File.exist?(file)
      raise ArgumentError unless File.file?(file)
      writable = writable?(path)
      lease ||= lock_library(path) if writable
      check_journal_paths(path)
      # A read-only probe cannot roll back a journal left by an interrupted write.
      if writable && File.file?("#{file}-journal")
        SQLite3::Database.new(file, readwrite: true) { |db| db.get_first_value("PRAGMA schema_version") }
      end
      if recoverable
        # A zero-length SQLite database opens successfully but has no catalog.
        SQLite3::Database.new(file, readonly: true) do |db|
          if !db.get_first_value("SELECT 1 FROM sqlite_schema WHERE name='settings'") ||
              !db.get_first_value("SELECT value FROM settings WHERE key='uuid'")
            raise SQLite3::CorruptException
          end
        end
      end
      probe = Library.new(path, readonly: true)
      uuid = probe.get("uuid")
      raise ArgumentError if uuid.to_s.empty? || (expected && uuid != expected)
      yield uuid if block_given?
      probe.run("SELECT id,title,saved_at FROM media LIMIT 1")
      return probe unless writable
      if File.file?(backup) && !File.symlink?(backup)
        begin
          db = SQLite3::Database.new(backup, readwrite: true)
          raise SQLite3::CorruptException unless db.get_first_value("PRAGMA quick_check") == "ok"
          tables = db.execute("SELECT name FROM sqlite_schema WHERE type='table'").flatten
          raise SQLite3::CorruptException unless Recovery::TABLES.all? { tables.include?("copy_#{it}") }
          raise ArgumentError unless db.get_first_value("SELECT value FROM copy_settings WHERE key='uuid'") == uuid
        rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
          db&.close
          raise unless probe.first("PRAGMA quick_check").values.first == "ok"
          preserve_database(backup)
        ensure
          db.close if db && !db.closed?
        end
      end
      probe.close
      # The download worker resumes indexing after source verification.
      Library.new(path, lease:, defer_backfill: moving?)
    rescue SQLite3::ReadOnlyException
      lease&.close
      probe&.close
      raise Blocked, "journal_readonly"
    rescue StandardError
      lease&.close
      probe&.close
      raise
    end

    def lock_library(path)
      file = File.join(path, "library.lock")
      raise ArgumentError if File.symlink?(file)
      lease = File.open(file, File::RDWR | File::CREAT, 0o600)
      return lease if lease.flock(File::LOCK_EX | File::LOCK_NB)
      raise Blocked, "library_busy"
    rescue StandardError
      lease&.close
      raise
    end

    def check_journal_paths(path)
      # A super-journal may outlive both rollback journals. Only a journal
      # whose trailer points at it could still be part of that transaction.
      journals = ["library.sqlite3", Recovery::FILE].filter_map do |name|
        file = File.join(path, "#{name}-journal")
        next unless File.file?(file)
        raise Blocked, "journal_path" if File.symlink?(file)
        File.open(file, "rb") do |io|
          next if io.size < 16
          io.seek(-16, IO::SEEK_END)
          length, _, magic = io.read(16).unpack("NNa8")
          next unless magic == "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7".b
          raise Blocked, "journal_path" unless length.between?(1, [io.size - 16, 65_536].min)
          io.seek(-16 - length, IO::SEEK_END)
          io.read(length).force_encoding("UTF-8").tr("\\", "/")
        end
      end
      journals.uniq.each do |journal|
        next unless File.basename(journal).start_with?("library.sqlite3-mj")
        next unless File.exist?(File.join(path, File.basename(journal)))
        original = File.dirname(journal)
        next if File.identical?(original, path)
        @journal_path = original
        raise Blocked, "journal_path"
      end
    end

    def identity(file) = File.stat(file).then { [it.dev, it.ino] }

    def writable?(path)
      [path, File.join(path, "library.sqlite3"), File.join(path, Recovery::FILE)].all? do |item|
        !File.exist?(item) || (File.writable?(item) && (File.stat(item).mode & 0o222).positive?)
      end
    end

    def repair_identity(candidate, opening)
      path = candidate.directory
      marker = File.join(path, "library.id")
      return unless File.exist?(marker) || File.symlink?(marker)
      raise Blocked, "library_identity" if File.symlink?(marker) || !File.file?(marker)
      return File.unlink(marker) if File.zero?(marker)

      # A remount can change all file IDs. Explicit Open and Restore have
      # already checked the catalog UUID and excluded unfinished moves.
      contents = File.binread(marker, 40).to_s
      managed = contents.match?(/\A(?:Faqieh [0-9a-f]{0,32}|\x00{1,39})\z/) ||
        ("Faqieh ".start_with?(contents) && !contents.empty?) ||
        (File.identical?(path, @profile.library_path) && candidate.get("uuid") == @profile.get("library_id"))
      raise Blocked, "library_identity" unless opening && managed
      File.rename(marker, "#{marker}.damaged-#{SecureRandom.hex(6)}")
    end

    def replace(candidate, issue = nil, moved_from: nil, opening: false)
      return if issue && issue == @issue
      unless issue
        file_id = identity(File.join(candidate.directory, "library.sqlite3"))
        token = copy_identity(candidate.directory)
        if !candidate.read_only? && (!moved_from || token) && !copy_token(candidate.directory, "library.id")
          repair_identity(candidate, opening)
          token ||= copy_token(candidate.directory)
          source = copy_token(candidate.directory, "library.source")
          token ||= source if source == @profile.get("library_copy") && File.identical?(candidate.directory, @profile.library_path)
          token ||= SecureRandom.hex(16)
          mark_copy(candidate.directory, token, "library.id")
        end
        @profile.transaction do
          default = File.join(@profile.directory, "Library")
          @profile.set("library", File.identical?(candidate.directory, default) ? nil : candidate.directory)
          pending = pending_move
          if moved_from || (pending && File.identical?(candidate.directory, pending["target"]))
            @profile.set("move_copy", nil)
          end
          if moved_from
            forget_verified_copy(candidate.directory, candidate.get("uuid")) unless token
            @profile.update_move_paths("move_leftover") { it | [moved_from] }
          end
          %w[move_leftover move_partial].each do |key|
            @profile.update_move_paths(key) { |paths| paths.reject { File.identical?(it, candidate.directory) } }
          end
          @profile.set("library_id", candidate.get("uuid"))
          @profile.set("library_copy", token)
          @profile.set("library_files", JSON.generate(library_files(candidate.directory)))
        end
        @identity = file_id
        @copy_token = token
        remember_source(candidate.directory, token) if moved_from && @profile.get("move_retired")
      end
      stop
      @library, @issue = candidate, issue
      @generation += 1
      activate
      downloads.start unless read_only?
    ensure
      candidate.close unless library.equal?(candidate)
    end

    def activate
      @downloads = Downloads.new(library, @catalog, active: @active)
      @on_activate&.call(@downloads)
    end

    def marker_archives(path)
      Dir.children(path).select do |name|
        next unless name.match?(/\Alibrary\.(?:id|copy|source)\.damaged-[a-f0-9]{12}\z/)
        file = File.join(path, name)
        !File.symlink?(file) && File.file?(file)
      end
    end

    ARCHIVE_PART = /\A\.faqieh-archive-[a-f0-9]{24}\.part\z/

    # A remount can change either file ID. If recovery could not prove
    # ownership, only tolerate the recorded prefix alongside a verified
    # copy. Never unlink it, even if the parent folder kept its ID.
    def retained_archives(pending, from, target)
      return [] unless pending["from"] == from && pending["target"] == target &&
        pending["id"] == @profile.get("library_id") && copy_token(target, "library.id") == pending["token"]
      retained = pending.fetch("retained", {})
      if (saved = @profile.get("move_archive"))
        part, expected, source = JSON.parse(saved)
        if File.dirname(part) == target && File.dirname(source) == from
          retained[File.basename(part)] = [File.basename(source), !expected]
        end
      end
      return [] if retained.empty?
      archives = marker_archives(from)
      parts = retained.filter_map do |name, (original, empty)|
        file = File.join(target, name)
        next unless ARCHIVE_PART.match?(name) && archives.include?(original)
        next unless File.file?(file) && !File.symlink?(file) && (!empty || File.zero?(file))
        file if archive_prefix?(File.join(from, original), file)
      end
      if part && parts.include?(part)
        @profile.set("move_copy", JSON.generate(pending.merge("retained" => retained)))
      end
      parts
    end

    # The drive root may be unwritable even when its library is writable.
    # Stage inside the library and record the exact file before copying.
    # After a crash, never sweep by name or remove unfamiliar bytes.
    def recover_archive
      saved = @profile.get("move_archive") or return
      part, expected, source, parent = JSON.parse(saved)
      return unless ARCHIVE_PART.match?(File.basename(part))
      return unless identity(File.dirname(part)) == parent
      unless staging_absent?(part, parent)
        return unless File.file?(part) && !File.symlink?(part)
        # An interruption between exclusive creation and the second
        # profile write can only have left an empty file at this nonce.
        return if !expected && !File.zero?(part)
        found = identity(part)
        return if found.last == 0 || (expected && found != expected)
        return unless File.file?(source) && !File.symlink?(source) && archive_prefix?(source, part)
        return if File.symlink?(part) || identity(part) != found || (!expected && !File.zero?(part))
        File.unlink(part)
      end
      @profile.set("move_archive", nil)
    rescue SystemCallError, IOError
      # If the drive is away or locked, try again on the next move.
    end

    def archive_prefix?(source, part)
      File.open(source, "rb") do |original|
        File.open(part, "rb") do |copy|
          while (chunk = copy.read(64 * 1024))
            return false unless original.read(chunk.bytesize) == chunk
          end
        end
      end
      true
    end

    def copy_archive(source, target)
      raise ArgumentError if File.symlink?(source)
      raise Errno::EEXIST if File.symlink?(target) || File.exist?(target)
      part = File.join(File.dirname(target), ".faqieh-archive-#{SecureRandom.hex(12)}.part")
      raise Errno::EEXIST if File.symlink?(part) || File.exist?(part)
      parent = identity(File.dirname(part))
      @profile.set("move_archive", JSON.generate([part, nil, source, parent]))
      recorded = true
      partial = nil
      opened = false
      File.open(part, "wbx", 0o600) do |out|
        opened = true
        # Record the open handle before inspecting the path. A replacement
        # at that path is neither ours to write nor ours to remove.
        # Unix overlay mounts may report different devices for an open
        # file and its parent. Windows resolves the drive from the path.
        stat = out.stat
        partial = [Gem.win_platform? ? parent.first : stat.dev, stat.ino]
        @profile.set("move_archive", JSON.generate([part, partial, source, parent]))
        raise Blocked, "move_changed" if File.symlink?(part) || identity(part) != partial
        write_archive(source, out)
      end
      raise Blocked, "move_changed" if File.symlink?(part) || identity(part) != partial || !FileUtils.compare_file(source, part)
      Device.publish_archive(part, target)
      sync_directory(File.dirname(target))
      raise Blocked, "move_changed" if File.symlink?(target) || !FileUtils.compare_file(source, target)
    ensure
      begin
        File.unlink(part) if partial && !File.symlink?(part) && File.exist?(part) && identity(part) == partial
        @profile.set("move_archive", nil) if recorded && (!opened || staging_absent?(part, parent))
      rescue SystemCallError, SQLite3::Exception
        # The move may already have consumed the file or the drive left.
      end
    end

    def write_archive(source, out)
      IO.copy_stream(source, out)
      out.fsync
    end

    def copy_files(from, target)
      # A staging folder must not have an openable catalog until the media
      # and recovery files have been copied, even if the folder is renamed.
      (marker_archives(from) + COPY_ENTRIES).each do |name|
        original = File.join(from, name)
        next unless File.symlink?(original) || File.exist?(original)
        copy_entry(original, File.join(target, name))
      end
      @moving = "verify"
      each_copy(from, target, sync: true) do |source, copy|
        next if copy == File.join(target, "library.id")
        sync_copy(copy)
        raise IOError unless FileUtils.compare_file(source, copy)
      end
    end

    def copy_entry(source, copy)
      if File.symlink?(source)
        # Preserve personal links in the old folder. A link in place of
        # managed content needs repair before its catalog can move.
        name = File.basename(source)
        raise Blocked, "library_link" if COPY_ENTRIES.include?(name) ||
          name.match?(/\A(?:\d{3}|[a-f0-9]{2}|[a-f0-9]{64}|audio\..+|transcript\..+)\z/i)
      elsif File.directory?(source)
        Dir.mkdir(copy, 0o700)
        Dir.each_child(source) { |name| copy_entry(File.join(source, name), File.join(copy, name)) }
      else
        raise Blocked, "move_changed" unless File.file?(source)
        FileUtils.cp(source, copy)
      end
    end

    def sync_copy(copy)
      mode = File.stat(copy).mode & 0o777
      readonly = (mode & 0o200).zero?
      File.chmod(mode | 0o200, copy) if readonly
      File.open(copy, "r+", &:fsync)
    ensure
      File.chmod(mode, copy) if readonly
    end

    def sync_directory(path)
      File.open(path, &:fsync) unless Gem.win_platform?
    rescue Errno::EINVAL, Errno::ENOTSUP
      # Some removable filesystems don't support directory fsync.
    end

    def each_copy(from, target, sync: false, entries: nil, skip_links: false)
      Dir.each_child(target) do |name|
        next if name == "library.lock" || (entries && !entries.include?(name))
        source, copy = File.join(from, name), File.join(target, name)
        next if skip_links && File.symlink?(copy)
        raise Blocked, "move_changed" if File.symlink?(copy) || File.symlink?(source)
        if File.directory?(copy)
          each_copy(source, copy, sync:, skip_links:) { |a,b| yield a,b }
        else
          yield source, copy
        end
      end
      sync_directory(target) if sync
    end

    def discard_copy(path, staged)
      return false if File.symlink?(path) || identity(path) != staged
      FileUtils.remove_entry(path)
      true
    rescue SystemCallError
      # The destination may have been unplugged during the copy.
    end

    def clear_source(from, target)
      drives = [identity(from), identity(target)]
      # Retire the old catalog before deleting any audio it lists. A lock
      # must leave a complete library or a folder that cannot be opened.
      catalog = File.join(from, "library.sqlite3")
      if File.exist?(catalog)
        copy = File.join(target, "library.sqlite3")
        return if File.symlink?(catalog) || File.symlink?(copy) || !FileUtils.compare_file(catalog, copy)
        return unless drives == [identity(from), identity(target)]
        File.delete(catalog)
      end
      # When reclaiming staging space, target is the active library. Its
      # unrelated top-level entries (including links) are outside the move.
      each_copy(from, target, entries: COPY_ENTRIES + marker_archives(target), skip_links: true) do |source, copy|
        break unless drives == [identity(from), identity(target)]
        next if File.symlink?(source) || !File.file?(source)
        next unless File.realpath(source).start_with?(File.realpath(from) + File::SEPARATOR)
        next unless FileUtils.compare_file(source, copy)
        File.delete(source)
      end
      return unless drives == [identity(from), identity(target)]
      root = File.realpath(from) + File::SEPARATOR
      %w[media images].each do |name|
        folder = File.join(from, name)
        next if File.symlink?(folder) || !File.directory?(folder) || !File.realpath(folder).start_with?(root)
        Dir.glob("**/*", base: folder).sort.reverse_each do |child|
          path = File.join(folder, child)
          next if File.symlink?(path) || !File.directory?(path) || !File.realpath(path).start_with?(root)
          Dir.rmdir(path) if Dir.empty?(path)
        end
        Dir.rmdir(folder) if Dir.empty?(folder)
      end
    end
  end
end
