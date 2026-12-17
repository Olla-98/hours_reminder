require "date"
require "fileutils"
require "json"
require "net/http"
require "net/smtp"
require "optparse"
require "openssl"
require "sqlite3"
require "time"
require "uri"

module WeeklyHoursReminder
  class ConfigurationError < StandardError; end
  class SimplicateError < StandardError; end

  Employee = Struct.new(:id, :name, :email, keyword_init: true)

  class Configuration
    AUTHENTICATIONS = %w[plain login cram_md5].freeze
    ZONEINFO_ROOTS = ["/usr/share/zoneinfo", "/usr/share/lib/zoneinfo"].freeze

    attr_reader :subdomain, :api_key, :api_secret, :timezone, :database_path,
                :send_reminders, :employee_ids, :from, :smtp_address,
                :smtp_port, :smtp_username, :smtp_password,
                :smtp_authentication, :smtp_starttls

    def initialize(environment)
      @subdomain = value(environment, "SIMPLICATE_SUBDOMAIN")
      @api_key = value(environment, "SIMPLICATE_API_KEY")
      @api_secret = value(environment, "SIMPLICATE_API_SECRET")
      @timezone = value(environment, "TIMEZONE", "Europe/Amsterdam")
      @database_path = value(environment, "DATABASE_PATH", "var/reminders.sqlite3")
      @send_reminders = boolean_value(environment, "SEND_REMINDERS", default: false)
      @employee_ids = value(environment, "REMINDER_EMPLOYEE_IDS")
                       .split(",")
                       .map(&:strip)
                       .reject(&:empty?)

      missing = {
        "SIMPLICATE_SUBDOMAIN" => @subdomain,
        "SIMPLICATE_API_KEY" => @api_key,
        "SIMPLICATE_API_SECRET" => @api_secret,
      }.select { |_name, setting| setting.empty? }.keys
      raise ConfigurationError, "#{missing.join(', ')} zijn verplicht." if missing.any?

      unless @subdomain.match?(/\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/i)
        raise ConfigurationError, "SIMPLICATE_SUBDOMAIN bevat ongeldige tekens."
      end
      validate_timezone
      raise ConfigurationError, "DATABASE_PATH mag niet leeg zijn." if @database_path.empty?

      @from = value(environment, "REMINDER_FROM")
      @smtp_address = value(environment, "SMTP_ADDRESS")
      @smtp_username = value(environment, "SMTP_USERNAME")
      @smtp_password = value(environment, "SMTP_PASSWORD")

      if @send_reminders
        if @from.empty? || @smtp_address.empty?
          raise ConfigurationError,
                "REMINDER_FROM en SMTP_ADDRESS moeten zijn ingesteld om e-mail te versturen."
        end

        @smtp_port = integer_value(environment, "SMTP_PORT", default: 587)
        unless @smtp_port.between?(1, 65_535)
          raise ConfigurationError, "SMTP_PORT moet tussen 1 en 65535 liggen."
        end
        @smtp_authentication = value(environment, "SMTP_AUTHENTICATION", "plain").downcase
        unless AUTHENTICATIONS.include?(@smtp_authentication)
          raise ConfigurationError, "SMTP_AUTHENTICATION is ongeldig."
        end
        @smtp_starttls = boolean_value(environment, "SMTP_STARTTLS", default: true)
      else
        @smtp_port = 587
        @smtp_authentication = "plain"
        @smtp_starttls = true
      end
    end

    private

    def value(environment, name, default = "")
      environment.fetch(name, default).to_s.strip
    end

    def boolean_value(environment, name, default:)
      value = self.value(environment, name, default.to_s).downcase

      case value
      when "true"
        true
      when "false"
        false
      else
        raise ConfigurationError, "#{name} moet true of false zijn."
      end
    end

    def integer_value(environment, name, default:)
      Integer(value(environment, name, default.to_s))
    rescue ArgumentError
      raise ConfigurationError, "#{name} moet een geldig geheel getal zijn."
    end

    def validate_timezone
      root = ZONEINFO_ROOTS.find { |path| File.directory?(path) }
      zone_path = root && File.expand_path(@timezone, root)
      valid_path = zone_path && zone_path.start_with?("#{root}/") && File.file?(zone_path)
      raise ConfigurationError, "TIMEZONE moet een geldige IANA-tijdzone zijn." unless valid_path
    end
  end

  class SimplicateClient
    PAGE_SIZE = 100
    MIN_REQUEST_INTERVAL = 1.05
    EMAIL_PATTERN = /\A[^\s@\r\n]+@[^\s@\r\n]+\z/

    def initialize(subdomain:, api_key:, api_secret:, http: Net::HTTP, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, sleeper: ->(seconds) { sleep(seconds) })
      @subdomain = subdomain
      @api_key = api_key
      @api_secret = api_secret
      @http = http
      @clock = clock
      @sleeper = sleeper
      @last_request_at = nil

      raise ConfigurationError, "Simplicate API-instellingen ontbreken." if [subdomain, api_key, api_secret].any?(&:empty?)
    end

    def employees
      skipped_records = 0
      missing_email_records = 0
      employees = fetch_all("/hrm/employee").filter_map do |record|
        unless record.is_a?(Hash)
          skipped_records += 1
          next
        end

        person = record["person"].is_a?(Hash) ? record["person"] : {}
        id = record["id"]
        email_candidates = [
          record["work_email"],
          record["email"],
          person["work_email"],
          person["email"],
        ]
        name = record["name"] || person["full_name"] || [record["first_name"], record["last_name"]].compact.join(" ")
        if id.to_s.strip.empty?
          skipped_records += 1
          next
        end

        normalized_email = email_candidates
                           .map { |candidate| candidate.to_s.strip }
                           .find { |candidate| candidate.match?(EMAIL_PATTERN) }
        unless normalized_email
          missing_email_records += 1
        end

        Employee.new(id: id.to_s.strip, name: name.to_s, email: normalized_email)
      end

      if skipped_records.positive?
        warn "Simplicate: #{skipped_records} medewerkerrecord(s) overgeslagen omdat een geldig ID ontbreekt."
      end
      if missing_email_records.positive?
        warn "Simplicate: #{missing_email_records} medewerker(s) hebben geen geldig e-mailadres; hun uren worden wel gecontroleerd."
      end
      employees
    end

    def submitted?(employee_id:, date:)
      response = get(
        "/hours/submission",
        "q[start_date]" => date.iso8601,
        "q[end_date]" => (date + 6).iso8601,
        "q[employee_id]" => employee_id,
      )
      data = response["data"]
      unless data.is_a?(Array) && data.length == 7
        count = data.is_a?(Array) ? data.length : "geen geldige lijst"
        raise SimplicateError,
              "Simplicate gaf #{count} statusregel(s) terug; er zijn precies 7 nodig."
      end

      expected_dates = (0..6).map { |offset| (date + offset).iso8601 }
      statuses_by_date = {}

      data.each do |entry|
        unless entry.is_a?(Hash)
          raise SimplicateError, "Simplicate gaf een ongeldige urenstatusregel terug."
        end

        response_employee_id = entry["employee_id"]
        response_employee_id ||= entry.dig("employee", "id") if entry["employee"].is_a?(Hash)
        unless response_employee_id.to_s == employee_id.to_s
          raise SimplicateError,
                "Simplicate gaf een urenstatus voor een andere medewerker terug."
        end

        raw_date = entry["date"]
        unless raw_date.is_a?(String) && raw_date.match?(/\A\d{4}-\d{2}-\d{2}\z/)
          raise SimplicateError, "Simplicate gaf een ongeldige datum in een urenstatusregel terug."
        end

        begin
          response_date = Date.iso8601(raw_date).iso8601
        rescue Date::Error
          raise SimplicateError, "Simplicate gaf een ongeldige datum in een urenstatusregel terug."
        end

        unless expected_dates.include?(response_date)
          raise SimplicateError,
                "Simplicate gaf een datum buiten de aangevraagde urenweek terug."
        end
        if statuses_by_date.key?(response_date)
          raise SimplicateError,
                "Simplicate gaf een dubbele urenstatus voor #{response_date} terug."
        end

        status = status_value(entry["status"])
        if status.nil?
          status_detail = describe_unknown_status(entry["status"])
          fields = entry.keys.grep(String).sort.join(", ")
          raise SimplicateError,
                "Simplicate gaf een onbekende urenstatus terug (status=#{status_detail}; velden=#{fields})."
        end
        statuses_by_date[response_date] = status
      end

      missing_dates = expected_dates - statuses_by_date.keys
      if missing_dates.any?
        raise SimplicateError,
              "Simplicate mist urenstatussen voor: #{missing_dates.join(', ')}."
      end

      statuses_by_date.values.all? { |status| status == :submitted || status == :no_hours }
    end

    private

    def status_value(value)
      case value.to_s.downcase
      when "submitted"
        :submitted
      when "no_hours", "no_registrations"
        :no_hours
      when "yet_to_turn_in"
        :yet_to_turn_in
      end
    end

    def describe_unknown_status(value)
      case value
      when String
        inspected = value.inspect
        inspected.length > 80 ? "#{inspected[0, 77]}..." : inspected
      when NilClass
        "ontbreekt"
      when Hash
        "object"
      when Array
        "lijst"
      else
        value.class.name
      end
    end

    def fetch_all(path)
      records = []
      offset = 0

      loop do
        response = get(path, "limit" => PAGE_SIZE, "offset" => offset)
        page = response["data"]
        raise SimplicateError, "Simplicate gaf geen geldige medewerkerslijst terug." unless page.is_a?(Array)

        records.concat(page)
        break if page.length < PAGE_SIZE

        offset += page.length
      end

      records
    end

    def get(path, query)
      wait_for_rate_limit
      uri = URI::HTTPS.build(
        host: "#{@subdomain}.simplicate.nl",
        path: "/api/v2#{path}",
        query: URI.encode_www_form(query),
      )
      request = Net::HTTP::Get.new(uri)
      request["Authentication-Key"] = @api_key
      request["Authentication-Secret"] = @api_secret
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"

      response = @http.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 15) do |client|
        client.request(request)
      end
      @last_request_at = @clock.call
      raise SimplicateError, "Simplicate gaf HTTP-status #{response.code} terug." unless response.code.to_i.between?(200, 299)

      payload = JSON.parse(response.body)
      unless payload.is_a?(Hash)
        raise SimplicateError, "Simplicate gaf geen geldig JSON-object terug."
      end
      payload
    rescue JSON::ParserError
      raise SimplicateError, "Simplicate gaf een ongeldig JSON-antwoord terug."
    rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, OpenSSL::SSL::SSLError, IOError, SystemCallError => error
      raise SimplicateError, "Simplicate is niet bereikbaar (#{error.class})."
    end

    def wait_for_rate_limit
      return unless @last_request_at

      elapsed = @clock.call - @last_request_at
      @sleeper.call(MIN_REQUEST_INTERVAL - elapsed) if elapsed < MIN_REQUEST_INTERVAL
    end
  end

  class DeliveryStore
    def initialize(path, database_factory: SQLite3::Database)
      FileUtils.mkdir_p(File.dirname(path))
      @database = database_factory.new(path)
      @database.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS reminder_deliveries (
          employee_id TEXT NOT NULL,
          week_start TEXT NOT NULL,
          status TEXT NOT NULL,
          claimed_at TEXT NOT NULL,
          sent_at TEXT,
          PRIMARY KEY (employee_id, week_start)
        )
      SQL
      @database.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS completed_week_controls (
          week_start TEXT PRIMARY KEY,
          completed_at TEXT NOT NULL
        )
      SQL
    rescue StandardError
      @database&.close
      raise
    end

    def control_completed?(week_start)
      row = @database.get_first_row(
        "SELECT 1 FROM completed_week_controls WHERE week_start = ?",
        [week_start],
      )
      !row.nil?
    end

    def earliest_completed_week
      row = @database.get_first_row("SELECT MIN(week_start) FROM completed_week_controls")
      row&.first&.then { |value| value && Date.iso8601(value) }
    end

    def mark_control_completed(week_start, now: Time.now.utc)
      @database.execute(
        <<~SQL,
          INSERT INTO completed_week_controls (week_start, completed_at)
          VALUES (?, ?)
          ON CONFLICT(week_start) DO NOTHING
        SQL
        [week_start, now.iso8601],
      )
    end

    def claim(employee_id:, week_start:, now: Time.now.utc, lease_seconds: 3600)
      stale_at = (now - lease_seconds).iso8601
      @database.transaction(:immediate)
      @database.execute(
        <<~SQL,
          INSERT INTO reminder_deliveries (employee_id, week_start, status, claimed_at)
          VALUES (?, ?, 'pending', ?)
          ON CONFLICT(employee_id, week_start) DO NOTHING
        SQL
        [employee_id, week_start, now.iso8601],
      )

      if @database.changes == 1
        @database.commit
        return true
      end

      row = @database.get_first_row(
        "SELECT status, claimed_at FROM reminder_deliveries WHERE employee_id = ? AND week_start = ?",
        [employee_id, week_start],
      )
      if row && row[0] == "pending" && row[1] < stale_at
        @database.execute(
          "UPDATE reminder_deliveries SET claimed_at = ? WHERE employee_id = ? AND week_start = ? AND status = 'pending'",
          [now.iso8601, employee_id, week_start],
        )
        @database.commit
        return @database.changes == 1
      end

      @database.commit
      false
    rescue StandardError
      @database.rollback if @database.transaction_active?
      raise
    end

    def mark_sent(employee_id:, week_start:, now: Time.now.utc)
      @database.execute(
        "UPDATE reminder_deliveries SET status = 'sent', sent_at = ? WHERE employee_id = ? AND week_start = ? AND status = 'pending'",
        [now.iso8601, employee_id, week_start],
      )
      raise "Reminder delivery claim was lost before marking it sent." unless @database.changes == 1
    end

    def release(employee_id:, week_start:)
      @database.execute(
        "DELETE FROM reminder_deliveries WHERE employee_id = ? AND week_start = ? AND status = 'pending'",
        [employee_id, week_start],
      )
    end

    def close
      @database.close
    end
  end

  class Mailer
    def initialize(from:, smtp_address:, smtp_port:, username:, password:, authentication:, starttls:, smtp_factory: nil)
      @from = from
      @smtp_address = smtp_address
      @smtp_port = smtp_port
      @username = username
      @password = password
      @authentication = authentication
      @starttls = starttls
      @smtp_factory = smtp_factory || ->(address, port) { Net::SMTP.new(address, port) }
      if [from, smtp_address].any?(&:empty?)
        raise ConfigurationError, "REMINDER_FROM en SMTP_ADDRESS moeten zijn ingesteld om e-mail te versturen."
      end
    end

    def deliver(employee:, week_start:, week_end:)
      subject = "Herinnering urenregistratie: week van #{week_start.strftime('%d-%m-%Y')}"
      body = <<~TEXT
        Beste #{employee.name},

        Volgens de registratie in Simplicate is je urenweek van #{week_start.strftime('%d-%m-%Y')} tot en met #{week_end.strftime('%d-%m-%Y')} nog niet ingediend.
        Controleer je urenregistratie en dien de urenweek in via Simplicate.

        Alvast bedankt.
      TEXT
      deliver_message(to: employee.email, subject: subject, body: body)
    end

    def deliver_login_code(employee:, code:)
      body = <<~TEXT
        Beste #{employee.name},

        Je eenmalige inlogcode voor Hours Reminder is: #{code}

        De code is 10 minuten geldig. Deel deze code met niemand.
        Heb je deze code niet aangevraagd? Dan kun je dit bericht negeren.
      TEXT
      deliver_message(
        to: employee.email,
        subject: "Eenmalige inlogcode voor Hours Reminder",
        body: body,
      )
    end

    private

    def deliver_message(to:, subject:, body:)
      message = [
        "From: #{@from}",
        "To: #{to}",
        "Subject: #{subject}",
        "Date: #{Time.now.rfc2822}",
        "MIME-Version: 1.0",
        "Content-Type: text/plain; charset=UTF-8",
        "",
        body,
      ].join("\r\n")

      smtp = @smtp_factory.call(@smtp_address, @smtp_port)
      smtp.enable_starttls_auto if @starttls
      username = @username.empty? ? nil : @username
      password = @password.empty? ? nil : @password
      smtp.start("localhost", username, password, @authentication.to_sym) do |connection|
        connection.send_message(message, @from, to)
      end
    end
  end

  class Runner
    def initialize(client:, store:, mailer:, send_reminders:, employee_ids: [], output: $stdout)
      @client = client
      @store = store
      @mailer = mailer
      @send_reminders = send_reminders
      @employee_ids = employee_ids.map(&:to_s)
      @output = output
      if @send_reminders && (@store.nil? || @mailer.nil?)
        raise ConfigurationError, "Store en mailer zijn verplicht in verzendmodus."
      end
    end

    def run(week_start:)
      week_end = week_start + 6
      employees = @client.employees
      if @employee_ids.any?
        found_ids = employees.map(&:id)
        missing_ids = @employee_ids - found_ids
        raise ConfigurationError, "Onbekende Simplicate-medewerker-ID(s): #{missing_ids.join(', ')}." if missing_ids.any?

        employees.select! { |employee| @employee_ids.include?(employee.id) }
      end
      late = employees.reject { |employee| @client.submitted?(employee_id: employee.id, date: week_start) }
      @output.puts("Week #{week_start}–#{week_end}: #{late.length} medewerker(s) missen de indiening.")

      process_missing(employees: late, week_start: week_start)
      late.length
    end

    def process_missing(employees:, week_start:)
      results = { dry_run: 0, sent: 0, missing_email: 0, already_processed: 0 }
      week_end = week_start + 6

      employees.each do |employee|
        unless @send_reminders
          email = employee.email || "geen geldig e-mailadres"
          @output.puts("DRY RUN: #{employee.name} <#{email}>")
          results[:dry_run] += 1
          next
        end

        unless employee.email && SimplicateClient::EMAIL_PATTERN.match?(employee.email)
          @output.puts("OVERGESLAGEN: medewerker #{employee.id} heeft geen geldig e-mailadres.")
          results[:missing_email] += 1
          next
        end

        unless @store.claim(employee_id: employee.id, week_start: week_start.iso8601)
          results[:already_processed] += 1
          next
        end

        begin
          @mailer.deliver(employee: employee, week_start: week_start, week_end: week_end)
          @store.mark_sent(employee_id: employee.id, week_start: week_start.iso8601)
          @output.puts("Herinnering verstuurd naar medewerker #{employee.id}.")
          results[:sent] += 1
        rescue StandardError
          @store.release(employee_id: employee.id, week_start: week_start.iso8601)
          raise
        end
      end

      results
    end
  end

  class Command
    def initialize(environment: ENV, output: $stdout, client_factory: nil,
                   store_factory: nil, mailer_factory: nil, today: -> { Date.today })
      @environment = environment
      @output = output
      @today = today
      @client_factory = client_factory || lambda do |configuration|
        SimplicateClient.new(
          subdomain: configuration.subdomain,
          api_key: configuration.api_key,
          api_secret: configuration.api_secret,
        )
      end
      @store_factory = store_factory || ->(path) { DeliveryStore.new(path) }
      @mailer_factory = mailer_factory || lambda do |configuration|
        Mailer.new(
          from: configuration.from,
          smtp_address: configuration.smtp_address,
          smtp_port: configuration.smtp_port,
          username: configuration.smtp_username,
          password: configuration.smtp_password,
          authentication: configuration.smtp_authentication,
          starttls: configuration.smtp_starttls,
        )
      end
    end

    def run(arguments)
      options = parse_options(arguments)
      return 0 if options == :help

      configuration = Configuration.new(@environment)
      previous_timezone = ENV["TZ"]
      store = nil

      begin
        ENV["TZ"] = configuration.timezone
        target_week_start = options[:week_start] ||
                            WeeklyHoursReminder.previous_week_start(@today.call)
        if options[:from_week_start] && options[:week_start]
          raise ConfigurationError, "Gebruik --week-start of --from-week-start, niet allebei."
        end

        [target_week_start, options[:from_week_start]].compact.each do |week_start|
          unless week_start.monday?
            option = week_start == options[:from_week_start] ? "--from-week-start" : "--week-start"
            raise ConfigurationError, "#{option} moet een maandag zijn."
          end
        end

        client = @client_factory.call(configuration)
        mailer = nil
        if configuration.send_reminders
          store = @store_factory.call(configuration.database_path)
          mailer = @mailer_factory.call(configuration)
        end

        first_week_start = if options[:week_start]
                             options[:week_start]
                           else
                             options[:from_week_start] ||
                               store&.earliest_completed_week ||
                               target_week_start
                           end
        if first_week_start > target_week_start
          @output.puts("Er zijn geen volledige weken om te controleren.")
          return 0
        end

        runner = Runner.new(
          client: client,
          store: store,
          mailer: mailer,
          send_reminders: configuration.send_reminders,
          employee_ids: configuration.employee_ids,
          output: @output,
        )
        total_late = 0
        week_start = first_week_start
        while week_start <= target_week_start
          if store&.control_completed?(week_start.iso8601)
            @output.puts("Week #{week_start}–#{week_start + 6}: controle is al succesvol uitgevoerd.")
          else
            total_late += runner.run(week_start: week_start)
            store&.mark_control_completed(week_start.iso8601)
          end
          week_start += 7
        end
        total_late
      ensure
        begin
          store&.close
        ensure
          ENV["TZ"] = previous_timezone
        end
      end
    end

    private

    def parse_options(arguments)
      options = {}
      parser = OptionParser.new do |opts|
        opts.banner =
          "Gebruik: bundle exec ruby bin/send_weekly_reminders [--week-start YYYY-MM-DD]"
        opts.on("--week-start DATE", "Maandag van de te controleren week") do |value|
          options[:week_start] = parse_week_start(value, "--week-start")
        end
        opts.on("--from-week-start DATE", "Eerste maandag voor een eenmalige inhaalcontrole") do |value|
          options[:from_week_start] = parse_week_start(value, "--from-week-start")
        end
        opts.on("-h", "--help", "Toon deze helptekst") do
          @output.puts(opts)
          options[:help] = true
        end
      end
      remaining_arguments = arguments.dup
      parser.parse!(remaining_arguments)

      if remaining_arguments.any?
        raise ConfigurationError, "Onbekende argumenten: #{remaining_arguments.join(' ')}"
      end
      return :help if options.delete(:help)

      options
    end

    def parse_week_start(value, option)
      unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise ConfigurationError, "#{option} moet een geldige datum in YYYY-MM-DD-formaat zijn."
      end

      Date.iso8601(value)
    rescue Date::Error
      raise ConfigurationError, "#{option} moet een geldige datum in YYYY-MM-DD-formaat zijn."
    end
  end

  module_function

  def previous_week_start(today = Date.today)
    this_monday = today - (today.cwday - 1)
    this_monday - 7
  end
end
