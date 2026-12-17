require "minitest/autorun"
require "tmpdir"
require_relative "../lib/weekly_hours_reminder"
require_relative "../lib/dashboard_snapshot_store"

class DashboardSnapshotStoreTest < Minitest::Test
  def test_snapshot_is_reused_until_two_hour_expiry_across_store_instances
    Dir.mktmpdir do |directory|
      path = File.join(directory, "dashboard.sqlite3")
      week_start = Date.new(2026, 12, 7)
      checked_at = Time.utc(2026, 12, 15, 10)
      snapshot = {
        "employees" => [{ "id" => "e1", "name" => "Ada", "email" => "ada@example.com" }],
        "open_employee_ids" => [],
      }

      store = WeeklyHoursReminder::DashboardSnapshotStore.new(path)
      store.write(week_start: week_start, snapshot: snapshot, checked_at: checked_at)
      store.close

      reopened_store = WeeklyHoursReminder::DashboardSnapshotStore.new(path)
      cached = reopened_store.read(
        week_start: week_start,
        max_age: 2 * 60 * 60,
        now: checked_at + (2 * 60 * 60) - 1,
      )
      expired = reopened_store.read(
        week_start: week_start,
        max_age: 2 * 60 * 60,
        now: checked_at + (2 * 60 * 60) + 1,
      )
      reopened_store.close

      assert_equal snapshot, cached[:snapshot]
      assert_equal checked_at, cached[:checked_at]
      assert_nil expired
    end
  end

  def test_snapshots_are_isolated_by_week
    Dir.mktmpdir do |directory|
      store = WeeklyHoursReminder::DashboardSnapshotStore.new(File.join(directory, "dashboard.sqlite3"))
      store.write(
        week_start: Date.new(2026, 12, 7),
        snapshot: { "employees" => [], "open_employee_ids" => [] },
      )

      assert_nil store.read(week_start: Date.new(2026, 12, 14), max_age: 7200)
    ensure
      store&.close
    end
  end

  def test_failed_checks_are_also_cached_until_expiry
    Dir.mktmpdir do |directory|
      week_start = Date.new(2026, 12, 7)
      checked_at = Time.utc(2026, 12, 15, 10)
      store = WeeklyHoursReminder::DashboardSnapshotStore.new(File.join(directory, "dashboard.sqlite3"))
      store.write_failure(
        week_start: week_start,
        error: WeeklyHoursReminder::SimplicateError.new("API is tijdelijk niet bereikbaar"),
        checked_at: checked_at,
      )

      cached = store.read(
        week_start: week_start,
        max_age: 7200,
        now: checked_at + 60,
      )
      expired = store.read(
        week_start: week_start,
        max_age: 7200,
        now: checked_at + 7201,
      )

      assert_equal "SimplicateError", cached[:error_class]
      assert_equal "API is tijdelijk niet bereikbaar", cached[:error_message]
      assert_nil expired
    ensure
      store&.close
    end
  end
end
