require "date"
require "thread"

module WeeklyHoursReminder
  class DashboardCheckManager
    def initialize
      @jobs = {}
      @queue = []
      @worker_running = false
      @sequence = 0
      @lock = Mutex.new
    end

    def start(week_starts, scope: "default", &work)
      weeks_key = job_key(week_starts)
      key = "#{weeks_key}:#{scope}"
      @lock.synchronize do
        existing = @jobs[key]
        return duplicate(existing) if existing && %w[queued running].include?(existing[:status])

        @sequence += 1
        job = {
          key: key,
          weeks_key: weeks_key,
          sequence: @sequence,
          status: "queued",
          completed: 0,
          total: week_starts.length,
          current_week: week_starts.first,
          result: nil,
          error: nil,
        }
        @jobs[key] = job
        @queue << [job, work]
        start_worker unless @worker_running
        duplicate(job)
      end
    end

    def status(week_starts)
      @lock.synchronize do
        weeks_key = job_key(week_starts)
        job = @jobs.values
                    .select { |candidate| candidate[:weeks_key] == weeks_key }
                    .max_by { |candidate| candidate[:sequence] }
        job && duplicate(job)
      end
    end

    private

    def job_key(week_starts)
      week_starts.map(&:iso8601).join(",")
    end

    def duplicate(job)
      job.dup
    end

    def start_worker
      @worker_running = true
      Thread.new do
        Thread.current.report_on_exception = false
        process_queue
      end
    end

    def process_queue
      loop do
        item = @lock.synchronize do
          next_item = @queue.shift
          if next_item
            next_item.first[:status] = "running"
          else
            @worker_running = false
          end
          next_item
        end
        break unless item

        job, work = item
        begin
          result = work.call(lambda do |completed, current_week|
            @lock.synchronize do
              job[:completed] = completed
              job[:current_week] = current_week
            end
          end)
          @lock.synchronize do
            job[:status] = "completed"
            job[:completed] = job[:total]
            job[:result] = result
          end
        rescue StandardError => error
          warn "Dashboardcontrole mislukt: #{error.class}: #{error.message}"
          @lock.synchronize do
            job[:status] = "failed"
            job[:error] = error.message
          end
        end
      end
    end
  end
end
