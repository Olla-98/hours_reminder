require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/dashboard_schedule"
require_relative "../lib/weekly_hours_reminder"

class DashboardScheduleTest < Minitest::Test
  FakeStatus = Struct.new(:success?)

  def test_update_changes_and_reloads_the_installed_launch_agent
    Dir.mktmpdir do |directory|
      path = File.join(directory, "hours-reminder.plist")
      FileUtils.cp(
        File.expand_path("../config/launchd/com.olla98.hours-reminder.plist", __dir__),
        path,
      )
      commands = []
      command_runner = lambda do |*command|
        commands << command
        if command.first == "/bin/launchctl"
          success = command[1] != "print"
          ["", "", FakeStatus.new(success)]
        else
          Open3.capture3(*command)
        end
      end
      schedule = WeeklyHoursReminder::DashboardSchedule.new(
        path: path,
        command_runner: command_runner,
      )

      result = schedule.update(weekday: "4", hour: "17", minute: "45")

      assert_equal({ weekday: 4, hour: 17, minute: 45, installed: true }, result)
      assert_includes commands, ["/bin/launchctl", "bootstrap", "gui/#{Process.uid}", path]
      _output, _error, interval_status = Open3.capture3(
        "plutil", "-extract", "StartInterval", "raw", "-o", "-", path,
      )
      refute interval_status.success?
    end
  end

  def test_update_fails_clearly_when_launch_agent_is_not_installed
    schedule = WeeklyHoursReminder::DashboardSchedule.new(path: "/missing/hours-reminder.plist")

    error = assert_raises(WeeklyHoursReminder::ConfigurationError) do
      schedule.update(weekday: 1, hour: 8, minute: 30)
    end

    assert_includes error.message, "niet geïnstalleerd"
  end

  def test_update_rejects_out_of_range_schedule_values
    schedule = WeeklyHoursReminder::DashboardSchedule.new(path: "/missing/hours-reminder.plist")

    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      schedule.update(weekday: 7, hour: 25, minute: 60)
    end
  end
end
