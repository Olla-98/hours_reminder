require "date"
require "fileutils"
require "json"
require "net/http"
require "net/smtp"
require "openssl"
require "socket"
require "sqlite3"
require "time"
require "uri"

module WeeklyHoursReminder
  class ConfigurationError < StandardError; end
  class SimplicateError < StandardError; end

  Employee = Struct.new(:id, :name, :email, keyword_init: true)

  class SimplicateClient
    PAGE_SIZE = 100
    MIN_REQUEST_INTERVAL = 1.05

    VALID_STATUSES = %w[
      submitted
      yet_to_turn_in
      no_hours
    ].freeze

    def initialize(
      subdomain:,
      api_key:,
      api_secret:,
      http: Net::HTTP,
      clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
      sleeper: ->(seconds) { sleep(seconds) }
    )
      @subdomain = subdomain.to_s.strip
      @api_key = api_key.to_s.strip
      @api_secret = api_secret.to_s.strip
      @http = http
      @clock = clock
      @sleeper = sleeper
      @last_request_at = nil

      if [@subdomain, @api_key, @api_secret].any?(&:empty?)
        raise ConfigurationError,
              "SIMPLICATE_SUBDOMAIN, SIMPLICATE_API_KEY en SIMPLICATE_API_SECRET zijn verplicht."
      end

      unless @subdomain.match?(/\A[a-zA-Z0-9-]+\z/)
        raise ConfigurationError,
              "SIMPLICATE_SUBDOMAIN bevat ongeldige tekens."
      end
    end

    def employees
      skipped_records = 0

      result = fetch_all("/hrm/employee").filter_map do |record|
        unless record.is_a?(Hash)
          skipped_records += 1
          next
        end

        person = record["person"].is_a?(Hash) ? record["person"] : {}

        id = record["id"].to_s.strip

        if id.empty?
          skipped_records += 1
          next
        end

        email = first_present(
          record["work_email"],
          record["email"],
          person["work_email"],
          person["email"]
        )

        name = first_present(
          record["name"],
          person["full_name"],
          [record["first_name"], record["last_name"]].compact.join(" ")
        )

        Employee.new(
          id: id,
          name: name.to_s.strip.empty? ? "Onbekende medewerker" : name.to_s.strip,
          email: valid_email?(email) ? email.to_s.strip : nil
        )
      end

      if skipped_records.positive?
        warn(
          "Simplicate: #{skipped_records} medewerkerrecord(s) overgeslagen " \
          "omdat een geldig medewerker-ID ontbreekt."
        )
      end

      result
    end

    def submitted?(employee_id:, date:)
      unless date.is_a?(Date) && date.monday?
        raise ArgumentError, "De opgegeven weekdatum moet een maandag zijn."
      end

      week_dates = (0..6).map { |offset| date + offset }

      response = get(
        "/hours/submission",
        "q[start_date]" => date.iso8601,
        "q[end_date]" => (date + 6).iso8601,
        "q[employee_id]" => employee_id.to_s
      )

      records = response["data"]

      unless records.is_a?(Array)
        raise SimplicateError,
              "Simplicate gaf geen geldige lijst met urenstatussen terug."
      end

      unless records.length == 7
        raise SimplicateError,
              "Simplicate gaf #{records.length} statusregels terug; " \
              "voor een volledige week zijn precies 7 regels vereist."
      end

      statuses_by_date = {}

      records.each do |record|
        unless record.is_a?(Hash)
          raise SimplicateError,
                "Simplicate gaf een ongeldige urenstatusregel terug."
        end

        response_employee_id = record["employee_id"].to_s

        unless response_employee_id == employee_id.to_s
          raise SimplicateError,
                "Simplicate gaf een urenstatus voor een andere medewerker terug."
        end

        begin
          response_date = Date.iso8601(record["date"].to_s)
        rescue Date::Error
          raise SimplicateError,
                "Simplicate gaf een ongeldige datum in een urenstatusregel terug."
        end

        unless week_dates.include?(response_date)
          raise SimplicateError,
                "Simplicate gaf een datum buiten de aangevraagde urenweek terug."
        end

        if statuses_by_date.key?(response_date)
          raise SimplicateError,
                "Simplicate gaf een dubbele urenstatus voor #{response_date} terug."
        end

        status = record["status"].to_s.downcase

        unless VALID_STATUSES.include?(status)
          raise SimplicateError,
                "Simplicate gaf een onbekende urenstatus terug."
        end

        statuses_by_date[response_date] = status
      end

      missing_dates = week_dates - statuses_by_date.keys

      if missing_dates.any?
        raise SimplicateError,
              "Simplicate mist urenstatussen voor: #{missing_dates.join(', ')}."
      end

      statuses_by_date.values.all? do |status|
        status == "submitted" || status == "no_hours"
      end
    end

    private

    def first_present(*values)
      values.find do |value|
        !value.nil? && !value.to_s.strip.empty?
      end
    end

    def valid_email?(value)
      value.to_s.match?(/\A[^\s@\r\n]+@[^\s@\r\n]+\z/)
    end

    def fetch_all(path)
      records = []
      offset = 0

      loop do
        response = get(
          path,
          "limit" => PAGE_SIZE,
          "offset" => offset
        )

        page = response["data"]

        unless page.is_a?(Array)
          raise SimplicateError,
                "Simplicate gaf geen geldige medewerkerslijst terug."
        end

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
        query: URI.encode_www_form(query)
      )

      request = Net::HTTP::Get.new(uri)
      request["Authentication-Key"] = @api_key
      request["Authentication-Secret"] = @api_secret
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"

      response = @http.start(
        uri.host,
        uri.port,
        use_ssl: true,
        open_timeout: 5,
        read_timeout: 15
      ) do |client|
        client.request(request)
      end

      @last_request_at = @clock.call

      unless response.code.to_i.between?(200, 299)
        raise SimplicateError,
              "Simplicate gaf HTTP-status #{response.code} terug."
      end

      parsed = JSON.parse(response.body)

      unless parsed.is_a?(Hash)
        raise SimplicateError,
              "Simplicate gaf geen geldig JSON-object terug."
      end

      parsed
    rescue JSON::ParserError
      raise SimplicateError,
            "Simplicate gaf een ongeldig JSON-antwoord terug."
    rescue Net::OpenTimeout,
           Net::ReadTimeout,
           SocketError,
           OpenSSL::SSL::SSLError,
           IOError,
           SystemCallError => error
      raise SimplicateError,
            "Simplicate is niet bereikbaar (#{error.class})."
    end

    def wait_for_rate_limit
      return unless @last_request_at

      elapsed = @clock.call - @last_request_at
      remaining = MIN_REQUEST_INTERVAL - elapsed

      @sleeper.call(remaining) if remaining.positive?
    end
  end

  class DeliveryStore
    def initialize(path)
      raise ConfigurationError, "DATABASE_PATH ontbreekt." if path.to_s.strip.empty?

      directory = File.dirname(path)
      FileUtils.mkdir_p(directory) unless directory == "."

      @database = SQLite3::Database.new(path)
      @database.busy_timeout = 5000

      @database.execute("PRAGMA journal_mode = WAL")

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
    end

    def claim(
      employee_id:,
      week_start:,
      now: Time.now.utc,
      lease_seconds: 3600
    )
      stale_at = (now - lease_seconds).iso8601(6)
      timestamp = now.iso8601(6)

      @database.transaction(:immediate)

      @database.execute(
        <<~SQL,
          INSERT INTO reminder_deliveries
            (employee_id, week_start, status, claimed_at)
          VALUES (?, ?, 'pending', ?)
          ON CONFLICT(employee_id, week_start) DO NOTHING
        SQL
        [employee_id, week_start, timestamp]
      )

      if @database.changes == 1
        @database.commit
        return true
      end

      row = @database.get_first_row(
        <<~SQL,
          SELECT status, claimed_at
          FROM reminder_deliveries
          WHERE employee_id = ? AND week_start = ?
        SQL
        [employee_id, week_start]
      )

      if row && row[0] == "pending" && row[1] < stale_at
        @database.execute(
          <<~SQL,
            UPDATE reminder_deliveries
            SET claimed_at = ?
            WHERE employee_id = ?
              AND week_start = ?
              AND status = 'pending'
          SQL
          [timestamp, employee_id, week_start]
        )

        claimed = @database.changes == 1
        @database.commit
        return claimed
      end

      @database.commit
      false
    rescue StandardError
      @database.rollback if @database.transaction_active?
      raise
    end

    def mark_sent(employee_id:, week_start:, now: Time.now.utc)
      @database.execute(
        <<~SQL,
          UPDATE reminder_deliveries
          SET status = 'sent', sent_at = ?
          WHERE employee_id = ?
            AND week_start = ?
            AND status = 'pending'
        SQL
        [now.iso8601(6), employee_id, week_start]
      )

      unless @database.changes == 1
        raise "De verzendclaim is verloren gegaan voordat de verzending werd geregistreerd."
      end
    end

    def release(employee_id:, week_start:)
      @database.execute(
        <<~SQL,
          DELETE FROM reminder_deliveries
          WHERE employee_id = ?
            AND week_start = ?
            AND status = 'pending'
        SQL
        [employee_id, week_start]
      )
    end

    def close
      @database&.close unless @database&.closed?
    end
  end

  class Mailer
    AUTHENTICATION_TYPES = %w[plain login cram_md5].freeze

    def initialize(
      from:,
      smtp_address:,
      smtp_port:,
      username:,
      password:,
      authentication:,
      starttls:,
      smtp_factory: nil
    )
      @from = from.to_s.strip
      @smtp_address = smtp_address.to_s.strip
      @smtp_port = smtp_port
      @username = username.to_s
      @password = password.to_s
      @authentication = authentication.to_s.downcase
      @starttls = starttls

      @smtp_factory = smtp_factory ||
                      ->(address, port) { Net::SMTP.new(address, port) }

      if @from.empty? || @smtp_address.empty?
        raise ConfigurationError,
              "REMINDER_FROM en SMTP_ADDRESS moeten zijn ingesteld."
      end

      unless @from.match?(/\A[^\s@\r\n]+@[^\s@\r\n]+\z/)
        raise ConfigurationError,
              "REMINDER_FROM is geen geldig e-mailadres."
      end

      unless @smtp_port.is_a?(Integer) && @smtp_port.between?(1, 65_535)
        raise ConfigurationError,
              "SMTP_PORT moet een geldig poortnummer zijn."
      end

      unless AUTHENTICATION_TYPES.include?(@authentication)
        raise ConfigurationError,
              "SMTP_AUTHENTICATION moet plain, login of cram_md5 zijn."
      end

      if @username.empty? != @password.empty?
        raise ConfigurationError,
              "SMTP_USERNAME en SMTP_PASSWORD moeten allebei worden ingevuld."
      end
    end

    def deliver(employee:, week_start:, week_end:)
      unless employee.email.to_s.match?(/\A[^\s@\r\n]+@[^\s@\r\n]+\z/)
        raise ConfigurationError,
              "De medewerker heeft geen geldig e-mailadres."
      end

      subject =
        "Herinnering urenregistratie: week van #{week_start.strftime('%d-%m-%Y')}"

      body = <<~TEXT
        Beste #{employee.name},

        Volgens de registratie in Simplicate is je urenweek van #{week_start.strftime('%d-%m-%Y')} tot en met #{week_end.strftime('%d-%m-%Y')} nog niet ingediend.

        Controleer je urenregistratie en dien de urenweek in via Simplicate.

        Alvast bedankt.
      TEXT

      message = [
        "From: #{@from}",
        "To: #{employee.email}",
        "Subject: #{subject}",
        "Date: #{Time.now.rfc2822}",
        "MIME-Version: 1.0",
        "Content-Type: text/plain; charset=UTF-8",
        "Content-Transfer-Encoding: 8bit",
        "",
        body
      ].join("\r\n")

      smtp = @smtp_factory.call(@smtp_address, @smtp_port)
      smtp.enable_starttls_auto if @starttls

      if @username.empty?
        smtp.start(Socket.gethostname) do |connection|
          connection.send_message(message, @from, employee.email)
        end
      else
        smtp.start(
          Socket.gethostname,
          @username,
          @password,
          @authentication.to_sym
        ) do |connection|
          connection.send_message(message, @from, employee.email)
        end
      end
    end
  end

  class Runner
    def initialize(
      client:,
      store:,
      mailer:,
      send_reminders:,
      employee_ids: [],
      output: $stdout
    )
      @client = client
      @store = store
      @mailer = mailer
      @send_reminders = send_reminders
      @employee_ids = employee_ids.map(&:to_s).map(&:strip).reject(&:empty?).uniq
      @output = output

      if @send_reminders && (!@store || !@mailer)
        raise ConfigurationError,
              "Verzendmodus vereist een database en een mailer."
      end
    end

    def run(week_start:)
      unless week_start.is_a?(Date) && week_start.monday?
        raise ArgumentError, "week_start moet een maandag zijn."
      end

      week_end = week_start + 6

      employees = @client.employees

      if @employee_ids.any?
        available_ids = employees.map(&:id)
        missing_ids = @employee_ids - available_ids

        if missing_ids.any?
          raise ConfigurationError,
                "Onbekende Simplicate-medewerker-ID(s): #{missing_ids.join(', ')}."
        end

        employees.select! do |employee|
          @employee_ids.include?(employee.id)
        end
      end

      late = employees.reject do |employee|
        @client.submitted?(
          employee_id: employee.id,
          date: week_start
        )
      end

      @output.puts(
        "Week #{week_start} t/m #{week_end}: " \
        "#{late.length} medewerker(s) missen de indiening."
      )

      late.each do |employee|
        if employee.email.nil?
          @output.puts(
            "WAARSCHUWING: #{employee.name} (#{employee.id}) " \
            "heeft geen geldig e-mailadres; geen e-mail verstuurd."
          )
          next
        end

        unless @send_reminders
          @output.puts(
            "DRY RUN: #{employee.name} <#{employee.email}>"
          )
          next
        end

        next unless @store.claim(
          employee_id: employee.id,
          week_start: week_start.iso8601
        )

        begin
          @mailer.deliver(
            employee: employee,
            week_start: week_start,
            week_end: week_end
          )

          @store.mark_sent(
            employee_id: employee.id,
            week_start: week_start.iso8601
          )

          @output.puts(
            "Herinnering verstuurd naar medewerker #{employee.id}."
          )
        rescue StandardError
          @store.release(
            employee_id: employee.id,
            week_start: week_start.iso8601
          )
          raise
        end
      end

      late.length
    end
  end

  module_function

  def previous_week_start(today = Date.today)
    this_monday = today - (today.cwday - 1)
    this_monday - 7
  end
end