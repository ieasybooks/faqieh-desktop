require_relative "downloads"
require_relative "dialog"

module Faqieh
  class Storage
    attr_reader :library, :downloads, :issue, :generation

    def initialize(profile, catalog, active:, &on_activate)
      @on_activate = on_activate
      @profile, @catalog, @active = profile, catalog, active
      @lock = Monitor.new
      @generation = 0
      connect
    end

    def use(&block) = @lock.synchronize(&block)

    def stop
      use do
        downloads&.stop
        library&.close
      end
    end

    def poll
      use do
        path = @profile.library_path
        file = File.join(path, "library.sqlite3")
        if issue == "missing"
          connect if File.file?(file)
        elsif !issue && (!File.file?(file) || writable?(path) == library.read_only? || @identity != identity(file))
          connect
        end
      end
    rescue SQLite3::Exception, SystemCallError
      use { replace(Library.new(nil), "missing") }
    end

    def open(folder)
      use do
        path = File.realpath(folder)
        return if path == @profile.library_path && !issue
        candidate = load_existing(path)
        replace(candidate)
      end
    end

    def move(parent)
      use do
        raise ArgumentError if library.read_only?
        from = File.realpath(library.directory)
        target = File.join(File.realpath(parent), "Faqieh Library")
        raise ArgumentError if File.exist?(target) || target.start_with?(from + File::SEPARATOR)
        downloads.stop
        library.close
        begin
          Dir.mkdir(target, 0o700)
          copy_files(from, target)
          candidate = load_existing(target, @profile.get("library_id"))
          replace(candidate) { clear_source(from, target) }
        rescue StandardError
          connect
          raise
        end
      end
    end

    def restore
      use do
        raise ArgumentError unless issue == "damaged"
        Recovery.restore(@profile.library_path, @profile.get("library_id"))
        connect
      end
    end

    def damaged
      use { replace(Library.new(nil), "damaged") }
    end

    private

    def connect
      path = @profile.library_path
      id = @profile.get("library_id")
      file = File.join(path, "library.sqlite3")
      if !id && !File.exist?(file)
        replace(Library.new(path))
      elsif !File.file?(file)
        replace(Library.new(nil), File.file?(File.join(path, Recovery::FILE)) ? "damaged" : "missing")
      else
        replace(load_existing(path, id))
      end
    rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
      damaged
    rescue SQLite3::Exception, SystemCallError, ArgumentError
      replace(Library.new(nil), "missing")
    end

    def load_existing(path, expected = nil)
      file = File.join(path, "library.sqlite3")
      raise ArgumentError unless File.file?(file) && !File.symlink?(file)
      probe = Library.new(path, readonly: true)
      uuid = probe.get("uuid")
      raise ArgumentError if uuid.to_s.empty? || (expected && uuid != expected)
      probe.run("SELECT id,title,saved_at FROM media LIMIT 1")
      return probe unless writable?(path)
      backup = File.join(path, Recovery::FILE)
      if File.file?(backup) && !File.symlink?(backup)
        begin
          db = SQLite3::Database.new(backup, readonly: true)
          raise ArgumentError unless db.get_first_value("SELECT value FROM copy_settings WHERE key='uuid'") == uuid
        rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
          db&.close
          raise unless probe.first("PRAGMA quick_check").values.first == "ok"
          File.rename(backup, "#{backup}.damaged-#{SecureRandom.hex(6)}")
        ensure
          db.close if db && !db.closed?
        end
      end
      probe.close
      Library.new(path)
    rescue StandardError
      probe&.close
      raise
    end

    def identity(file) = File.stat(file).then { [it.dev, it.ino] }

    def writable?(path)
      [path, File.join(path, "library.sqlite3"), File.join(path, Recovery::FILE)].all? do |item|
        !File.exist?(item) || (File.writable?(item) && (File.stat(item).mode & 0o222).positive?)
      end
    end

    def replace(candidate, issue = nil)
      return candidate.close if issue && issue == @issue
      stop
      unless issue
        @profile.transaction do
          @profile.set("library", candidate.directory)
          @profile.set("library_id", candidate.get("uuid"))
        end
        @identity = identity(File.join(candidate.directory, "library.sqlite3"))
      end
      @library, @issue = candidate, issue
      @generation += 1
      @downloads = Downloads.new(candidate, @catalog, active: @active)
      @on_activate&.call(@downloads)
      begin
        yield if block_given?
      ensure
        @downloads.start unless candidate.read_only?
      end
    end

    def copy_files(from, target)
      %w[library.sqlite3 recovery.sqlite3 media images queue.paused queue.reserve].each do |name|
        original = File.join(from, name)
        next unless File.exist?(original)
        raise ArgumentError if File.symlink?(original)
        FileUtils.cp_r(original, target, preserve: true)
      end
      each_copy(from, target) do |source, copy|
        raise IOError unless FileUtils.compare_file(source, copy)
      end
    end

    def each_copy(from, target)
      Dir.each_child(target) do |name|
        source, copy = File.join(from, name), File.join(target, name)
        raise ArgumentError if File.symlink?(copy)
        if File.directory?(copy)
          each_copy(source, copy) { |a,b| yield a,b }
        else
          yield source, copy
        end
      end
    end

    def clear_source(from, target)
      each_copy(from, target) do |source, copy|
        next unless File.file?(source) && FileUtils.compare_file(source, copy)
        File.delete(source)
      end
    end
  end
end
