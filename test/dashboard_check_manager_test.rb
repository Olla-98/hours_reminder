require "minitest/autorun"
require "timeout"
require_relative "../lib/dashboard_check_manager"

class DashboardCheckManagerTest < Minitest::Test
  def test_identical_running_check_is_not_started_twice
    manager = WeeklyHoursReminder::DashboardCheckManager.new
    week_start = Date.new(2026, 12, 14)
    started = Queue.new
    finish = Queue.new

    manager.start([week_start]) do |_progress|
      started << true
      finish.pop
      "done"
    end
    started.pop
    duplicate = manager.start([week_start]) { flunk "duplicate check started" }

    assert_equal "running", duplicate[:status]
    finish << true
    status = Timeout.timeout(2) do
      loop do
        current = manager.status([week_start])
        break current if current[:status] == "completed"

        sleep 0.01
      end
    end
    assert_equal "done", status[:result]
  ensure
    finish << true if finish
  end

  def test_check_with_different_action_is_queued_instead_of_suppressed
    manager = WeeklyHoursReminder::DashboardCheckManager.new
    week_start = Date.new(2026, 12, 14)
    started = Queue.new
    finish = Queue.new
    work = lambda do |_progress|
      started << true
      finish.pop
      "done"
    end

    manager.start([week_start], scope: "test", &work)
    started.pop
    email_job = manager.start([week_start], scope: "email", &work)

    assert_equal "queued", email_job[:status]
    assert_equal "queued", manager.status([week_start])[:status]
    finish << true
    started.pop
    finish << true

    status = Timeout.timeout(2) do
      loop do
        current = manager.status([week_start])
        break current if current[:status] == "completed"

        sleep 0.01
      end
    end
    assert_equal "done", status[:result]
  ensure
    if finish
      finish << true
      finish << true
    end
  end
end
