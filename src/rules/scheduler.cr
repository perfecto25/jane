## scheduler.cr — `every N cycles`
##
## A check with `every 15` runs on the first cycle and then on every 15th.
## In between, its last results are returned unchanged (the same objects), so
## the status table and HQ keep showing them and the Engine knows not to count
## them as a new evaluation.

module Jane
  class Scheduler
    getter cycle : Int64 = 0

    def initialize
      @cache = {} of String => Array(Monitor::Check)
      @last_run = {} of String => Int64
      @last_time = {} of String => Time
    end

    # Call once at the start of every daemon cycle.
    def tick : Nil
      @cycle += 1
    end

    # The results of the check's last run, if it has run.
    def last(key : String) : Array(Monitor::Check)?
      @cache[key]?
    end

    # With a cron `schedule`, the check runs only when `schedule.due?` says a
    # matching minute has passed since its last run (the cache is returned
    # in between), whatever the cycle length.
    def run(key : String, every : Int32, schedule : Schedule? = nil, now : Time = Time.local, & : -> Array(Monitor::Check)) : Array(Monitor::Check)
      cached = @cache[key]?
      last = @last_run[key]?
      if cached && last && every > 1 && @cycle - last < every
        return cached
      end
      if cached && schedule && schedule.cron? && !schedule.due?(@last_time[key]?, now)
        return cached
      end
      results = yield
      @cache[key] = results
      @last_run[key] = @cycle
      @last_time[key] = now
      results
    end
  end
end
