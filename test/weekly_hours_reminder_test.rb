require "minitest/autorun"
require "stringio"
require "tmpdir"

require_relative "../lib/weekly_hours_reminder"

class WeeklyHoursReminderTest < Minitest::Test
  WEEK_START = Date.new(2026, 11, 2)

  class FakeClient
    def initialize(employees: nil, statuses: nil)
      @employees = employees || [
        WeeklyHoursReminder::Employee.new(
          id: "e1",
          name: "Ada",
          email: "ada@example.com"
        ),
        WeeklyHoursReminder::Employee.new(
          id: "e2",
          name: "Lin",
          email: "lin@example.com"
        )
      ]

      @statuses = statuses || {
        "e1" => true,
        "e2" => false
      }
    end

    def employees
      @employees.dup
    end

    def submitted?(employee_id:, date:)
      @statuses.fetch(employee_id)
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

  class FakeHttp
    Response = Struct.new(:code, :body)

    attr_reader :last_request

    def initialize(body:, code: "200")
      @body = body
      @code = code
    end

    def start(*, **)
      yield self
    end

    def request(request)
      @last_request = request
      Response.new(@code, @body)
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

  def api_records(employee_id: "e1", statuses: nil)
    statuses ||= Array.new(7, "submitted")

    (0..6).map do |offset|
      {
        "employee_id" => employee_id,
        "date" => (WEEK_START + offset).iso8601,
        "status" => statuses[offset]
      }
    end
  end

  def build_api_client(body:, code: "200")
    WeeklyHoursReminder::SimplicateClient.new(
      subdomain: "example",
      api_key: "key",
      api_secret: "secret",
      http: FakeHttp.new(body: body, code: code),
      sleeper: ->(_seconds) {}
    )
  end

  def test_previous_week_starts_on_monday
    assert_equal(
      Date.new(2026, 11, 2),
      WeeklyHoursReminder.previous_week_start(Date.new(2026, 11, 9))
    )

    assert_equal(
      Date.new(2026, 11, 2),
      WeeklyHoursReminder.previous_week_start(Date.new(2026, 11, 11))
    )
  end

  def test_dry_run_reports_only_employees_without_a_submitted_week
    output = StringIO.new

    runner = WeeklyHoursReminder::Runner.new(
      client: FakeClient.new,
      store: nil,
      mailer: nil,
      send_reminders: false,
      output: output
    )

    assert_equal 1, runner.run(week_start: WEEK_START)
    assert_includes output.string, "Lin <lin@example.com>"
    refute_includes output.string, "Ada <ada@example.com>"
  end

  def test_dry_run_does_not_send_email
    output = StringIO.new
    mailer = FakeMailer.new

    runner = WeeklyHoursReminder::Runner.new(
      client: FakeClient.new,
      store: nil,
      mailer: mailer,
      send_reminders: false,
      output: output
    )

    runner.run(week_start: WEEK_START)

    assert_empty mailer.deliveries
  end

  def test_missing_email_does_not_prevent_employee_status_check
    employee = WeeklyHoursReminder::Employee.new(
      id: "e3",
      name: "No Email",
      email: nil
    )

    client = FakeClient.new(
      employees: [employee],
      statuses: { "e3" => false }
    )

    output = StringIO.new

    runner = WeeklyHoursReminder::Runner.new(
      client: client,
      store: nil,
      mailer: nil,
      send_reminders: false,
      output: output
    )

    assert_equal 1, runner.run(week_start: WEEK_START)
    assert_includes output.string, "geen geldig e-mailadres"
  end

  def test_sent_reminders_are_not_sent_twice_for_same_employee_and_week
    Dir.mktmpdir do |directory|
      store = WeeklyHoursReminder::DeliveryStore.new(
        File.join(directory, "reminders.sqlite3")
      )

      mailer = FakeMailer.new

      runner = WeeklyHoursReminder::Runner.new(
        client: FakeClient.new,
        store: store,
        mailer: mailer,
        send_reminders: true,
        output: StringIO.new
      )

      runner.run(week_start: WEEK_START)
      runner.run(week_start: WEEK_START)

      assert_equal 1, mailer.deliveries.length
      assert_equal "e2", mailer.deliveries.first[:employee].id
    ensure
      store&.close
    end
  end

  def test_delivery_claim_can_be_released_after_failure
    Dir.mktmpdir do |directory|
      store = WeeklyHoursReminder::DeliveryStore.new(
        File.join(directory, "reminders.sqlite3")
      )

      assert store.claim(
        employee_id: "e2",
        week_start: WEEK_START.iso8601
      )

      store.release(
        employee_id: "e2",
        week_start: WEEK_START.iso8601
      )

      assert store.claim(
        employee_id: "e2",
        week_start: WEEK_START.iso8601
      )
    ensure
      store&.close
    end
  end

  def test_submission_status_uses_employee_and_week_dates
    records = api_records(
      employee_id: "e1",
      statuses: Array.new(7, "yet_to_turn_in")
    )

    http = FakeHttp.new(
      body: JSON.generate("data" => records)
    )

    client = WeeklyHoursReminder::SimplicateClient.new(
      subdomain: "example",
      api_key: "key",
      api_secret: "secret",
      http: http,
      sleeper: ->(_seconds) {}
    )

    refute client.submitted?(
      employee_id: "e1",
      date: WEEK_START
    )

    assert_includes http.last_request.path,
                    "q%5Bemployee_id%5D=e1"

    assert_includes http.last_request.path,
                    "q%5Bstart_date%5D=2026-11-02"

    assert_equal "key",
                 http.last_request["Authentication-Key"]

    assert_equal "secret",
                 http.last_request["Authentication-Secret"]
  end

  def test_week_with_submitted_and_no_hours_is_complete
    records = api_records(
      statuses: [
        "submitted",
        "submitted",
        "no_hours",
        "submitted",
        "no_hours",
        "submitted",
        "submitted"
      ]
    )

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert client.submitted?(
      employee_id: "e1",
      date: WEEK_START
    )
  end

  def test_unknown_status_fails_closed
    records = api_records
    records[3]["status"] = "no_registrations"

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_missing_day_fails_closed
    records = api_records
    records.pop

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_duplicate_day_fails_closed
    records = api_records
    records[6]["date"] = records[5]["date"]

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_wrong_employee_fails_closed
    records = api_records
    records[2]["employee_id"] = "another-employee"

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_date_outside_requested_week_fails_closed
    records = api_records
    records[4]["date"] = "2026-11-09"

    client = build_api_client(
      body: JSON.generate("data" => records)
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_invalid_json_fails_closed
    client = build_api_client(body: "not-json")

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_http_error_fails_closed
    client = build_api_client(
      body: '{"data":[]}',
      code: "401"
    )

    assert_raises(WeeklyHoursReminder::SimplicateError) do
      client.submitted?(employee_id: "e1", date: WEEK_START)
    end
  end

  def test_api_requires_credentials
    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::SimplicateClient.new(
        subdomain: "",
        api_key: "key",
        api_secret: "secret"
      )
    end
  end

  def test_week_start_must_be_monday
    client = FakeClient.new

    runner = WeeklyHoursReminder::Runner.new(
      client: client,
      store: nil,
      mailer: nil,
      send_reminders: false,
      output: StringIO.new
    )

    assert_raises(ArgumentError) do
      runner.run(week_start: Date.new(2026, 11, 3))
    end
  end

  def test_unknown_employee_filter_fails
    runner = WeeklyHoursReminder::Runner.new(
      client: FakeClient.new,
      store: nil,
      mailer: nil,
      send_reminders: false,
      employee_ids: ["unknown"],
      output: StringIO.new
    )

    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      runner.run(week_start: WEEK_START)
    end
  end

  def test_mailer_builds_message_and_uses_starttls
    smtp = FakeSmtp.new

    mailer = WeeklyHoursReminder::Mailer.new(
      from: "hours@example.com",
      smtp_address: "smtp.example.com",
      smtp_port: 587,
      username: "user",
      password: "password",
      authentication: "plain",
      starttls: true,
      smtp_factory: ->(_address, _port) { smtp }
    )

    employee = WeeklyHoursReminder::Employee.new(
      id: "e2",
      name: "Lin",
      email: "lin@example.com"
    )

    mailer.deliver(
      employee: employee,
      week_start: WEEK_START,
      week_end: WEEK_START + 6
    )

    assert_equal "hours@example.com", smtp.from
    assert_equal "lin@example.com", smtp.recipients

    assert_includes smtp.message,
                    "Subject: Herinnering urenregistratie: week van 02-11-2026"

    assert_includes smtp.message, "Beste Lin,"
    assert_includes smtp.message, "02-11-2026"
    assert_includes smtp.message, "08-11-2026"
    assert smtp.starttls_enabled
  end

  def test_mailer_rejects_missing_sender
    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::Mailer.new(
        from: "",
        smtp_address: "smtp.example.com",
        smtp_port: 587,
        username: "",
        password: "",
        authentication: "plain",
        starttls: true
      )
    end
  end

  def test_mailer_rejects_invalid_authentication
    assert_raises(WeeklyHoursReminder::ConfigurationError) do
      WeeklyHoursReminder::Mailer.new(
        from: "hours@example.com",
        smtp_address: "smtp.example.com",
        smtp_port: 587,
        username: "",
        password: "",
        authentication: "unknown",
        starttls: true
      )
    end
  end
end