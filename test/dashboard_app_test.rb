require "minitest/autorun"
require "rack/mock"
require "tmpdir"
require_relative "../app/dashboard_app"

class DashboardAppTest < Minitest::Test
  Employee = WeeklyHoursReminder::Employee

  class StubDashboardApp < WeeklyHoursReminder::DashboardApp
    class << self
      attr_accessor :dashboard_view_calls
      attr_accessor :send_reminder_calls
      attr_accessor :selected_week
      attr_accessor :login_code
      attr_accessor :login_email
      attr_accessor :schedule_updates
      attr_accessor :check_calls
    end

    def valid_csrf_token?
      true
    end

    def require_dashboard_login!; end

    def dashboard_view(week_start, selected_date: week_start)
      self.class.dashboard_view_calls = self.class.dashboard_view_calls.to_i + 1
      self.class.selected_week = week_start
      employee = Employee.new(
        id: "e1",
        name: '<img src=x onerror="alert(1)">',
        email: "worker@example.com",
      )
      {
        week_start: week_start,
        week_end: week_start + 6,
        employees: [employee],
        open_employees: [employee],
        submitted_count: 0,
        total_count: 1,
        progress: 0,
        latest_control: Time.new(2026, 12, 14, 8, 30),
        system_active: true,
        test_mode: true,
        selected_date: Date.new(2026, 12, 15),
        error_message: nil,
        notice_message: nil,
        current_user: { "name" => "Test medewerker" },
        schedule: { weekday: 1, hour: 8, minute: 30, installed: true },
        schedule_notice: nil,
        schedule_error: nil,
        checked_at: Time.new(2026, 12, 14, 8, 30),
      }
    end

    def start_dashboard_check(week_starts, test_mode:, send_emails:, scope:, refresh_employees:)
      self.class.check_calls ||= []
      self.class.selected_week = week_starts.first
      self.class.check_calls << {
        weeks: week_starts,
        test_mode: test_mode,
        send_emails: send_emails,
        scope: scope,
        refresh_employees: refresh_employees,
      }
    end

    def find_employee_by_email(email)
      return unless email == "worker@example.com"

      Employee.new(id: "worker-1", name: "Test medewerker", email: email)
    end

    def deliver_login_code(employee, code)
      self.class.login_code = code
      self.class.login_email = employee.email
    end

    def send_reminders(employees:, week_start:)
      self.class.send_reminder_calls = self.class.send_reminder_calls.to_i + 1
      self.class.selected_week = week_start
      { sent: employees.length, already_processed: 0, missing_email: 0 }
    end

    def fetch_week_snapshot(_configuration, _week_start)
      {
        "employees" => [{ "id" => "e1", "name" => "Test medewerker", "email" => "worker@example.com" }],
        "open_employee_ids" => ["e1"],
      }
    end

    def update_schedule(weekday:, hour:, minute:)
      self.class.schedule_updates = [weekday.to_i, hour.to_i, minute.to_i]
      { weekday: weekday.to_i, hour: hour.to_i, minute: minute.to_i, installed: true }
    end
  end

  class CsrfDashboardApp < WeeklyHoursReminder::DashboardApp
    def find_employee_by_email(_email)
      nil
    end
  end

  class FailingDeliveryDashboardApp < StubDashboardApp
    def deliver_login_code(_employee, _code)
      raise Net::SMTPAuthenticationError, "SMTP login rejected"
    end
  end

  def setup
    @database_directory = Dir.mktmpdir
    @original_database_path = ENV["DATABASE_PATH"]
    ENV["DATABASE_PATH"] = File.join(@database_directory, "dashboard.sqlite3")
    StubDashboardApp.dashboard_view_calls = 0
    StubDashboardApp.send_reminder_calls = 0
    StubDashboardApp.selected_week = nil
    StubDashboardApp.login_code = nil
    StubDashboardApp.login_email = nil
    StubDashboardApp.schedule_updates = nil
    StubDashboardApp.check_calls = []
    StubDashboardApp.rate_limit_lock.synchronize { StubDashboardApp.rate_limits.clear }
    @request = Rack::MockRequest.new(StubDashboardApp)
  end

  def teardown
    ENV["DATABASE_PATH"] = @original_database_path
    FileUtils.remove_entry(@database_directory) if @database_directory && File.exist?(@database_directory)
  end

  def test_dashboard_normalizes_any_selected_date_to_its_week
    response = @request.get("/?week_start=2026-12-15")

    assert_equal 200, response.status
    assert_empty StubDashboardApp.check_calls
    assert_includes response.body, "Weekoverzicht"
    assert_includes response.body, "Maandag 14 december 2026"
    assert_includes response.body, "Maandag 14 december 2026 t/m Zondag 20 december 2026"
    assert_includes response.body, "08:30 uur · Simplicate"
    assert_includes response.body, 'id="control-range-start" value="2026-12-15"'
    assert_includes response.body, 'id="control-range-end" value="2026-12-15"'
    assert_includes response.body, "&lt;img src=x onerror=&quot;alert(1)&quot;&gt;"
    refute_includes response.body, '<img src=x onerror="alert(1)">'
  end

  def test_date_range_within_one_week_keeps_the_week_overview
    response = @request.get("/?range_start=2026-12-15&range_end=2026-12-20")

    assert_equal 200, response.status
    assert_includes response.body, "<h2>Weekoverzicht</h2>"
    refute_includes response.body, "<h2>Periodeoverzicht</h2>"
    assert_includes response.body, "Maandag 14 december 2026 t/m Zondag 20 december 2026"
    assert_empty StubDashboardApp.check_calls
  end

  def test_test_mode_checkbox_runs_control_without_sending_emails
    response = @request.post(
      "/control",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "range_start=2026-12-15&range_end=2026-12-15&test_mode=true",
    )

    assert_equal 303, response.status
    assert_equal 0, StubDashboardApp.dashboard_view_calls
    assert_equal 0, StubDashboardApp.send_reminder_calls
    assert_equal [{
      weeks: [Date.new(2026, 12, 14)],
      test_mode: true,
      send_emails: false,
      scope: "test",
      refresh_employees: true,
    }], StubDashboardApp.check_calls
    assert_equal Date.new(2026, 12, 14), StubDashboardApp.selected_week
    assert_includes URI(response["Location"]).query, "range_start=2026-12-15"
    assert_includes URI(response["Location"]).query, "range_end=2026-12-15"
    result = @request.get(
      URI(response["Location"]).request_uri,
      "HTTP_COOKIE" => response["Set-Cookie"].split(";").first,
    )
    assert_includes result.body, "geen e-mails verstuurd"
    assert_includes result.body, 'id="control-range-start" value="2026-12-15"'
    assert_equal 1, StubDashboardApp.dashboard_view_calls
  end

  def test_unchecked_test_mode_sends_reminders_for_the_selected_week
    response = @request.post(
      "/control",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "range_start=2026-12-09&range_end=2026-12-09",
    )

    assert_equal 303, response.status
    assert_equal [{
      weeks: [Date.new(2026, 12, 7)],
      test_mode: false,
      send_emails: true,
      scope: "email",
      refresh_employees: true,
    }], StubDashboardApp.check_calls
  end

  def test_invalid_date_is_reported_as_a_bad_request
    response = @request.get("/?week_start=not-a-date")

    assert_equal 400, response.status
    assert_includes response.body, "Kies een geldige datum."
  end

  def test_login_sends_code_to_an_employee_without_an_admin_allowlist
    response = @request.post(
      "/login",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "email=worker%40example.com",
    )

    assert_equal 303, response.status
    assert_match(/\A\d{6}\z/, StubDashboardApp.login_code)
    assert_equal "worker@example.com", StubDashboardApp.login_email
    login_page = @request.get(
      URI(response["Location"]).request_uri,
      "HTTP_COOKIE" => response["Set-Cookie"].split(";").first,
    )
    assert_includes login_page.body, "mailserver de code-aanvraag aangenomen"
  end

  def test_login_does_not_show_code_entry_after_smtp_delivery_failure
    response = Rack::MockRequest.new(FailingDeliveryDashboardApp).post(
      "/login",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "email=worker%40example.com",
    )

    assert_equal 503, response.status
    assert_includes response.body, "Aanmelden lukt momenteel niet"
    refute_includes response.body, "Verificatiecode"
  end

  def test_invalid_login_email_does_not_send_a_code_or_reveal_allowlist
    response = @request.post(
      "/login",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "email=other%40example.com",
    )

    assert_equal 303, response.status
    assert_nil StubDashboardApp.login_code
    login_page = @request.get(
      URI(response["Location"]).request_uri,
      "HTTP_COOKIE" => response["Set-Cookie"].split(";").first,
    )
    assert_includes login_page.body, "mailserver de code-aanvraag aangenomen"
  end

  def test_login_code_creates_a_verified_employee_session
    login_response = @request.post(
      "/login",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "email=worker%40example.com",
    )
    cookie = login_response["Set-Cookie"].split(";").first
    verification = @request.post(
      "/verify",
      "HTTP_COOKIE" => cookie,
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "code=#{StubDashboardApp.login_code}",
    )

    assert_equal 303, verification.status
    assert_equal "/", URI(verification["Location"]).path
    dashboard = @request.get("/", "HTTP_COOKIE" => verification["Set-Cookie"].split(";").first)
    assert_equal 200, dashboard.status
    assert_equal [{
      weeks: [Date.today - (Date.today.cwday - 1)],
      test_mode: true,
      send_emails: false,
      scope: "first-login",
      refresh_employees: false,
    }], StubDashboardApp.check_calls
    assert_includes dashboard.body, "Test medewerker"
  end

  def test_refreshing_dashboard_does_not_start_a_check
    @request.get("/?week_start=2026-12-15")
    response = @request.get("/?week_start=2026-12-15")

    assert_equal 200, response.status
    assert_empty StubDashboardApp.check_calls
  end

  def test_selected_period_checks_every_week_in_test_mode_without_sending_email
    response = @request.post(
      "/control",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "range_start=2026-11-30&range_end=2026-12-31&test_mode=true",
    )

    assert_equal 303, response.status
    assert_equal [
      {
        weeks: [
          Date.new(2026, 11, 30),
          Date.new(2026, 12, 7),
          Date.new(2026, 12, 14),
          Date.new(2026, 12, 21),
          Date.new(2026, 12, 28),
        ],
        test_mode: true,
        send_emails: false,
        scope: "test",
        refresh_employees: true,
      },
    ], StubDashboardApp.check_calls
    assert_includes URI(response["Location"]).query, "range_start=2026-11-30"
    assert_includes URI(response["Location"]).query, "range_end=2026-12-31"
  end

  def test_control_rejects_reversed_dates
    response = @request.post(
      "/control",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "range_start=2026-12-31&range_end=2026-11-30&test_mode=true",
    )

    assert_equal 303, response.status
    assert_empty StubDashboardApp.check_calls
  end

  def test_selected_period_sends_email_for_each_week_when_test_mode_is_off
    response = @request.post(
      "/control",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "range_start=2026-11-30&range_end=2026-12-13&test_mode=false",
    )

    assert_equal 303, response.status
    assert_equal [{
      weeks: [Date.new(2026, 11, 30), Date.new(2026, 12, 7)],
      test_mode: false,
      send_emails: true,
      scope: "email",
      refresh_employees: true,
    }], StubDashboardApp.check_calls
  end

  def test_period_control_sends_each_open_week_only_when_test_mode_is_off
    app = StubDashboardApp.allocate
    weeks = [Date.new(2026, 11, 30), Date.new(2026, 12, 7)]

    result = app.perform_dashboard_check(
      weeks,
      test_mode: false,
      send_emails: true,
      refresh_employees: false,
      report_progress: ->(*) {},
    )

    assert_equal 2, StubDashboardApp.send_reminder_calls
    assert_equal weeks.last, StubDashboardApp.selected_week
    assert_includes result, "2 e-mail(s) verstuurd"
  end

  def test_period_rows_are_shown_in_the_same_open_hours_list
    directory = Dir.mktmpdir
    original_database_path = ENV["DATABASE_PATH"]
    ENV["DATABASE_PATH"] = File.join(directory, "dashboard.sqlite3")
    store = WeeklyHoursReminder::DashboardSnapshotStore.new(ENV["DATABASE_PATH"])
    employee = { "id" => "e2", "name" => "Lin de Vries", "email" => "lin@example.com" }
    [Date.new(2026, 11, 30), Date.new(2026, 12, 7)].each do |week_start|
      store.write(
        week_start: week_start,
        snapshot: {
          "employees" => [employee],
          "open_employee_ids" => ["e2"],
        },
      )
    end
    store.close
    store = nil

    response = @request.get("/?range_start=2026-11-30&range_end=2026-12-13")

    assert_equal 200, response.status
    assert_includes response.body, "Lin de Vries"
    assert_includes response.body, "Openstaande uren in deze periode"
    assert_includes response.body, "2 weken open"
    assert_equal 2, response.body.scan("Lin de Vries").length
    assert_includes response.body, "30 - november – 6 - december"
    assert_includes response.body, "7 - december – 13 - december"
    assert_empty StubDashboardApp.check_calls
  ensure
    store&.close
    ENV["DATABASE_PATH"] = original_database_path
    FileUtils.remove_entry(directory) if directory && File.exist?(directory)
  end

  def test_dashboard_redirects_to_login_without_a_valid_session
    response = Rack::MockRequest.new(WeeklyHoursReminder::DashboardApp).get("/")

    assert_equal 302, response.status
    assert_equal "/login", URI(response["Location"]).path
  end

  def test_login_rejects_post_without_csrf_token
    response = Rack::MockRequest.new(WeeklyHoursReminder::DashboardApp).post(
      "/login",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "email=admin%40example.com",
    )

    assert_equal 303, response.status
    assert_equal "/login", URI(response["Location"]).path
    assert_equal "session", URI(response["Location"]).query.split("=").last
  end

  def test_fresh_login_form_token_is_accepted
    request = Rack::MockRequest.new(CsrfDashboardApp)
    login_page = request.get("/login")
    token = login_page.body[/name="csrf_token" value="([^"]+)"/, 1]
    cookie = login_page["Set-Cookie"].split(";").first
    response = request.post(
      "/login",
      "HTTP_COOKIE" => cookie,
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: URI.encode_www_form("email" => "unknown@example.com", "csrf_token" => token),
    )

    assert_equal 303, response.status
    login_page = request.get(
      URI(response["Location"]).request_uri,
      "HTTP_COOKIE" => response["Set-Cookie"].split(";").first,
    )
    assert_includes login_page.body, "mailserver de code-aanvraag aangenomen"
    refute_includes login_page.body, "sessie is verlopen"
  end

  def test_schedule_form_updates_launchd_weekday_and_time
    response = @request.post(
      "/schedule",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "weekday=4&time=17%3A45",
    )

    assert_equal 303, response.status
    assert_equal [4, 17, 45], StubDashboardApp.schedule_updates
    assert_includes URI(response["Location"]).query, "Donderdag"
    assert_includes URI(response["Location"]).query, "17%3A45"
  end

  def test_schedule_form_rejects_invalid_time
    response = @request.post(
      "/schedule",
      "CONTENT_TYPE" => "application/x-www-form-urlencoded",
      input: "weekday=4&time=25%3A90",
    )

    assert_equal 303, response.status
    assert_nil StubDashboardApp.schedule_updates
    assert_includes URI.decode_www_form_component(URI(response["Location"]).query), "Kies een geldige tijd"
  end

end
