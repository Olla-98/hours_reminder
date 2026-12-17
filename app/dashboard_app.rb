require "bundler/setup"
require "dotenv/load"
require "sinatra/base"
require "date"
require "erb"
require "fileutils"
require "rack/session/cookie"
require "securerandom"
require "stringio"
require "thread"
require_relative "../lib/weekly_hours_reminder"
require_relative "../lib/dashboard_schedule"
require_relative "../lib/dashboard_snapshot_store"
require_relative "../lib/dashboard_check_manager"

module WeeklyHoursReminder
  class DashboardApp < Sinatra::Base
    SESSION_SECRET = begin
      configured_secret = ENV["DASHBOARD_SESSION_SECRET"].to_s
      if !configured_secret.empty? && configured_secret.bytesize < 64
        raise ArgumentError, "DASHBOARD_SESSION_SECRET moet minimaal 64 tekens bevatten."
      end
      if configured_secret.empty?
        secret_path = File.expand_path("../var/dashboard_session_secret", __dir__)
        FileUtils.mkdir_p(File.dirname(secret_path))
        begin
          File.open(secret_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write(SecureRandom.hex(64))
          end
        rescue Errno::EEXIST
          nil
        end
        File.chmod(0o600, secret_path)
        configured_secret = File.read(secret_path).strip
        if configured_secret.bytesize < 64
          raise ArgumentError, "Opgeslagen dashboard-sessiesleutel is ongeldig."
        end
      end
      configured_secret
    end.freeze
    AUTH_CHALLENGE_SECONDS = 10 * 60
    AUTH_SESSION_SECONDS = 8 * 60 * 60
    OTP_MAX_ATTEMPTS = 5
    RATE_LIMIT_SECONDS = 15 * 60
    LOGIN_RATE_LIMIT = 5
    EMPLOYEE_DIRECTORY_CACHE_SECONDS = 2 * 60 * 60

    set :root, File.expand_path("..", __dir__)
    set :views, File.join(root, "views")
    set :public_folder, File.join(root, "public")
    set :bind, ENV.fetch("DASHBOARD_HOST", "127.0.0.1")
    set :port, ENV.fetch("DASHBOARD_PORT", "4567").to_i
    use Rack::Session::Cookie,
        key: "hours_reminder.session",
        secret: SESSION_SECRET,
        httponly: true,
        same_site: :lax,
        secure: ENV["DASHBOARD_COOKIE_SECURE"] == "true"

    before do
      if request.post? && !valid_csrf_token?
        session.clear
        redirect "/login?error=session"
      end
      require_dashboard_login! unless %w[/login /verify].include?(request.path_info)
    end

    get "/login" do
      redirect "/" if dashboard_user
      error_message = "Je sessie is verlopen. Vul je e-mailadres opnieuw in." if params[:error] == "session"
      challenge = session[:otp_challenge]
      erb :login, locals: login_page_locals(
        error_message: error_message,
        notice_message: session.delete(:login_notice),
        show_code: params[:step] == "code" && !challenge.nil?,
        email: challenge && challenge["email"],
      )
    end

    post "/login" do
      enforce_login_rate_limit!
      email = params[:email].to_s.strip.downcase
      employee = find_employee_by_email(email)
      if employee
        code = format("%06d", SecureRandom.random_number(1_000_000))
        deliver_login_code(employee, code)
        session[:otp_challenge] = {
          "employee_id" => employee.id,
          "name" => employee.name,
          "email" => employee.email.downcase,
          "digest" => otp_digest(code),
          "expires_at" => Time.now.to_i + AUTH_CHALLENGE_SECONDS,
          "attempts" => 0,
        }
      end

      session[:login_notice] =
        "Als dit e-mailadres bij een Simplicate-medewerker hoort, heeft de mailserver de code-aanvraag aangenomen. Controleer ook spam en quarantaine."
      redirect "/login?step=code"
    rescue StandardError => error
      warn "Dashboard-loginverzoek mislukt: #{error.class}: #{error.message}"
      status 503
      erb :login, locals: login_page_locals(
        error_message: "Aanmelden lukt momenteel niet. Controleer de dashboardconfiguratie.",
        show_code: false,
        email: params[:email].to_s,
      )
    end

    post "/verify" do
      challenge = session[:otp_challenge]
      if challenge.nil? ||
         challenge["expires_at"].to_i < Time.now.to_i ||
         challenge["attempts"].to_i >= OTP_MAX_ATTEMPTS
        session.delete(:otp_challenge)
        erb :login, locals: login_page_locals(
          error_message: "De code is ongeldig of verlopen. Vraag een nieuwe code aan.",
          email: challenge && challenge["email"],
        )
      elsif secure_digest_match?(challenge["digest"], otp_digest(params[:code].to_s))
        session.delete(:otp_challenge)
        session[:user] = {
          "employee_id" => challenge["employee_id"],
          "name" => challenge["name"],
          "email" => challenge["email"],
          "expires_at" => Time.now.to_i + AUTH_SESSION_SECONDS,
        }
        session[:csrf_token] = SecureRandom.hex(32)
        session[:refresh_dashboard_on_next_request] = true
        redirect "/"
      else
        challenge["attempts"] = challenge["attempts"].to_i + 1
        session[:otp_challenge] = challenge
        erb :login, locals: login_page_locals(
          error_message: "De code is ongeldig of verlopen. Probeer het opnieuw.",
          show_code: true,
          email: challenge["email"],
        )
      end
    end

    post "/logout" do
      session.clear
      redirect "/login"
    end

    get "/" do
      range_start, range_end = dashboard_range(params)
      selected_date = range_start
      week_start = monday_for(selected_date)
      if session.delete(:refresh_dashboard_on_next_request) == true
        start_dashboard_check(
          [week_start],
          test_mode: true,
          send_emails: false,
          scope: "first-login",
          refresh_employees: false,
        )
      end

      view = dashboard_view(week_start, selected_date: selected_date)
      period_weeks, period_rows, period_errors, period_job =
        period_view_data(range_start, range_end)
      current_job = period_weeks.length > 1 ? period_job : dashboard_check_manager.status([week_start])
      view.merge!(
        range_start: range_start,
        range_end: range_end,
        period_weeks: period_weeks,
        period_rows: period_rows,
        period_errors: period_errors,
        period_job: period_job,
        check_job: current_job,
        notice_message: session.delete(:control_notice) || view[:notice_message],
        error_message: session.delete(:control_error) || view[:error_message],
      )
      erb :dashboard, locals: view
    rescue ConfigurationError, SimplicateError, Date::Error, ArgumentError => error
      status dashboard_error_status(error)
      error_view = dashboard_view_error(week_start || monday_for(Date.today), error)
      error_view[:error_message] = session.delete(:control_error) || error.message
      erb :dashboard, locals: error_view
    end

    post "/control" do
      range_start, range_end = dashboard_range(params)
      week_starts = week_starts_for_range(range_start, range_end)
      test_mode = params[:test_mode] == "true"
      start_dashboard_check(
        week_starts,
        test_mode: test_mode,
        send_emails: !test_mode,
        scope: test_mode ? "test" : "email",
        refresh_employees: true,
      )
      week_label = week_starts.length == 1 ? "week" : "weken"
      session[:control_notice] =
        if test_mode
          "Controle gestart voor #{week_starts.length} #{week_label}; er worden geen e-mails verstuurd."
        else
          "Controle gestart voor #{week_starts.length} #{week_label}; eventuele e-mails worden pas na de controle verstuurd."
        end
      redirect "/?#{Rack::Utils.build_query(range_start: range_start.iso8601, range_end: range_end.iso8601)}"
    rescue ConfigurationError, SimplicateError, Date::Error, ArgumentError => error
      session[:control_error] = error.message
      redirect "/?#{Rack::Utils.build_query(range_start: params[:range_start], range_end: params[:range_end])}"
    rescue StandardError => error
      warn "Dashboardcontrole mislukt: #{error.class}: #{error.message}"
      session[:control_error] = "Controle mislukt. Controleer de serverlog voor details."
      redirect "/?#{Rack::Utils.build_query(range_start: params[:range_start], range_end: params[:range_end])}"
    end

    post "/schedule" do
      time_parts = params[:time].to_s.match(/\A([01]\d|2[0-3]):([0-5]\d)\z/)
      raise ConfigurationError, "Kies een geldige tijd." unless time_parts

      schedule = update_schedule(
        weekday: params[:weekday],
        hour: time_parts[1],
        minute: time_parts[2],
      )
      notice = "Planning opgeslagen: #{WeeklyHoursReminder::DashboardSchedule::WEEKDAYS.fetch(schedule[:weekday])} om #{format('%02d:%02d', schedule[:hour], schedule[:minute])}."
      redirect "/?#{Rack::Utils.build_query(schedule_notice: notice)}"
    rescue ConfigurationError => error
      redirect "/?#{Rack::Utils.build_query(schedule_error: error.message)}"
    end

    helpers do
      def h(value)
        ERB::Util.html_escape(value)
      end

      def initials(name)
        name.to_s.split.map { |part| part[0] }.join[0, 2].upcase
      end

      def nl_date(date)
        I18nNl::DATE_DAYS[date.cwday] + " " + date.day.to_s + " " + I18nNl::MONTHS[date.month] + " " + date.year.to_s
      end

      def nl_short_date(date)
        "#{date.day} - #{I18nNl::MONTHS[date.month].downcase}"
      end
    end

    module I18nNl
      DATE_DAYS = { 1 => "Maandag", 2 => "Dinsdag", 3 => "Woensdag", 4 => "Donderdag", 5 => "Vrijdag", 6 => "Zaterdag", 7 => "Zondag" }.freeze
      MONTHS = { 1 => "januari", 2 => "februari", 3 => "maart", 4 => "april", 5 => "mei", 6 => "juni", 7 => "juli", 8 => "augustus", 9 => "september", 10 => "oktober", 11 => "november", 12 => "december" }.freeze
    end

    def parse_week(value)
      date = Date.iso8601(value.to_s)
      date - (date.cwday - 1)
    rescue Date::Error
      raise ArgumentError, "Kies een geldige datum."
    end

    def dashboard_error_status(error)
      case error
      when SimplicateError then 502
      when ConfigurationError then 503
      else 400
      end
    end

    def dashboard_view(week_start, selected_date: week_start)
      configuration = Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "false"))
      snapshot_store = DashboardSnapshotStore.new(configuration.database_path)
      cached = snapshot_store.read(week_start: week_start, max_age: nil)
      checked_at = cached && cached[:checked_at]
      snapshot = cached && cached[:snapshot]
      employees = (snapshot ? snapshot.fetch("employees") : []).map do |employee|
        Employee.new(id: employee.fetch("id"), name: employee.fetch("name"), email: employee["email"])
      end
      open_ids = snapshot ? snapshot.fetch("open_employee_ids") : []
      open_employees = employees.select { |employee| open_ids.include?(employee.id) }
      submitted_count = employees.length - open_employees.length

      {
        week_start: week_start,
        selected_date: selected_date,
        week_end: week_start + 6,
        employees: employees,
        open_employees: open_employees,
        submitted_count: submitted_count,
        total_count: employees.length,
        progress: employees.empty? ? 0 : (submitted_count * 100 / employees.length),
        latest_control: checked_at,
        system_active: cached.nil? || cached[:error_message].nil?,
        test_mode: true,
        error_message: cached && cached[:error_message],
        notice_message: nil,
        current_user: session[:user],
        schedule: current_dashboard_schedule,
        schedule_notice: params[:schedule_notice],
        schedule_error: params[:schedule_error],
        checked_at: checked_at,
      }
    ensure
      snapshot_store&.close
    end

    def fetch_week_snapshot(configuration, week_start)
      employees, client = employee_directory_and_client(configuration)
      if configuration.employee_ids.any?
        missing_ids = configuration.employee_ids - employees.map(&:id)
        if missing_ids.any?
          raise ConfigurationError, "Onbekende Simplicate-medewerker-ID(s): #{missing_ids.join(', ')}."
        end
        employees = employees.select { |employee| configuration.employee_ids.include?(employee.id) }
      end

      open_ids = employees.filter_map do |employee|
        employee.id unless client.submitted?(employee_id: employee.id, date: week_start)
      end
      {
        "employees" => employees.map do |employee|
          { "id" => employee.id, "name" => employee.name, "email" => employee.email }
        end,
        "open_employee_ids" => open_ids,
      }
    end

    def start_dashboard_check(week_starts, test_mode:, send_emails:, scope:, refresh_employees:)
      dashboard_check_manager.start(week_starts, scope: scope) do |report_progress|
        perform_dashboard_check(
          week_starts,
          test_mode: test_mode,
          send_emails: send_emails,
          refresh_employees: refresh_employees,
          report_progress: report_progress,
        )
      end
    end

    def perform_dashboard_check(week_starts, test_mode:, send_emails:, refresh_employees:, report_progress:)
      configuration = Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "false"))
      snapshot_store = DashboardSnapshotStore.new(configuration.database_path)
      totals = { sent: 0, already_processed: 0, missing_email: 0 }
      employee_directory_and_client(configuration, force_refresh: true) if refresh_employees

      week_starts.each_with_index do |week_start, index|
        report_progress.call(index, week_start)
        begin
          snapshot = fetch_week_snapshot(configuration, week_start)
        rescue ConfigurationError, SimplicateError => error
          snapshot_store.write_failure(week_start: week_start, error: error)
          raise
        end
        snapshot_store.write(week_start: week_start, snapshot: snapshot)
        next unless send_emails && !test_mode

        employees = snapshot.fetch("employees").map do |employee|
          Employee.new(id: employee.fetch("id"), name: employee.fetch("name"), email: employee["email"])
        end
        open_ids = snapshot.fetch("open_employee_ids")
        results = send_reminders(
          employees: employees.select { |employee| open_ids.include?(employee.id) },
          week_start: week_start,
        )
        totals.each_key { |key| totals[key] += results.fetch(key, 0) }
      end

      if send_emails && !test_mode
        "Controle afgerond: #{totals[:sent]} e-mail(s) verstuurd, " \
          "#{totals[:already_processed]} al eerder verwerkt, " \
          "#{totals[:missing_email]} zonder geldig e-mailadres."
      elsif week_starts.length == 1
        "Controle afgerond; er zijn geen e-mails verstuurd."
      else
        "Periodecontrole afgerond; er zijn geen e-mails verstuurd."
      end
    ensure
      snapshot_store&.close
    end

    def period_view_data(range_start, range_end)
      weeks = week_starts_for_range(range_start, range_end)
      store = DashboardSnapshotStore.new(
        Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "false")).database_path,
      )
      rows = []
      errors = []
      weeks.each do |week_start|
        snapshot = store.read(week_start: week_start, max_age: nil)
        next unless snapshot
        if snapshot[:error_message]
          errors << { week_start: week_start, message: snapshot[:error_message] }
          next
        end

        data = snapshot.fetch(:snapshot)
        open_ids = data.fetch("open_employee_ids")
        data.fetch("employees").each do |employee|
          next unless open_ids.include?(employee.fetch("id"))

          rows << {
            employee: Employee.new(
              id: employee.fetch("id"),
              name: employee.fetch("name"),
              email: employee["email"],
            ),
            week_start: week_start,
          }
        end
      end
      [weeks, rows, errors, dashboard_check_manager.status(weeks)]
    ensure
      store&.close
    end

    def week_starts_for_range(range_start, range_end)
      week_start = monday_for(range_start)
      final_week = monday_for(range_end)
      weeks = []
      while week_start <= final_week
        weeks << week_start
        week_start += 7
      end
      weeks
    end

    def dashboard_range(request_params)
      start_value = request_params[:range_start].to_s
      end_value = request_params[:range_end].to_s
      if start_value.empty? && end_value.empty?
        selected = request_params[:week_start].to_s
        date = selected.empty? ? Date.today : parse_date(selected)
        return [date, date]
      end
      raise ArgumentError, "Kies zowel een begin- als einddatum." if start_value.empty? || end_value.empty?

      range_start = parse_date(start_value)
      range_end = parse_date(end_value)
      raise ArgumentError, "De einddatum moet op of na de begindatum liggen." if range_end < range_start

      [range_start, range_end]
    end

    def parse_date(value)
      text = value.to_s
      raise ArgumentError, "Kies een geldige datum." unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(text)
    rescue Date::Error
      raise ArgumentError, "Kies een geldige datum."
    end

    def monday_for(date)
      date - (date.cwday - 1)
    end

    def update_schedule(weekday:, hour:, minute:)
      schedule = WeeklyHoursReminder::DashboardSchedule.new.update(
        weekday: weekday,
        hour: hour,
        minute: minute,
      )
      self.class.schedule_mutex.synchronize do
        self.class.schedule_cache = schedule
      end
      schedule
    end

    def send_reminders(employees:, week_start:)
      configuration = Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "true"))
      client = new_simplicate_client(configuration)
      store = DeliveryStore.new(configuration.database_path)
      mailer = Mailer.new(
        from: configuration.from,
        smtp_address: configuration.smtp_address,
        smtp_port: configuration.smtp_port,
        username: configuration.smtp_username,
        password: configuration.smtp_password,
        authentication: configuration.smtp_authentication,
        starttls: configuration.smtp_starttls,
      )
      runner = Runner.new(
        client: client,
        store: store,
        mailer: mailer,
        send_reminders: true,
        output: StringIO.new,
      )
      runner.process_missing(employees: employees, week_start: week_start)
    ensure
      store&.close
    end

    def dashboard_view_error(week_start, error)
      {
        week_start: week_start,
        selected_date: week_start,
        week_end: week_start + 6,
        employees: [],
        open_employees: [],
        submitted_count: 0,
        total_count: 0,
        progress: 0,
        latest_control: nil,
        system_active: false,
        test_mode: true,
        error_message: error.message,
        notice_message: nil,
        current_user: session[:user],
        schedule: WeeklyHoursReminder::DashboardSchedule::DEFAULT,
        schedule_notice: nil,
        schedule_error: nil,
        checked_at: nil,
        range_start: week_start,
        range_end: week_start,
        period_weeks: [],
        period_rows: [],
        period_errors: [],
        period_job: nil,
        check_job: nil,
        check_result: nil,
      }
    end

    def login_page_locals(notice_message: nil, error_message: nil, show_code: false, email: nil)
      {
        notice_message: notice_message,
        error_message: error_message,
        show_code: show_code,
        email: email,
        csrf_token: csrf_token,
      }
    end

    def csrf_token
      session[:csrf_token] ||= SecureRandom.hex(32)
    end

    def valid_csrf_token?
      expected = session[:csrf_token].to_s
      supplied = params[:csrf_token].to_s
      secure_digest_match?(expected, supplied)
    end

    def require_dashboard_login!
      return if dashboard_user

      session.clear
      redirect "/login"
    end

    def dashboard_user
      user = session[:user]
      return unless user.is_a?(Hash)
      return if user["expires_at"].to_i < Time.now.to_i

      user
    end

    def find_employee_by_email(email)
      return if email.empty?

      configuration = Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "false"))
      employee_directory(configuration).find { |employee| employee.email.to_s.downcase == email }
    end

    def deliver_login_code(employee, code)
      configuration = Configuration.new(ENV.to_h.merge("SEND_REMINDERS" => "true"))
      mailer = Mailer.new(
        from: configuration.from,
        smtp_address: configuration.smtp_address,
        smtp_port: configuration.smtp_port,
        username: configuration.smtp_username,
        password: configuration.smtp_password,
        authentication: configuration.smtp_authentication,
        starttls: configuration.smtp_starttls,
      )
      mailer.deliver_login_code(employee: employee, code: code)
    end

    def otp_digest(code)
      OpenSSL::HMAC.hexdigest("SHA256", SESSION_SECRET, code)
    end

    def secure_digest_match?(expected, supplied)
      return false unless expected.is_a?(String) && supplied.is_a?(String)
      return false if expected.empty? || supplied.empty?
      return false unless expected.bytesize == supplied.bytesize

      Rack::Utils.secure_compare(expected, supplied)
    end

    def enforce_login_rate_limit!
      now = Time.now.to_i
      self.class.rate_limit_lock.synchronize do
        attempts = self.class.rate_limits
        attempts.delete_if { |_ip, bucket| bucket[1] <= now }
        key = request.ip
        count, expires_at = attempts.fetch(key, [0, now + RATE_LIMIT_SECONDS])
        if expires_at <= now
          count = 0
          expires_at = now + RATE_LIMIT_SECONDS
        end
        halt 429, "Te veel aanmeldpogingen. Probeer het later opnieuw." if count >= LOGIN_RATE_LIMIT

        attempts[key] = [count + 1, expires_at]
      end
    end

    class << self
      def dashboard_check_manager
        @dashboard_check_manager ||= DashboardCheckManager.new
      end

      def employee_cache
        @employee_cache
      end

      attr_writer :employee_cache

      def employee_cache_lock
        @employee_cache_lock ||= Mutex.new
      end

      def schedule_cache
        @schedule_cache
      end

      attr_writer :schedule_cache

      def schedule_mutex
        @schedule_mutex ||= Mutex.new
      end

      def rate_limits
        @rate_limits ||= {}
      end

      def rate_limit_lock
        @rate_limit_lock ||= Mutex.new
      end
    end

    def dashboard_check_manager
      self.class.dashboard_check_manager
    end

    def new_simplicate_client(configuration)
      SimplicateClient.new(
        subdomain: configuration.subdomain,
        api_key: configuration.api_key,
        api_secret: configuration.api_secret,
      )
    end

    def employee_directory(configuration)
      employee_directory_and_client(configuration).first
    end

    def employee_directory_and_client(configuration, force_refresh: false)
      self.class.employee_cache_lock.synchronize do
        cached = self.class.employee_cache
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if !force_refresh && cached && now - cached[:stored_at] < EMPLOYEE_DIRECTORY_CACHE_SECONDS
          next [cached[:employees], cached[:client]]
        end

        client = new_simplicate_client(configuration)
        employees = client.employees
        self.class.employee_cache = { employees: employees, client: client, stored_at: now }
        [employees, client]
      end
    end

    def current_dashboard_schedule
      self.class.schedule_mutex.synchronize do
        self.class.schedule_cache ||= WeeklyHoursReminder::DashboardSchedule.new.current
      end
    end
  end
end
