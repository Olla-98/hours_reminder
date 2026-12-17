require "open3"
require "tempfile"

module WeeklyHoursReminder
  class DashboardSchedule
    LABEL = "com.olla98.hours-reminder"
    WEEKDAYS = {
      0 => "Zondag",
      1 => "Maandag",
      2 => "Dinsdag",
      3 => "Woensdag",
      4 => "Donderdag",
      5 => "Vrijdag",
      6 => "Zaterdag",
    }.freeze
    DEFAULT = { weekday: 1, hour: 8, minute: 30, installed: false }.freeze

    def initialize(path: File.expand_path("~/Library/LaunchAgents/#{LABEL}.plist"),
                   command_runner: ->(*command) { Open3.capture3(*command) })
      @path = path
      @command_runner = command_runner
    end

    def current
      return DEFAULT.dup unless File.file?(@path)

      {
        weekday: read_integer("Weekday"),
        hour: read_integer("Hour"),
        minute: read_integer("Minute"),
        installed: true,
      }
    end

    def update(weekday:, hour:, minute:)
      weekday = integer_in_range(weekday, 0..6, "dag")
      hour = integer_in_range(hour, 0..23, "uur")
      minute = integer_in_range(minute, 0..59, "minuut")
      unless File.file?(@path)
        raise ConfigurationError,
              "Automatische planning is niet geïnstalleerd. Installeer eerst de LaunchAgent volgens de README."
      end

      original = File.binread(@path)
      mode = File.stat(@path).mode & 0o777
      loaded = launch_agent_loaded?
      Tempfile.create(["hours-reminder-", ".plist"], File.dirname(@path)) do |temporary|
        temporary.binmode
        temporary.write(original)
        temporary.flush
        File.chmod(mode, temporary.path)

        replace_integer(temporary.path, "Weekday", weekday)
        replace_integer(temporary.path, "Hour", hour)
        replace_integer(temporary.path, "Minute", minute)
        remove_start_interval(temporary.path)
        run_command("plutil", "-lint", temporary.path)

        run_command("/bin/launchctl", "bootout", "gui/#{Process.uid}", @path) if loaded
        File.rename(temporary.path, @path)
        run_command("/bin/launchctl", "bootstrap", "gui/#{Process.uid}", @path)
      rescue StandardError => error
        restore_plist(original, mode, loaded)
        raise ConfigurationError, "Automatische planning kon niet worden bijgewerkt: #{error.message}"
      end

      current
    end

    private

    def read_integer(key)
      output = run_command(
        "plutil", "-extract", "StartCalendarInterval.#{key}", "raw", "-o", "-", @path,
      )
      Integer(output.strip)
    rescue ArgumentError
      raise ConfigurationError, "De LaunchAgent bevat geen geldige planning voor #{key}."
    end

    def replace_integer(path, key, value)
      run_command(
        "plutil", "-replace", "StartCalendarInterval.#{key}", "-integer", value.to_s, path,
      )
    end

    def remove_start_interval(path)
      _output, _error, status = @command_runner.call(
        "plutil", "-extract", "StartInterval", "raw", "-o", "-", path,
      )
      run_command("plutil", "-remove", "StartInterval", path) if status.success?
    end

    def integer_in_range(value, range, label)
      integer = Integer(value)
      raise ConfigurationError, "Ongeldige #{label} voor de automatische planning." unless range.cover?(integer)

      integer
    rescue ArgumentError, TypeError
      raise ConfigurationError, "Ongeldige #{label} voor de automatische planning."
    end

    def launch_agent_loaded?
      _output, _error, status = @command_runner.call(
        "/bin/launchctl", "print", "gui/#{Process.uid}/#{LABEL}",
      )
      status.success?
    end

    def run_command(*command)
      output, error, status = @command_runner.call(*command)
      return output if status.success?

      detail = error.to_s.strip
      detail = output.to_s.strip if detail.empty?
      raise ConfigurationError, "#{File.basename(command.first)} is mislukt: #{detail}"
    end

    def restore_plist(original, mode, was_loaded)
      File.binwrite(@path, original)
      File.chmod(mode, @path)
      return unless was_loaded

      @command_runner.call("/bin/launchctl", "bootout", "gui/#{Process.uid}", @path)
      @command_runner.call("/bin/launchctl", "bootstrap", "gui/#{Process.uid}", @path)
    rescue StandardError => error
      warn "Herstellen van de vorige LaunchAgent-planning is mislukt: #{error.message}"
    end
  end
end
