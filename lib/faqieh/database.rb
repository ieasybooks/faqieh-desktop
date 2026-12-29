require "fileutils"
require "monitor"
require "sqlite3"
require "json"
require "securerandom"

module Faqieh
  class Database
    attr_reader :directory

    def initialize(directory, name, readonly: false)
      @directory = File.expand_path(directory) if directory
      @readonly = readonly
      FileUtils.mkdir_p(@directory, mode: 0o700) if directory && !readonly
      @lock = Monitor.new
      @db = SQLite3::Database.new(directory ? File.join(@directory, name) : ":memory:", readonly:, results_as_hash: true)
      @db.busy_timeout = 5000
      @db.execute("PRAGMA foreign_keys=ON")
      @db.execute("PRAGMA trusted_schema=OFF")
      @db.execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT)") unless readonly
    end

    def synchronize(&block) = @lock.synchronize(&block)
    def read_only? = @readonly
    def close = @lock.synchronize { @db.close unless @db.closed? }
    def run(sql, *args) = @lock.synchronize { @db.execute(sql, args) }
    def first(...) = run(...).first
    def get(key) = first("SELECT value FROM settings WHERE key=?", key)&.fetch("value")
    def set(key, value) = run("INSERT OR REPLACE INTO settings VALUES (?, ?)", key, value)
    def transaction(&block)
      @lock.synchronize { @db.transaction(:immediate, &block) }
    rescue SQLite3::SQLException => error
      # A failed write can roll back the transaction automatically. The
      # gem's second rollback then hides the original storage error.
      raise error.cause if error.cause.is_a?(SQLite3::FullException) || error.cause.is_a?(SQLite3::IOException)
      raise
    end
  end

  class Profile < Database
    InUse = Class.new(StandardError)

    def initialize(directory, wait: 0)
      FileUtils.mkdir_p(directory, mode: 0o700)
      @session = File.open(File.join(directory, "session.lock"), File::RDWR | File::CREAT, 0o600)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      until @session.flock(File::LOCK_EX | File::LOCK_NB)
        raise InUse if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.1
      end
      super(directory, "app.sqlite3")
    rescue StandardError
      @session&.close
      raise
    end

    def close
      super
      @session.close
    end

    def language = get("language") || "ar"
    def offline? = get("offline") == "1"
    def library_path = get("library") || File.join(directory, "Library")

    # The original profile stores one absolute path for each cleanup notice.
    def move_paths(key)
      value = get(key)
      value&.start_with?("[") ? JSON.parse(value) : Array(value)
    end

    def update_move_paths(key)
      previous = move_paths(key)
      paths = yield previous
      set(key, paths.size > 1 ? JSON.generate(paths) : paths.first) unless paths == previous
    end
  end
end
