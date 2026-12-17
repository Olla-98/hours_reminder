require "date"
require "fileutils"
require "json"

module WeeklyHoursReminder
  class DashboardSnapshotStore
    def initialize(path, database_factory: SQLite3::Database)
      FileUtils.mkdir_p(File.dirname(path))
      @database = database_factory.new(path)
      @database.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS dashboard_week_snapshots (
          week_start TEXT PRIMARY KEY,
          checked_at TEXT NOT NULL,
          snapshot_json TEXT NOT NULL
        )
      SQL
    rescue StandardError
      @database&.close
      raise
    end

    def read(week_start:, max_age:, now: Time.now.utc)
      row = @database.get_first_row(
        "SELECT checked_at, snapshot_json FROM dashboard_week_snapshots WHERE week_start = ?",
        [week_start.iso8601],
      )
      return unless row

      checked_at = Time.iso8601(row[0])
      age = now - checked_at
      return if age.negative? || (max_age && age > max_age)

      snapshot = JSON.parse(row[1])
      if snapshot.is_a?(Hash) && snapshot["error_message"].is_a?(String)
        return {
          error_message: snapshot["error_message"],
          error_class: snapshot["error_class"],
          checked_at: checked_at,
        }
      end
      unless snapshot.is_a?(Hash) && snapshot["employees"].is_a?(Array)
        raise ConfigurationError, "De opgeslagen dashboardcontrole is ongeldig."
      end

      { snapshot: snapshot, checked_at: checked_at }
    rescue JSON::ParserError, ArgumentError
      raise ConfigurationError, "De opgeslagen dashboardcontrole kan niet worden gelezen."
    end

    def write(week_start:, snapshot:, checked_at: Time.now.utc)
      @database.execute(
        <<~SQL,
          INSERT INTO dashboard_week_snapshots (week_start, checked_at, snapshot_json)
          VALUES (?, ?, ?)
          ON CONFLICT(week_start) DO UPDATE SET
            checked_at = excluded.checked_at,
            snapshot_json = excluded.snapshot_json
        SQL
        [week_start.iso8601, checked_at.iso8601, JSON.generate(snapshot)],
      )
    end

    def write_failure(week_start:, error:, checked_at: Time.now.utc)
      write(
        week_start: week_start,
        snapshot: {
          "error_class" => error.class.name.split("::").last,
          "error_message" => error.message,
        },
        checked_at: checked_at,
      )
    end

    def close
      @database.close
    end
  end
end
