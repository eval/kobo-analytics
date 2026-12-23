# frozen_string_literal: true

require "sqlite3"
require "json"
require "net/http"
require "uri"
require "time"
require "fileutils"
require "nero/keyring"

# Supported platforms: macOS, Linux. All OS-specific logic uses "if mac? ... elsif linux?".
def platform
  @platform ||= Gem::Platform.local.os
end

def mac?
  platform == "darwin"
end

def linux?
  platform == "linux"
end

def ensure_supported_os!
  return if %w[darwin linux].include?(platform)
  abort "Unsupported OS. This project supports macOS and Linux only. (Detected: #{RUBY_PLATFORM})"
end

APP_NAME = "kobo-analytics"
LEGACY_APP_NAME = "kobo-sync" # the project's name before the rename

def xdg_dir(var, default)
  dir = ENV[var]
  (dir.nil? || dir.empty?) ? File.expand_path(default) : dir
end

# Config (config.yml: yours to edit) and state (sync bookkeeping, logs,
# installed script) are kept apart.
#   macOS: both in ~/.kobo-analytics
#   Linux: $XDG_CONFIG_HOME/kobo-analytics and $XDG_STATE_HOME/kobo-analytics
def config_dir
  ensure_supported_os!
  if mac?
    File.expand_path("~/.#{APP_NAME}")
  elsif linux?
    File.join(xdg_dir("XDG_CONFIG_HOME", "~/.config"), APP_NAME)
  end
end

def state_dir
  ensure_supported_os!
  if mac?
    File.expand_path("~/.#{APP_NAME}")
  elsif linux?
    File.join(xdg_dir("XDG_STATE_HOME", "~/.local/state"), APP_NAME)
  end
end

# Where earlier versions (named kobo-sync) kept state and settings together.
def legacy_dirs
  if mac?
    [File.expand_path("~/.#{LEGACY_APP_NAME}")]
  elsif linux?
    [File.join(xdg_dir("XDG_STATE_HOME", "~/.local/state"), LEGACY_APP_NAME),
      File.join(xdg_dir("XDG_CONFIG_HOME", "~/.config"), LEGACY_APP_NAME)]
  end
end

CONFIG_FILE = File.join(config_dir, "config.yml")
STATE_DIR = state_dir
STATE_DB = "#{STATE_DIR}/state.db"
DEFAULT_MIN_SESSION_SECONDS = 60

# The config as a Hash with string keys, loaded with nero so values can use
# its YAML-tags (e.g. `password: !env GRIMMORY_PASSWORD`).
def config
  @config ||= load_config
end

# By default the config is loaded leniently: a value that cannot be resolved
# (keyring entry missing or locked, env-var not set) is nil, so tasks that
# do not need the password keep working. A task that does need it calls this
# first: from then on every problem in the config is an error.
def require_secrets!
  @config_strict = true
  @config = nil
end

def load_config
  migrate_legacy!
  return {} unless File.exist?(CONFIG_FILE)
  loaded = Nero.load_file(CONFIG_FILE, all_optional: !@config_strict)
  loaded.is_a?(Hash) ? loaded : {}
rescue Nero::ParseError => e
  abort "Error: problems in #{CONFIG_FILE}:\n" + e.errors.map { |err| "  - #{err.message}" }.join("\n")
rescue Psych::SyntaxError => e
  abort "Error: #{CONFIG_FILE} is not valid YAML: #{e.message}"
end

# A setting, or nil when it is absent or blank: cfg("grimmory", "url")
def cfg(*path)
  value = config.dig(*path)
  (value.nil? || value.to_s.strip.empty?) ? nil : value
end

def min_session_seconds
  (cfg("sync", "min_session_seconds") || DEFAULT_MIN_SESSION_SECONDS).to_i
end

# true when the config has YAML-tags: then it's maintained by hand, as
# rewriting it from the tasks would replace the tags by their current values.
def config_uses_tags?
  File.exist?(CONFIG_FILE) && File.read(CONFIG_FILE).match?(/^[^#\n]*:\s+!\S/)
end

def require_writable_config!
  return unless config_uses_tags?
  abort "Error: #{CONFIG_FILE} uses YAML-tags, so it is not rewritten. Edit it by hand."
end

def render_config(values)
  line = lambda do |section, key, placeholder|
    value = values.dig(section, key)
    if value.nil? || value.to_s.strip.empty?
      "  # #{key}: #{placeholder}"
    else
      "  #{key}: #{value.is_a?(Integer) ? value : value.to_s.to_json}"
    end
  end

  <<~YAML
    # #{APP_NAME} configuration, loaded with nero (https://github.com/eval/nero).
    #
    # `rake grimmory:configure` and `rake kobo:config_volume` rewrite this file.
    # You can also edit it by hand and use nero's YAML-tags, e.g. to keep the
    # password out of this file:
    #   password: !env GRIMMORY_PASSWORD
    # ...or using the keyring:
    #   password: !secret/keyring [ grimmory, user ]
    # A file with tags is left alone by those tasks.

    grimmory:
    #{line.("grimmory", "url", "https://grimmory.example.com")}
    #{line.("grimmory", "username", "your-username")}
    #{line.("grimmory", "password", "your-password")}

    kobo:
      # Where the Kobo gets mounted (Linux)
    #{line.("kobo", "volume", "/run/media/#{current_user}/KOBOeReader")}

    sync:
      # Shorter sessions are skipped (accidental opens)
    #{line.("sync", "min_session_seconds", DEFAULT_MIN_SESSION_SECONDS)}
      # Book that receives the sessions of books Grimmory doesn't know
    #{line.("sync", "default_book_id", 123)}
  YAML
end

def write_config(values)
  FileUtils.mkdir_p(File.dirname(CONFIG_FILE))
  File.write(CONFIG_FILE, render_config(values), perm: 0o600)
  File.chmod(0o600, CONFIG_FILE) # it holds the password
  @config = nil
end

# Merge `changes` (e.g. {"kobo" => {"volume" => path}}) into the config file.
def update_config(changes)
  require_writable_config!
  merged = config.merge(changes) { |_, old, new| old.is_a?(Hash) && new.is_a?(Hash) ? old.merge(new) : new }
  write_config(merged)
end

def integer_or_string(value)
  value.to_s.match?(/\A\d+\z/) ? value.to_s.to_i : value
end

# One-time move away from the kobo-sync layout, where state.db also held the
# settings: copy the sync state (else every session would be synced again)
# and write the settings to config.yml. The old folder is left untouched.
# There can be more than one old state.db (the folder moved once on Linux):
# the one with the most synced sessions is the one that was in use.
def synced_count(path)
  db = SQLite3::Database.new(path, readonly: true)
  db.get_first_value("SELECT COUNT(*) FROM synced_sessions").to_i
rescue SQLite3::Exception
  0
ensure
  db&.close
end

def migrate_legacy!
  return if @legacy_checked
  @legacy_checked = true

  legacy_db = legacy_dirs.map { |dir| File.join(dir, "state.db") }.select { |path| File.exist?(path) }
    .max_by { |path| synced_count(path) }
  return unless legacy_db

  migrated = false
  unless File.exist?(STATE_DB)
    FileUtils.mkdir_p(STATE_DIR)
    FileUtils.cp(legacy_db, STATE_DB)
    puts "Migrated sync state: #{legacy_db} => #{STATE_DB}"
    migrated = true
  end

  unless File.exist?(CONFIG_FILE)
    old = begin
      db = SQLite3::Database.new(legacy_db, readonly: true)
      db.execute("SELECT key, value FROM config").to_h
    rescue SQLite3::Exception
      {}
    ensure
      db&.close
    end

    if old.any?
      write_config(
        "grimmory" => {"url" => old["booklore_url"], "username" => old["username"], "password" => old["password"]},
        "kobo" => {"volume" => old["kobo_volume"]},
        "sync" => {
          "min_session_seconds" => integer_or_string(old["min_session_seconds"]),
          "default_book_id" => integer_or_string(old["default_book_id"])
        }
      )
      puts "Migrated settings: #{legacy_db} => #{CONFIG_FILE}"
      migrated = true
    end
  end

  return unless migrated

  # The settings (incl. the password) now live in config.yml only
  db = SQLite3::Database.new(STATE_DB)
  db.execute("DROP TABLE IF EXISTS config")
  db.execute("VACUUM")
  db.close
  puts "#{File.dirname(legacy_db)} is no longer used and can be removed."
end

def current_user
  ENV["USER"] || ENV["LOGNAME"] || "root"
end

def kobo_volume?(path)
  File.exist?("#{path}/.kobo/KoboReader.sqlite")
end

def default_kobo_volume_candidates
  if mac?
    ["/Volumes/KOBOeReader"]
  elsif linux?
    ["/run/media/#{current_user}/KOBOeReader", "/media/#{current_user}/KOBOeReader"]
  end
end

# Find a mounted Kobo on Linux: the default paths first, then any other
# volume under the removable-media dirs (e.g. one mounted under another label).
def detect_kobo_volume
  candidates = default_kobo_volume_candidates +
    Dir.glob(["/run/media/#{current_user}/*", "/media/#{current_user}/*"]).sort
  candidates.find { |path| kobo_volume?(path) }
end

# Explicitly chosen mount paths: KOBO_VOLUME is an override for one run, so it
# comes before the path saved in config.yml.
def configured_kobo_volumes
  [ENV["KOBO_VOLUME"], cfg("kobo", "volume")].map(&:to_s).reject(&:empty?)
end

# nil when no path was chosen.
def configured_kobo_volume
  configured_kobo_volumes.first
end

def preferred_kobo_volume
  configured_kobo_volume || default_kobo_volume_candidates.first
end

def resolve_kobo_volume
  (configured_kobo_volumes + default_kobo_volume_candidates).find do |path|
    File.exist?("#{path}/.kobo/KoboReader.sqlite")
  end
end

def kobo_volume
  @kobo_volume ||= resolve_kobo_volume
end

def kobo_db
  kobo_volume && "#{kobo_volume}/.kobo/KoboReader.sqlite"
end

def kobo_mounted?
  !!kobo_volume
end

def require_kobo!
  unless kobo_mounted?
    candidates = default_kobo_volume_candidates.first(3).join(", ")
    abort "Error: Kobo not mounted. Checked: #{candidates} (or set KOBO_VOLUME or run rake kobo:config_volume)"
  end
end

def ensure_preserve_trigger!(db)
  existing = db.get_first_value(
    "SELECT name FROM sqlite_master WHERE type='trigger' AND name='PreserveAnalyticsEvents'"
  )

  if existing
    puts "✓ Trigger 'PreserveAnalyticsEvents' already installed"
  else
    puts "Installing trigger to preserve AnalyticsEvents..."
    db.execute <<~SQL
      CREATE TRIGGER PreserveAnalyticsEvents
      BEFORE DELETE ON AnalyticsEvents
      BEGIN
          SELECT RAISE(IGNORE);
      END;
    SQL
    puts "✓ Trigger installed successfully"
  end
end

# A session is identified by its LeaveContent event. open_event_id is only kept
# for reference: it is NULL for sessions without a usable OpenContent.
def ensure_synced_sessions!(db)
  db.execute <<~SQL
    CREATE TABLE IF NOT EXISTS synced_sessions (
      leave_event_id TEXT PRIMARY KEY,
      open_event_id TEXT,
      book_id INTEGER,
      synced_at TEXT,
      fallback INTEGER DEFAULT 0
    )
  SQL

  columns = db.execute("PRAGMA table_info(synced_sessions)")
  name = ->(c) { c.is_a?(Hash) ? c["name"] : c[1] }
  pk = ->(c) { (c.is_a?(Hash) ? c["pk"] : c[5]).to_i > 0 }
  return if columns.any? { |c| name.(c) == "leave_event_id" && pk.(c) }

  # Older layout: open_event_id was the primary key. Two sessions could then
  # not share an OpenContent event, which made recording a session fail after
  # it was already sent. Rebuild with leave_event_id as the key.
  fallback = columns.any? { |c| name.(c) == "fallback" } ? "fallback" : "0"
  db.transaction do
    db.execute("ALTER TABLE synced_sessions RENAME TO synced_sessions_old")
    db.execute("DROP INDEX IF EXISTS idx_synced_leave_event")
    db.execute <<~SQL
      CREATE TABLE synced_sessions (
        leave_event_id TEXT PRIMARY KEY,
        open_event_id TEXT,
        book_id INTEGER,
        synced_at TEXT,
        fallback INTEGER DEFAULT 0
      )
    SQL
    db.execute <<~SQL
      INSERT OR IGNORE INTO synced_sessions (leave_event_id, open_event_id, book_id, synced_at, fallback)
      SELECT leave_event_id, open_event_id, book_id, synced_at, #{fallback}
      FROM synced_sessions_old
      WHERE leave_event_id IS NOT NULL
    SQL
    db.execute("DROP TABLE synced_sessions_old")
  end
end

# Returns false (and says why) when the session could not be recorded, so one
# failure does not stop the sessions after it.
def record_synced(sdb, session, fallback: false)
  sdb.execute(
    "INSERT OR REPLACE INTO synced_sessions (leave_event_id, open_event_id, book_id, synced_at, fallback) VALUES (?, ?, ?, ?, ?)",
    [session[:leave_event_id], session[:open_event_id], session[:book_id], Time.now.utc.iso8601, fallback ? 1 : 0]
  )
  true
rescue SQLite3::Exception => e
  warn "  ! Session #{session[:leave_event_id]} was sent but not recorded (#{e.message}); it will be sent again next run"
  false
end

def state_db
  migrate_legacy!
  FileUtils.mkdir_p(STATE_DIR)

  db = SQLite3::Database.new(STATE_DB)
  ensure_synced_sessions!(db)
  db
end

def read_kobo_sync_url
  return nil unless kobo_volume
  config_file = "#{kobo_volume}/.kobo/Kobo/Kobo eReader.conf"
  return nil unless File.exist?(config_file)

  content = File.read(config_file)
  if content =~ /api_endpoint=(.+)/
    $1.strip
  end
end

def parse_kobo_sync_url(url)
  return nil unless url

  if url =~ %r{(https?://[^/]+)/api/kobo/([^/\s]+)}
    { base_url: $1, token: $2 }
  end
end

# Extract new (not-yet-synced, >= min_seconds) reading sessions from the Kobo.
#
# A reading session is driven by the LeaveContent event: it alone carries the
# substance (SecondsRead, PagesTurned, end progress/location). The matching
# OpenContent's Metrics are empty `{}` — it only adds start-side detail. So we
# emit a session for every LeaveContent and treat a preceding OpenContent as
# optional enrichment. When there is no OpenContent (e.g. the reader resumed
# from standby without a fresh open event), we derive the start from the leave
# event itself instead of silently dropping a real session.
#
# Dedup key is leave_event_id (the canonical end-of-session record, always
# present). Rows synced under the old scheme also stored leave_event_id, so
# this stays backward-compatible.
# How much longer than the time read plus idle time a session may last and
# still be matched with its OpenContent. In 462 real sessions the time between
# open and leave was never longer than SecondsRead + IdleTime.
STALE_OPEN_SLACK_SECONDS = 10 * 60

# An OpenContent whose LeaveContent never arrived (crash, empty battery) stays
# around. It must not become the start of a session days later.
def stale_open_event?(open_event, end_time, duration_seconds, idle_seconds)
  gap = Time.parse(end_time) - Time.parse(open_event["Timestamp"])
  gap > duration_seconds.to_f + idle_seconds.to_f + STALE_OPEN_SLACK_SECONDS
rescue ArgumentError, TypeError
  true
end

def extract_new_sessions(kobo_db, sdb, min_seconds)
  events = kobo_db.execute(<<~SQL)
    SELECT Id, Type, Timestamp, Attributes, Metrics
    FROM AnalyticsEvents
    WHERE Type IN ('OpenContent', 'LeaveContent')
    ORDER BY Timestamp ASC
  SQL

  sessions = []
  open_events = {}

  events.each do |event|
    attrs = JSON.parse(event["Attributes"]) rescue {}
    metrics = JSON.parse(event["Metrics"]) rescue {}
    volumeid = attrs["volumeid"]
    next unless volumeid

    if event["Type"] == "OpenContent"
      # Remember the most recent open for this book; only used to enrich the
      # matching LeaveContent below.
      open_events[volumeid] = event
      next
    end

    # LeaveContent: the authoritative session record.
    leave_event_id = event["Id"]

    # Every LeaveContent uses up the open event of its book, also when the
    # session was synced before: otherwise a later LeaveContent without an
    # OpenContent of its own would pick up this old one.
    open_event = open_events.delete(volumeid)

    already_synced = sdb.get_first_value(
      "SELECT 1 FROM synced_sessions WHERE leave_event_id = ?",
      leave_event_id
    )
    next if already_synced

    duration_seconds = metrics["SecondsRead"] || 0
    end_time = event["Timestamp"]
    end_progress = attrs["progress"].to_f
    end_location = "#{attrs['StartFile']}##{attrs['StartSpan']}"

    open_event = nil if open_event && stale_open_event?(open_event, end_time, duration_seconds, metrics["IdleTime"])
    if open_event
      open_attrs = JSON.parse(open_event["Attributes"]) rescue {}
      open_event_id = open_event["Id"]
      start_time = open_event["Timestamp"]
      start_progress = open_attrs["progress"].to_f
      start_location = "#{open_attrs['StartFile']}##{open_attrs['StartSpan']}"
    else
      # Orphan LeaveContent: derive start from the leave event. SecondsRead is
      # active reading time; with Kobo's small IdleTime this closely tracks the
      # real start and is accurate enough for day attribution / streaks.
      # Start-side progress/location are unknown, so mirror the end values with
      # a zero delta — conservative: never falsely advances or completes a book.
      open_event_id = nil
      start_time = (Time.parse(end_time).utc - duration_seconds).strftime("%Y-%m-%dT%H:%M:%SZ")
      start_progress = end_progress
      start_location = end_location
    end

    title = kobo_db.get_first_value(
      "SELECT Title FROM content WHERE ContentID = ? AND ContentType = 6",
      volumeid
    )

    sessions << {
      open_event_id: open_event_id,
      leave_event_id: leave_event_id,
      volume_id: volumeid,
      book_id: volumeid.to_i,
      book_title: title || "Unknown",
      start_time: start_time,
      end_time: end_time,
      duration_seconds: duration_seconds,
      start_progress: start_progress,
      end_progress: end_progress,
      progress_delta: end_progress - start_progress,
      start_location: start_location,
      end_location: end_location,
      pages_turned: metrics["PagesTurned"] || 0,
      orphan: open_event.nil?
    }
  end

  skipped = sessions.count { |s| s[:duration_seconds] < min_seconds }
  sessions.reject! { |s| s[:duration_seconds] < min_seconds }
  [sessions, skipped]
end

desc "Run the tests"
task :test do
  ruby "test/sessions_test.rb"
end

namespace :kobo do
  desc "Check if Kobo is mounted"
  task :check do
    if kobo_mounted?
      puts "✓ Kobo is mounted at #{kobo_volume}"

      db = SQLite3::Database.new(kobo_db)
      book_count = db.get_first_value("SELECT COUNT(*) FROM content WHERE ContentType = 6")
      puts "  Books: #{book_count}"

      events_count = db.get_first_value("SELECT COUNT(*) FROM AnalyticsEvents")
      puts "  AnalyticsEvents: #{events_count}"
      db.close

      sdb = state_db
      synced = sdb.get_first_value("SELECT COUNT(*) FROM synced_sessions")
      puts "  Already synced sessions: #{synced}"
      sdb.close
    else
      puts "✗ Kobo not mounted. Checked: #{default_kobo_volume_candidates.first(3).join(', ')}"
      exit 1
    end
  end

  desc "Install trigger to preserve AnalyticsEvents data"
  task :install_trigger do
    require_kobo!

    db = SQLite3::Database.new(kobo_db)
    ensure_preserve_trigger!(db)
    db.close
  end

  desc "Remove the PreserveAnalyticsEvents trigger"
  task :remove_trigger do
    require_kobo!

    db = SQLite3::Database.new(kobo_db)

    existing = db.get_first_value(
      "SELECT name FROM sqlite_master WHERE type='trigger' AND name='PreserveAnalyticsEvents'"
    )

    if existing
      db.execute("DROP TRIGGER PreserveAnalyticsEvents")
      puts "✓ Trigger removed"
    else
      puts "Trigger was not installed"
    end

    db.close
  end

  desc "Show AnalyticsEvents table schema"
  task :schema do
    require_kobo!

    db = SQLite3::Database.new(kobo_db)

    puts "=== AnalyticsEvents Schema ==="
    schema = db.get_first_value("SELECT sql FROM sqlite_master WHERE type='table' AND name='AnalyticsEvents'")
    puts schema
    puts

    puts "=== Sample Data (last 5 events) ==="
    db.results_as_hash = true
    rows = db.execute("SELECT * FROM AnalyticsEvents ORDER BY rowid DESC LIMIT 5")
    rows.each do |row|
      puts JSON.pretty_generate(row)
      puts "---"
    end

    puts
    puts "=== Event Types ==="
    types = db.execute("SELECT DISTINCT Type, COUNT(*) as count FROM AnalyticsEvents GROUP BY Type ORDER BY count DESC")
    types.each do |row|
      puts "  #{row['Type']}: #{row['count']} events"
    end

    db.close
  end

  desc "Show installed triggers"
  task :triggers do
    require_kobo!

    db = SQLite3::Database.new(kobo_db)

    triggers = db.execute("SELECT name, sql FROM sqlite_master WHERE type='trigger'")

    if triggers.empty?
      puts "No triggers installed"
    else
      puts "=== Installed Triggers ==="
      triggers.each do |name, sql|
        puts "#{name}:"
        puts "  #{sql}"
        puts
      end
    end

    db.close
  end

  desc "Set Kobo mount path (Linux). On macOS the default /Volumes/KOBOeReader is used."
  task :config_volume do
    if mac?
      puts "On macOS the default /Volumes/KOBOeReader is used."
      puts "Set KOBO_VOLUME to override."
    elsif linux?
      require_writable_config!
      current = cfg("kobo", "volume")

      if current
        puts "Current Kobo mount path: #{current}"
        print "Change it? [y/N]: "
        answer = $stdin.gets.chomp.downcase
        unless answer == "y"
          next
        end
      end

      default_path = default_kobo_volume_candidates.first
      detected = detect_kobo_volume

      if detected
        puts "Detected Kobo at: #{detected}"
        print "Use this path? [Y/n]: "
        answer = $stdin.gets.chomp.downcase
        if answer.empty? || answer == "y"
          path = detected
        else
          puts "Default suggestion: #{default_path}"
          print "Enter Kobo mount path (or press Enter for default): "
          path = $stdin.gets.chomp.strip
          path = default_path if path.empty?
        end
      else
        puts "Kobo not detected at common mount points."
        puts "Default: #{default_path}"
        print "Enter Kobo mount path (or press Enter for default): "
        path = $stdin.gets.chomp.strip
        path = default_path if path.empty?
      end

      update_config("kobo" => {"volume" => path})
      @kobo_volume = nil
      puts "✓ Kobo mount path saved: #{path}"
    end
  end
end

def ensure_kobo_volume_configured_on_linux
  return unless linux?
  return if cfg("kobo", "volume")
  Rake::Task["kobo:config_volume"].invoke
end

namespace :grimmory do
  desc "Configure Grimmory API connection"
  task :configure do
    require_writable_config!
    ensure_kobo_volume_configured_on_linux

    current_url = cfg("grimmory", "url")
    current_username = cfg("grimmory", "username")
    current_password = cfg("grimmory", "password")

    # Try to detect URL from Kobo config if no current value
    detected_url = nil
    if kobo_mounted?
      kobo_url = read_kobo_sync_url
      parsed = parse_kobo_sync_url(kobo_url)
      detected_url = parsed[:base_url] if parsed
    end

    default_url = current_url || detected_url
    if default_url
      print "Grimmory URL [#{default_url}]: "
      url_input = $stdin.gets.chomp
      url = url_input.empty? ? default_url : url_input
    else
      print "Grimmory URL (e.g., https://grimmory.example.com): "
      url = $stdin.gets.chomp
    end

    print "Username#{current_username ? " [#{current_username}]" : ""}: "
    username_input = $stdin.gets.chomp
    username = (username_input.empty? && current_username) ? current_username : username_input

    print "Password#{current_password ? " [unchanged]" : ""}: "
    system("stty -echo")
    password_input = $stdin.gets.chomp
    system("stty echo")
    puts
    password = (password_input.empty? && current_password) ? current_password : password_input

    current_min = min_session_seconds
    print "Minimum session duration in seconds [#{current_min}]: "
    min_input = $stdin.gets.chomp

    current_default_book = cfg("sync", "default_book_id")
    print "Default book ID for unknown books#{current_default_book ? " [#{current_default_book}]" : " (leave blank to skip)"}: "
    book_input = $stdin.gets.chomp

    update_config(
      "grimmory" => {"url" => url, "username" => username, "password" => password},
      "sync" => {
        "min_session_seconds" => min_input.empty? ? current_min : integer_or_string(min_input),
        "default_book_id" => book_input.empty? ? current_default_book : integer_or_string(book_input)
      }
    )

    puts "✓ Configuration saved to #{CONFIG_FILE}"
  end

  desc "Show current configuration"
  task :config do
    config # runs a pending migration before reporting
    puts "Config file: #{CONFIG_FILE}#{File.exist?(CONFIG_FILE) ? "" : " (not created yet)"}"
    puts "Grimmory URL: #{cfg("grimmory", "url") || "(not set)"}"
    puts "Username: #{cfg("grimmory", "username") || "(not set)"}"
    puts "Password: #{cfg("grimmory", "password") ? "(set)" : "(not set)"}"
    puts "Kobo mount path: #{cfg("kobo", "volume") || "(not set)"}" if linux?
    puts "Min session seconds: #{cfg("sync", "min_session_seconds") || "#{DEFAULT_MIN_SESSION_SECONDS} (default)"}"
    puts "Default book ID: #{cfg("sync", "default_book_id") || "(not set)"}"
  end
end

namespace :sync do
  desc "Show reading sessions that would be synced (dry run)"
  task :preview do
    require_kobo!

    kobo_db_conn = SQLite3::Database.new(kobo_db)
    kobo_db_conn.results_as_hash = true
    sdb = state_db
    min_seconds = min_session_seconds

    sessions, skipped = extract_new_sessions(kobo_db_conn, sdb, min_seconds)

    if sessions.empty?
      puts "No new reading sessions to sync"
    else
      puts "=== Reading Sessions to Sync (#{sessions.size}) ==="
      sessions.each do |s|
        puts "  \"#{s[:book_title]}\"#{s[:orphan] ? ' (start derived — no open event)' : ''}"
        puts "    Time: #{s[:start_time]} → #{s[:end_time]}"
        puts "    Duration: #{s[:duration_seconds]}s (#{(s[:duration_seconds] / 60.0).round(1)} min)"
        puts "    Progress: #{s[:start_progress]}% → #{s[:end_progress]}% (#{s[:progress_delta] >= 0 ? '+' : ''}#{s[:progress_delta].round(1)}%)"
        puts "    Pages turned: #{s[:pages_turned]}"
        puts
      end
    end

    puts "Skipped #{skipped} short session(s) (< #{min_seconds}s)" if skipped > 0

    kobo_db_conn.close
    sdb.close
  end

  desc "Sync reading sessions to Grimmory"
  task :run do
    require_secrets!
    require_kobo!

    sdb = state_db
    url = cfg("grimmory", "url")&.to_s
    username = cfg("grimmory", "username")&.to_s
    password = cfg("grimmory", "password")&.to_s

    unless url && username && password
      abort "Error: Grimmory not configured. Run: rake grimmory:configure"
    end

    min_seconds = min_session_seconds
    default_book_id = cfg("sync", "default_book_id")

    kobo_db_conn = SQLite3::Database.new(kobo_db)
    kobo_db_conn.results_as_hash = true

    # Reinstall the preserve trigger if a reset or firmware update removed it
    ensure_preserve_trigger!(kobo_db_conn)

    # Get JWT token
    puts "Authenticating with Grimmory..."
    auth_uri = URI.join(url, "/api/v1/auth/login")
    http = Net::HTTP.new(auth_uri.host, auth_uri.port)
    http.use_ssl = auth_uri.scheme == "https"

    auth_request = Net::HTTP::Post.new(auth_uri)
    auth_request["Content-Type"] = "application/json"
    auth_request.body = { username: username, password: password }.to_json

    auth_response = http.request(auth_request)
    unless auth_response.is_a?(Net::HTTPSuccess)
      abort "Error: Authentication failed (#{auth_response.code}): #{auth_response.body}"
    end

    auth_data = JSON.parse(auth_response.body)
    token = auth_data["accessToken"]
    puts "✓ Authenticated"

    sessions, skipped = extract_new_sessions(kobo_db_conn, sdb, min_seconds)
    puts "Skipped #{skipped} short session(s) (< #{min_seconds}s)" if skipped > 0

    if sessions.empty?
      puts "No new reading sessions to sync"
    else
      puts "Syncing #{sessions.size} reading session(s)..."

      sessions.each do |s|
        progress_delta = s[:progress_delta]

        payload = {
          bookId: s[:book_id],
          bookType: "EPUB",
          startTime: s[:start_time],
          endTime: s[:end_time],
          durationSeconds: s[:duration_seconds],
          startProgress: s[:start_progress],
          endProgress: s[:end_progress],
          progressDelta: progress_delta,
          startLocation: s[:start_location],
          endLocation: s[:end_location]
        }

        api_uri = URI.join(url, "/api/v1/reading-sessions")
        api_http = Net::HTTP.new(api_uri.host, api_uri.port)
        api_http.use_ssl = api_uri.scheme == "https"

        request = Net::HTTP::Post.new(api_uri)
        request["Content-Type"] = "application/json"
        request["Authorization"] = "Bearer #{token}"
        request.body = payload.to_json

        response = api_http.request(request)

        if response.is_a?(Net::HTTPSuccess)
          record_synced(sdb, s)
          puts "  ✓ Book #{s[:book_id]}: #{s[:duration_seconds]}s synced"
        elsif response.code == "404"
          if default_book_id
            # Retry with default book, zero out progress to avoid marking it as completed
            fallback_payload = payload.merge(
              bookId: default_book_id.to_i,
              startProgress: 0,
              endProgress: 0,
              progressDelta: 0
            )
            request2 = Net::HTTP::Post.new(api_uri)
            request2["Content-Type"] = "application/json"
            request2["Authorization"] = "Bearer #{token}"
            request2.body = fallback_payload.to_json

            retry_response = api_http.request(request2)
            if retry_response.is_a?(Net::HTTPSuccess)
              record_synced(sdb, s, fallback: true)
              puts "  ✓ \"#{s[:book_title]}\" → default book #{default_book_id}: #{s[:duration_seconds]}s synced"
            else
              puts "  ✗ \"#{s[:book_title]}\" → default book #{default_book_id}: Failed (#{retry_response.code})"
            end
          else
            # No default book — mark as synced so we don't retry
            record_synced(sdb, s, fallback: true)
            puts "  ⊘ \"#{s[:book_title]}\" skipped (not in Grimmory)"
          end
        else
          puts "  ✗ Book #{s[:book_id]}: Failed (#{response.code}): #{response.body}"
        end
      end
    end

    kobo_db_conn.close
    sdb.close
    puts "Done"
  end

  desc "Reset sync state (mark all sessions as not synced)"
  task :reset do
    sdb = state_db
    count = sdb.get_first_value("SELECT COUNT(*) FROM synced_sessions")
    sdb.execute("DELETE FROM synced_sessions")
    puts "✓ Reset #{count} synced session(s)"
    sdb.close
  end

  desc "Reset unknown/fallback sessions so they sync again"
  task :reset_unknowns do
    sdb = state_db
    count = sdb.get_first_value("SELECT COUNT(*) FROM synced_sessions WHERE fallback = 1")

    if count == 0
      puts "No fallback sessions to reset"
      sdb.close
      next
    end

    puts "This will reset #{count} fallback session(s)."
    puts "To avoid duplicates, delete the catch-all book in Grimmory first, then re-upload it."
    print "Continue? [y/N]: "
    answer = $stdin.gets.chomp.downcase

    if answer == "y"
      sdb.execute("DELETE FROM synced_sessions WHERE fallback = 1")
      puts "✓ Reset #{count} fallback session(s) — will re-sync on next run"
    else
      puts "Aborted"
    end

    sdb.close
  end

  desc "Show sync statistics"
  task :stats do
    sdb = state_db
    sdb.results_as_hash = true

    total = sdb.get_first_value("SELECT COUNT(*) FROM synced_sessions")
    puts "Total synced sessions: #{total}"

    if total > 0
      puts "\nBy book:"
      rows = sdb.execute(<<~SQL)
        SELECT book_id, COUNT(*) as sessions, MIN(synced_at) as first_sync, MAX(synced_at) as last_sync
        FROM synced_sessions
        GROUP BY book_id
        ORDER BY sessions DESC
      SQL
      rows.each do |r|
        puts "  Book #{r['book_id']}: #{r['sessions']} session(s)"
      end
    end

    sdb.close
  end
end

SUPPORT_DIR = File.expand_path("support", __dir__)
LAUNCHD_LABEL = "com.#{APP_NAME}"
LAUNCHD_PLIST = File.expand_path("~/Library/LaunchAgents/#{LAUNCHD_LABEL}.plist")
LEGACY_LAUNCHD_PLIST = File.expand_path("~/Library/LaunchAgents/com.#{LEGACY_APP_NAME}.plist")
SYSTEMD_USER_DIR = File.join(xdg_dir("XDG_CONFIG_HOME", "~/.config"), "systemd", "user")
SYSTEMD_SERVICE = "#{APP_NAME}.service"
LEGACY_SYSTEMD_SERVICE = "#{LEGACY_APP_NAME}.service"
MOUNT_SCRIPT = "#{APP_NAME}-on-mount.sh"

# Remove the launchd agent installed under the old name. Returns true if there was one.
def remove_legacy_launchd_agent
  return false unless File.exist?(LEGACY_LAUNCHD_PLIST)
  system("launchctl unload #{LEGACY_LAUNCHD_PLIST} 2>/dev/null")
  File.delete(LEGACY_LAUNCHD_PLIST)
  true
end

# Remove the systemd service and its WantedBy symlinks, under the current and
# the old name, and for whatever mount unit they were bound to. Returns true
# if anything was removed.
def remove_systemd_units
  removed = false

  [SYSTEMD_SERVICE, LEGACY_SYSTEMD_SERVICE].each do |service|
    Dir[File.join(SYSTEMD_USER_DIR, "*.mount.wants")].each do |wants_dir|
      link = File.join(wants_dir, service)
      if File.symlink?(link)
        File.delete(link)
        removed = true
      end
      Dir.rmdir(wants_dir) if Dir.empty?(wants_dir)
    end

    service_path = File.join(SYSTEMD_USER_DIR, service)
    if File.exist?(service_path)
      File.delete(service_path)
      removed = true
    end
  end

  removed
end

namespace :automation do
  desc "Install auto-sync when Kobo is mounted (launchd on macOS, systemd on Linux)"
  task :install do
    unless cfg("grimmory", "url") && cfg("grimmory", "username")
      abort "Error: Configure Grimmory first: rake grimmory:configure"
    end

    if mac?
      watch_path = preferred_kobo_volume
    elsif linux?
      # The mount point differs per distro (/run/media vs /media), so never guess:
      # use the configured path, or the Kobo if it is mounted right now.
      watch_path = configured_kobo_volume || detect_kobo_volume
      unless watch_path
        abort "Error: Kobo mount path unknown. Mount the Kobo or run: rake kobo:config_volume"
      end
    end
    kobo_db_path = "#{watch_path}/.kobo/KoboReader.sqlite"

    FileUtils.mkdir_p(STATE_DIR)

    # Install the sync script (shared between macOS and Linux)
    script_source = File.join(SUPPORT_DIR, MOUNT_SCRIPT)
    script_dest = File.join(STATE_DIR, MOUNT_SCRIPT)
    script_content = File.read(script_source)
    script_content.gsub!("{{APP_DIR}}", __dir__)
    script_content.gsub!("{{KOBO_DB}}", kobo_db_path)
    script_content.gsub!("{{LOG_FILE_PATH}}", "#{STATE_DIR}/sync.log")
    File.write(script_dest, script_content)
    File.chmod(0755, script_dest)

    if mac?
      FileUtils.mkdir_p(File.dirname(LAUNCHD_PLIST))

      remove_legacy_launchd_agent

      plist_source = File.join(SUPPORT_DIR, "#{LAUNCHD_LABEL}.plist")
      plist_content = File.read(plist_source)
      plist_content.gsub!("{{SCRIPT_PATH}}", script_dest)
      plist_content.gsub!("{{LOG_PATH}}", "#{STATE_DIR}/launchd.log")
      File.write(LAUNCHD_PLIST, plist_content)

      system("launchctl unload #{LAUNCHD_PLIST} 2>/dev/null")
      if system("launchctl load #{LAUNCHD_PLIST}")
        puts "✓ Automation installed (launchd)"
        puts "  Plist: #{LAUNCHD_PLIST}"
      else
        abort "Error: Failed to load launchd agent"
      end
    elsif linux?
      FileUtils.mkdir_p(SYSTEMD_USER_DIR)

      # Let systemd derive the mount unit name: it escapes special characters
      # in the path (e.g. "-" becomes "\x2d"), so a plain "/" => "-" is not enough
      mount_unit = begin
        IO.popen(["systemd-escape", "--path", "--suffix=mount", watch_path], &:read).to_s.strip
      rescue Errno::ENOENT
        ""
      end
      if mount_unit.empty? || !$?&.success?
        abort "Error: Could not derive systemd mount unit for #{watch_path} (is systemd-escape available?)"
      end

      # Start clean: drops a unit under the old name, and the symlink of a
      # previous mount path
      remove_systemd_units

      service_dest = File.join(SYSTEMD_USER_DIR, SYSTEMD_SERVICE)
      service_content = File.read(File.join(SUPPORT_DIR, SYSTEMD_SERVICE))
      service_content.gsub!("{{MOUNT_UNIT}}") { mount_unit }
      service_content.gsub!("{{SCRIPT_PATH}}", script_dest)
      service_content.gsub!("{{LOG_PATH}}", "#{STATE_DIR}/systemd.log")
      File.write(service_dest, service_content)

      # Create WantedBy symlink manually — the mount unit only exists when the device
      # is plugged in, so `systemctl enable` would fail with "dependency on non-existent unit"
      wants_dir = File.join(SYSTEMD_USER_DIR, "#{mount_unit}.wants")
      FileUtils.mkdir_p(wants_dir)
      FileUtils.ln_s(File.join("..", SYSTEMD_SERVICE), File.join(wants_dir, SYSTEMD_SERVICE), force: true)

      system("systemctl", "--user", "daemon-reload")
      if $?.success?
        puts "✓ Automation installed (systemd)"
        puts "  Service: #{service_dest}"
        puts "  Bound to: #{mount_unit}"
      else
        abort "Error: Failed to reload systemd. Run: systemctl --user daemon-reload"
      end
    end

    puts "  Script: #{script_dest}"
    puts "  Log: #{STATE_DIR}/sync.log"
    puts ""
    puts "Kobo sync will now run automatically when you mount your Kobo."
  end

  desc "Uninstall automation"
  task :uninstall do
    if mac?
      removed = remove_legacy_launchd_agent
      if File.exist?(LAUNCHD_PLIST)
        system("launchctl unload #{LAUNCHD_PLIST} 2>/dev/null")
        File.delete(LAUNCHD_PLIST)
        removed = true
      end
      puts removed ? "✓ Automation uninstalled (launchd)" : "Automation was not installed"
    elsif linux?
      [SYSTEMD_SERVICE, LEGACY_SYSTEMD_SERVICE].each do |service|
        next unless File.exist?(File.join(SYSTEMD_USER_DIR, service))
        system("systemctl", "--user", "stop", service, out: File::NULL, err: File::NULL)
      end

      if remove_systemd_units
        system("systemctl", "--user", "daemon-reload")
        puts "✓ Automation uninstalled (systemd)"
      else
        puts "Automation was not installed"
      end
    end

    script_path = File.join(STATE_DIR, MOUNT_SCRIPT)
    File.delete(script_path) if File.exist?(script_path)
  end

  desc "Check automation status"
  task :status do
    if mac?
      if File.exist?(LAUNCHD_PLIST)
        loaded = `launchctl list 2>/dev/null | grep #{LAUNCHD_LABEL}`.strip
        if loaded.empty?
          puts "Automation: installed but not loaded"
          puts "  Run: launchctl load #{LAUNCHD_PLIST}"
        else
          puts "✓ Automation: installed and running (launchd)"
        end
        puts "  Plist: #{LAUNCHD_PLIST}"
      else
        puts "Automation: not installed"
        puts "  Run: rake automation:install"
      end
    elsif linux?
      service_path = File.join(SYSTEMD_USER_DIR, SYSTEMD_SERVICE)
      if File.exist?(service_path)
        status = `systemctl --user is-enabled #{SYSTEMD_SERVICE} 2>/dev/null`.strip
        if status == "enabled"
          puts "✓ Automation: installed and enabled (systemd)"
        else
          puts "Automation: installed but not enabled"
        end
        puts "  Service: #{service_path}"
      else
        puts "Automation: not installed"
        puts "  Run: rake automation:install"
      end
    end
    puts "  Log: #{STATE_DIR}/sync.log"
  end

  desc "Show automation logs"
  task :logs do
    log_file = "#{STATE_DIR}/sync.log"
    if File.exist?(log_file)
      puts File.read(log_file)
    else
      puts "No logs yet"
    end
  end
end

namespace :kobo do
  desc "Set up Kobo for syncing (install trigger, check analytics)"
  task :setup do
    require_kobo!

    db = SQLite3::Database.new(kobo_db)

    # 1. Install preservation trigger
    ensure_preserve_trigger!(db)
    db.close

    # 2. Check if analytics will be gathered
    user_db = SQLite3::Database.new(kobo_db)
    privacy = user_db.get_first_value("SELECT PrivacyPermissions FROM user")
    user_db.close

    if privacy && privacy.bytesize > 4
      puts "✓ Analytics enabled (PrivacyPermissions is set)"
    else
      puts "✗ Analytics disabled (PrivacyPermissions is empty)"
      puts "  No reading events will be recorded."
      puts "  Temporarily set api_endpoint to https://storeapi.kobo.com,"
      puts "  sync with Kobo's servers, accept the privacy consent,"
      puts "  then restore the Grimmory endpoint."
    end
  end
end

desc "Default: check Kobo status"
task default: "kobo:check"
