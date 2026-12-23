# frozen_string_literal: true

require "minitest/autorun"
require "rake"

load File.expand_path("../Rakefile", __dir__)

class SessionsTest < Minitest::Test
  BOOK = "42"

  def setup
    @kobo = SQLite3::Database.new(":memory:")
    @kobo.results_as_hash = true
    @kobo.execute("CREATE TABLE AnalyticsEvents (Id TEXT, Type TEXT, Timestamp TEXT, Attributes TEXT, Metrics TEXT)")
    @kobo.execute("CREATE TABLE content (ContentID TEXT, ContentType INTEGER, Title TEXT)")
    @kobo.execute("INSERT INTO content VALUES (?, 6, 'A book')", [BOOK])

    @state = SQLite3::Database.new(":memory:")
    ensure_synced_sessions!(@state)
  end

  def open(id, time, progress:, book: BOOK)
    event(id, "OpenContent", time, { volumeid: book, progress: progress, StartFile: "f", StartSpan: id }, {})
  end

  def leave(id, time, progress:, seconds:, idle: 0, book: BOOK)
    event(id, "LeaveContent", time, { volumeid: book, progress: progress, StartFile: "f", StartSpan: id },
      { SecondsRead: seconds, IdleTime: idle, PagesTurned: 1 })
  end

  def event(id, type, time, attrs, metrics)
    @kobo.execute("INSERT INTO AnalyticsEvents VALUES (?, ?, ?, ?, ?)", [id, type, time, attrs.to_json, metrics.to_json])
  end

  def sessions(min_seconds: 60)
    extract_new_sessions(@kobo, @state, min_seconds).first
  end

  def sync!
    sessions.each { |s| assert record_synced(@state, s) }
  end

  def test_pairs_leave_with_its_open
    open("o1", "2026-12-01T10:00:00Z", progress: 10)
    leave("l1", "2026-12-01T10:10:00Z", progress: 15, seconds: 600)

    s = sessions.fetch(0)
    assert_equal "o1", s[:open_event_id]
    assert_equal "2026-12-01T10:00:00Z", s[:start_time]
    assert_equal 5.0, s[:progress_delta]
    refute s[:orphan]
  end

  def test_orphan_derives_start_from_seconds_read
    leave("l2", "2026-12-02T20:05:00Z", progress: 18, seconds: 300)

    s = sessions.fetch(0)
    assert_nil s[:open_event_id]
    assert_equal "2026-12-02T20:00:00Z", s[:start_time]
    assert_equal 0.0, s[:progress_delta]
    assert s[:orphan]
  end

  def test_orphan_does_not_take_the_open_of_a_synced_session
    open("o1", "2026-12-01T10:00:00Z", progress: 10)
    leave("l1", "2026-12-01T10:10:00Z", progress: 15, seconds: 600)
    sync!
    leave("l2", "2026-12-01T12:05:00Z", progress: 18, seconds: 300)

    found = sessions
    assert_equal ["l2"], found.map { |s| s[:leave_event_id] }
    assert_nil found[0][:open_event_id]
    assert_equal "2026-12-01T12:00:00Z", found[0][:start_time]
    assert_equal 0.0, found[0][:progress_delta]

    sync!
    assert_empty sessions
  end

  def test_open_without_leave_does_not_stretch_a_later_session
    open("o1", "2026-12-01T10:00:00Z", progress: 10)
    leave("l2", "2026-12-05T20:05:00Z", progress: 18, seconds: 300)

    s = sessions.fetch(0)
    assert_nil s[:open_event_id]
    assert_equal "2026-12-05T20:00:00Z", s[:start_time]
    assert s[:orphan]
  end

  def test_idle_time_counts_towards_the_length_of_a_session
    open("o1", "2026-12-01T10:00:00Z", progress: 10)
    leave("l1", "2026-12-01T13:00:00Z", progress: 20, seconds: 1800, idle: 9000)

    assert_equal "o1", sessions.fetch(0)[:open_event_id]
  end

  def test_books_are_paired_separately
    open("oa", "2026-12-01T10:00:00Z", progress: 10, book: "1")
    open("ob", "2026-12-01T10:01:00Z", progress: 50, book: "2")
    leave("la", "2026-12-01T10:20:00Z", progress: 12, seconds: 600, book: "1")
    leave("lb", "2026-12-01T10:30:00Z", progress: 55, seconds: 1700, book: "2")

    pairs = sessions.to_h { |s| [s[:leave_event_id], s[:open_event_id]] }
    assert_equal({ "la" => "oa", "lb" => "ob" }, pairs)
  end

  def test_short_session_uses_up_its_open
    open("o1", "2026-12-01T10:00:00Z", progress: 10)
    leave("l1", "2026-12-01T10:00:20Z", progress: 10, seconds: 20)
    leave("l2", "2026-12-01T11:05:00Z", progress: 18, seconds: 300)

    found, skipped = extract_new_sessions(@kobo, @state, 60)
    assert_equal 1, skipped
    assert_equal ["l2"], found.map { |s| s[:leave_event_id] }
    assert_nil found[0][:open_event_id]
  end

  def test_old_state_table_is_rebuilt_with_its_rows
    old = SQLite3::Database.new(":memory:")
    old.execute("CREATE TABLE synced_sessions (open_event_id TEXT PRIMARY KEY, leave_event_id TEXT, book_id INTEGER, synced_at TEXT)")
    old.execute("ALTER TABLE synced_sessions ADD COLUMN fallback INTEGER DEFAULT 0")
    old.execute("CREATE INDEX idx_synced_leave_event ON synced_sessions(leave_event_id)")
    old.execute("INSERT INTO synced_sessions VALUES ('o1', 'l1', 42, 't', 0)")
    old.execute("INSERT INTO synced_sessions VALUES (NULL, 'l2', 42, 't', 1)")
    old.execute("INSERT INTO synced_sessions VALUES (NULL, 'l3', 42, 't', 0)")

    ensure_synced_sessions!(old)
    ensure_synced_sessions!(old)

    rows = old.execute("SELECT leave_event_id, open_event_id, fallback FROM synced_sessions ORDER BY leave_event_id")
    assert_equal [["l1", "o1", 0], ["l2", nil, 1], ["l3", nil, 0]], rows
    # Two sessions may now refer to the same OpenContent.
    assert record_synced(old, { leave_event_id: "l4", open_event_id: "o1", book_id: 42 })
  end
end
