require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "../lib/weekly_hours_reminder"

class WeeklyHoursReminderTest < Minitest::Test
  class FakeClient
    attr_reader :checked_employee_ids
    attr_reader :checked_dates

    def initialize(employees: nil, submitted_ids: ["e1"])
      @employees = employees || [
        WeeklyHoursReminder::Employee.new(id: "e1", name: "Ada", email: "ada@example.com"),
        WeeklyHoursReminder::Employee.new(id: "e2", name: "Lin", email: "lin@example.com"),
      ]
      @submitted_ids = submitted_ids
      @checked_employee_ids = []
      @checked_dates = []
    end

    def employees
      @employees.dup
    end

    def submitted?(employee_id:, date:)
      @checked_employee_ids << employee_id
      @checked_dates << date
      @submitted_ids.include?(employee_id)
    end
  end

  class FakeMailer
    attr_reader :deliveries

    def initialize
      @deliveries = []
    end

    def deliver(**details)
      @deliveries << details
    end
  end

  class FakeStore
    attr_reader :claims
    attr_reader :closed
    attr_reader :completed_weeks

    def initialize(completed_weeks: [])
      @claims = []
      @closed = false
      @completed_weeks = completed_weeks.dup
    end

    class FailingDatabase
      class << self
        attr_accessor :instance
      end

      attr_reader :closed

      def initialize(_path)
        self.class.instance = self
        @closed = false
      end

      def execute(_sql)
        raise SQLite3::SQLException, "simulated schema failure"
      end

      def close
        @closed = true
      end
    end

    def claim(**details)
      @claims << details
      true
    end

    def mark_sent(**); end
    def release(**); end
    def control_completed?(_week_start)
      @completed_weeks.include?(_week_start)
    end
    def earliest_completed_week
      value = @completed_weeks.min
      value && Date.iso8601(value)
    end
    def mark_control_completed(week_start, **)
      @completed_weeks << week_start unless control_completed?(week_start)
    end

    def close
      @closed = true
    end
  end

  class FakeHttp
    Response = Struct.new(:code, :body)
    attr_reader :last_request

    def initialize(body)
      @body = body
    end

    def start(*, **)
      yield self
    end

    def request(request)
      @last_request = request
      Response.new("200", @body)
    end
  end

  class FakeSmtp
    attr_reader :message, :from, :recipients, :starttls_enabled

    def enable_starttls_auto
      @starttls_enabled = true
    end

    def start(*)
      yield self
    end

    def send_message(message, from, recipients)
      @message = message
      @from = from
      @recipients = recipients
    end
  end

  def test_previous_week_starts_on_monday
    assert_equal Date.new(2026, 11, 2), WeeklyHoursReminder.previous_week_start(Date.new(2026, 11, 9))
    assert_equal Date.new(2026, 11, 2), WeeklyHoursReminder.previous_week_start(Date.new(2026, 11, 11))
  end

  def test_dry_run_reports_only_employees_without_a_submitted_week
    output = StringIO.new
    client = FakeClient.new
    runner = WeeklyHoursReminder::Runner.new(
      client: client,
      store: nil,
      mailer: nil,
      send_reminders: false,
      output: output,
    )

    assert_equal 1, runner.run(week_start: Date.new(2026, 11, 2))
    assert_includes output.string, "Lin <lin@example.com>"
    refute_includes output.string, "Ada <ada@example.com>"
    assert_equal %w[e1 e2], client.checked_employee_ids
  end

  def test_employee_without_email_is_still_checked_and_not_sent
    employee = WeeklyHoursReminder::Employee.new(id: "e3", name: "No Email", email: nil)
    client = FakeClient.new(employees: [employee], submitted_ids: [])
    store = FakeStore.new
    mailer = FakeMailer.new
    output = StringIO.new
    runner = WeeklyHoursReminder::Runner.new(
      client: client,
      store: store,
      mailer: mailer,
      send_reminders: true,
      output: output,
    )

    assert_equal 1, runner.run(week_start: Date.new(2026, 11, 2))
    assert_equal ["e3"], client.checked_employee_ids
    assert_empty store.claims
    assert_empty mailer.deliveries
    assert_includes output.string, "heeft geen geldig e-mailadres"
  end

  def test_sent_reminders_are_not_sent_twice_for_the_same_employee_and_week
    Dir.mktmpdir do |directory|
      store = WeeklyHoursReminder::DeliveryStore.new(File.join(directory, "reminders.sqlite3"))
      mailer = FakeMailer.new
      runner = WeeklyHoursReminder::Runner.new(
        client: FakeClient.new,
        store: store,
        mailer: mailer,
        send_reminders: true,
        output: StringIO.new,
      )
      week_start = Date.new(2026, 11, 2)

      runner.run(week_start: week_start)
      runner.run(week_start: week_start)

      assert_equal 1, mailer.deliveries.length
      assert_equal "e2", mailer.deliveries.first[:employee].id
    ensure
      store&.close
    end
  end

  def test_completed_week_control_is_not_repeated
    Dir.mktmpdir do |directory|
      store = WeeklyHoursReminder::DeliveryStore.new(File.join(directory, "reminders.sqlite3"))
      week_start = "2026-11-30"

      refute store.control_completed?(week_start)
      store.mark_control_completed(week_start)

      assert store.control_completed?(week_start)
    ensure
      store&.close
    end
  end

  def test_command_catches_up_uncompleted_weeks_and_skips_completed_weeks
    store = FakeStore.new(completed_weeks: ["2026-11-16"])
    client = FakeClient.new(submitted_ids: %w[e1 e2])
    command = WeeklyHoursReminder::Command.new(
      environment: valid_environment(
        "SEND_REMINDERS" => "true",
        "REMINDER_FROM" => "hours@example.com",
        "SMTP_ADDRESS" => "smtp.example.com",
      ),
      output: StringIO.new,
      client_factory: ->(_configuration) { client },
      store_factory: ->(_path) { store },
      mailer_factory: ->(_configuration) { FakeMailer.new },
      today: -> { Date.new(2026, 12, 14) },
    )

    command.run([])

    assert_equal(
      [Date.new(2026, 11, 23), Date.new(2026, 11, 30), Date.new(2026, 12, 7)],
      client.checked_dates.uniq,
    )
    assert_equal 4, store.completed_weeks.length
    command.run([])
    assert_equal 3, client.checked_dates.uniq.length
  ensure
    store&.close
  end

  def test_simplicate_submission_status_uses_employee_and_week_date
    records = submission_records(status: "submitted")
    records.last["status"] = "yet_to_turn_in"
    http = FakeHttp.new(JSON.generate("data" => records))
    client = WeeklyHoursReminder::SimplicateClient.new(
      subdomain: "example",
      api_key: "key",
      api_secret: "secret",
      http: http,
    )

    refute client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    assert_includes http.last_request.path, "q%5Bemployee_id%5D=e1"
    assert_includes http.last_request.path, "q%5Bstart_date%5D=2026-11-02"
    assert_equal "key", http.last_request["Authentication-Key"]
  end

  def test_all_supported_complete_statuses_mark_the_week_submitted
    records = submission_records(status: "submitted")
    records[0]["status"] = "no_registrations"
    client = client_for_submission(records)

    assert client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
  end

  def test_submission_status_requires_all_seven_days
    records = submission_records
    records.pop
    client = client_for_submission(records)

    error = assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end
    assert_includes error.message, "precies 7"
  end

  def test_submission_status_rejects_duplicate_dates
    records = submission_records
    records[-1]["date"] = records[0]["date"]
    client = client_for_submission(records)

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end
  end

  def test_submission_status_rejects_dates_outside_requested_week
    records = submission_records
    records[-1]["date"] = "2026-11-09"
    client = client_for_submission(records)

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end
  end

  def test_submission_status_rejects_another_employee_id
    records = submission_records
    records[0]["employee_id"] = "e2"
    client = client_for_submission(records)

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end
  end

  def test_unknown_status_error_includes_status_and_response_fields
    records = submission_records
    records[0]["status"] = "not_submitted_yet"
    client = client_for_submission(records)

    error = assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end

    assert_includes error.message, 'status="not_submitted_yet"'
    assert_includes error.message, "velden=date, employee_id, status"
  end

  def test_missing_status_is_reported_as_missing
    records = submission_records
    records[0].delete("status")
    client = client_for_submission(records)

    error = assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end

    assert_includes error.message, "status=ontbreekt"
  end

  def test_employee_without_email_is_returned_for_status_check
    http = FakeHttp.new(
      JSON.generate(
        "data" => [
          { "id" => "e1", "name" => "No Email" },
          { "id" => "e2", "name" => "Bad Email", "email" => "not-an-email" },
          {
            "id" => "e3",
            "name" => "Fallback Email",
            "work_email" => "",
            "person" => { "email" => "fallback@example.com" },
          },
        ],
      ),
    )

    employees = nil
    _stdout, stderr = capture_io { employees = client_with_http(http).employees }

    assert_equal %w[e1 e2 e3], employees.map(&:id)
    assert_equal [nil, nil, "fallback@example.com"], employees.map(&:email)
    assert_includes stderr, "hun uren worden wel gecontroleerd"
  end

  def test_unknown_submission_response_fails_closed
    client = WeeklyHoursReminder::SimplicateClient.new(
      subdomain: "example",
      api_key: "key",
      api_secret: "secret",
      http: FakeHttp.new('{"data":{"unknown":"value"}}'),
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: Date.new(2026, 11, 2))
    end
  end

  def test_non_object_api_response_fails_with_simplicate_error
    client = client_with_http(FakeHttp.new("[]"))

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.employees
    end
  end

  def test_configuration_rejects_invalid_boolean_and_smtp_port
    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::Configuration.new(valid_environment("SEND_REMINDERS" => "yes"))
    end

    def test_delivery_store_closes_database_when_schema_initialization_fails
      Dir.mktmpdir do |directory|
        path = File.join(directory, "reminders.sqlite3")

        assert_raises(SQLite3::SQLException) do
          WeeklyHoursReminder::DeliveryStore.new(path, database_factory: FailingDatabase)
        end
        assert FailingDatabase.instance.closed
      end
    end

    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::Configuration.new(
        valid_environment(
          "SEND_REMINDERS" => "true",
          "REMINDER_FROM" => "hours@example.com",
          "SMTP_ADDRESS" => "smtp.example.com",
          "SMTP_PORT" => "not-a-port",
        ),
      )
    end

    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::Configuration.new(valid_environment("TIMEZONE" => "../etc/passwd"))
    end
  end

  def test_command_closes_store_when_mailer_initialization_fails
    store = FakeStore.new
    command = WeeklyHoursReminder::Command.new(
      environment: valid_environment(
        "SEND_REMINDERS" => "true",
        "REMINDER_FROM" => "hours@example.com",
        "SMTP_ADDRESS" => "smtp.example.com",
      ),
      output: StringIO.new,
      client_factory: ->(_configuration) { FakeClient.new },
      store_factory: ->(_path) { store },
      mailer_factory: ->(_configuration) do
        raise WeeklyHoursReminder::ConfigurationError, "test failure"
      end,
    )

    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      command.run(["--week-start", "2026-11-02"])
    end
    assert store.closed
  end

  def test_command_dry_run_does_not_initialize_store_or_mailer
    command = WeeklyHoursReminder::Command.new(
      environment: valid_environment,
      output: StringIO.new,
      client_factory: ->(_configuration) { FakeClient.new },
      store_factory: ->(_path) { flunk "dry-run must not open the database" },
      mailer_factory: ->(_configuration) { flunk "dry-run must not initialize SMTP" },
    )

    assert_equal 1, command.run(["--week-start", "2026-11-02"])
  end

  def test_command_help_does_not_require_configuration
    output = StringIO.new
    command = WeeklyHoursReminder::Command.new(environment: {}, output: output)

    assert_equal 0, command.run(["--help"])
    assert_includes output.string, "--week-start DATE"
    assert_includes output.string, "--from-week-start DATE"
  end

  def test_mailer_sends_reminder_to_employee_using_starttls
    smtp = FakeSmtp.new
    mailer = WeeklyHoursReminder::Mailer.new(
      from: "hours@example.com",
      smtp_address: "smtp.example.com",
      smtp_port: 587,
      username: "user",
      password: "password",
      authentication: "plain",
      starttls: true,
      smtp_factory: ->(_address, _port) { smtp },
    )
    employee = WeeklyHoursReminder::Employee.new(id: "e2", name: "Lin", email: "lin@example.com")

    mailer.deliver(employee: employee, week_start: Date.new(2026, 11, 2), week_end: Date.new(2026, 11, 8))

    assert_equal "hours@example.com", smtp.from
    assert_equal "lin@example.com", smtp.recipients
    assert_includes smtp.message, "Subject: Herinnering urenregistratie: week van 02-11-2026"
    assert_includes smtp.message, "Beste Lin,"
    assert_includes smtp.message, "van 02-11-2026 tot en met 08-11-2026"
    assert_includes smtp.message, "Controleer je urenregistratie en dien de urenweek in via Simplicate."
    assert smtp.starttls_enabled
  end

  def test_mailer_sends_one_time_login_code
    smtp = FakeSmtp.new
    mailer = WeeklyHoursReminder::Mailer.new(
      from: "hours@example.com",
      smtp_address: "smtp.example.com",
      smtp_port: 587,
      username: "user",
      password: "password",
      authentication: "plain",
      starttls: true,
      smtp_factory: ->(_address, _port) { smtp },
    )
    employee = WeeklyHoursReminder::Employee.new(id: "e2", name: "Lin", email: "lin@example.com")

    mailer.deliver_login_code(employee: employee, code: "123456")

    assert_equal "lin@example.com", smtp.recipients
    assert_includes smtp.message, "Subject: Eenmalige inlogcode voor Hours Reminder"
    assert_includes smtp.message, "123456"
    assert_includes smtp.message, "10 minuten geldig"
  end

  private

  def submission_records(employee_id: "e1", week_start: Date.new(2026, 11, 2), status: "no_hours")
    (0..6).map do |offset|
      {
        "employee_id" => employee_id,
        "date" => (week_start + offset).iso8601,
        "status" => status,
      }
    end
  end

  def client_for_submission(records)
    client_with_http(FakeHttp.new(JSON.generate("data" => records)))
  end

  def client_with_http(http)
    WeeklyHoursReminder::SimplicateClient.new(
      subdomain: "example",
      api_key: "key",
      api_secret: "secret",
      http: http,
    )
  end

  def valid_environment(overrides = {})
    {
      "SIMPLICATE_SUBDOMAIN" => "example",
      "SIMPLICATE_API_KEY" => "key",
      "SIMPLICATE_API_SECRET" => "secret",
      "TIMEZONE" => "Europe/Amsterdam",
      "DATABASE_PATH" => "var/reminders.sqlite3",
      "SEND_REMINDERS" => "false",
      "REMINDER_EMPLOYEE_IDS" => "",
    }.merge(overrides)
  end
end
