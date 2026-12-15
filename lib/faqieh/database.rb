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
      # SQLITE_FULL can roll back the transaction automatically. The gem's
      # second rollback then hides the error needed by the disk-space pause.
      raise error.cause if error.cause.is_a?(SQLite3::FullException)
      raise
    end
  end

  class Profile < Database
    def initialize(directory)
      super(directory, "app.sqlite3")
    end

    def language = get("language") || "ar"
    def offline? = get("offline") == "1"
    def library_path = get("library") || File.join(directory, "Library")
  end
end
