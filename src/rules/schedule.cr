## schedule.cr — `schedule <days> <start>-<end>`
##
## A check with one or more schedule stanzas only runs (in the daemon) while
## the host's local time falls inside one of them; with none it always runs.
##
##   schedule mon-fri 08:00-16:00        Monday to Friday, 08:00 to 16:00
##   schedule sat,sun 9am-1pm            Saturday and Sunday, 09:00 to 13:00
##
## A day range applies the time window to EACH day (mon-tue 08:00-16:00 is
## Monday 08-16 and Tuesday 08-16, not Monday 08:00 through Tuesday 16:00).
## Windows don't wrap: the start must be before the end, and a range's first
## day before its last. A window ends at its end time exclusive, so
## 08:00-12:00 and 12:00-16:00 sit side by side without overlapping.
##
## A quoted cron expression is also a schedule:
##
##   schedule "*/15 9-17 * * 1-5"        minute hour day-of-month month day-of-week
##
## Its month, day and hour fields are the window (09:00-17:59 on weekdays
## here) and its minute field says when inside the window the check runs: at
## minutes 0, 15, 30 and 45, regardless of the daemon cycle. See CronSpec.

module Jane
  class ScheduleError < Exception
  end

  # A five-field cron expression: minute hour day-of-month month day-of-week.
  # Supports `*`, lists (1,15), ranges (9-17), steps (*/15, 0-30/10) and the
  # names jan-dec and sun-sat. Day of week is 0-7 (0 and 7 are Sunday). As in
  # cron, when both day-of-month and day-of-week are restricted a day matches
  # if either does.
  class CronSpec
    MONTH_NAMES = %w(jan feb mar apr may jun jul aug sep oct nov dec)
    CRON_DAYS   = %w(sun mon tue wed thu fri sat)

    getter text : String
    getter minutes : Set(Int32)
    getter hours : Set(Int32)
    getter doms : Set(Int32)
    getter months : Set(Int32)
    getter dows : Set(Int32) # 0 = Sunday
    @dom_any : Bool
    @dow_any : Bool

    def initialize(@text : String)
      fields = @text.split
      unless fields.size == 5
        raise ScheduleError.new("cron schedule '#{@text}' needs 5 fields (minute hour day-of-month month day-of-week), got #{fields.size}")
      end
      @minutes = field(fields[0], 0, 59, "minute")
      @hours = field(fields[1], 0, 23, "hour")
      @doms = field(fields[2], 1, 31, "day-of-month")
      @months = field(fields[3], 1, 12, "month", MONTH_NAMES, 1)
      @dows = field(fields[4], 0, 7, "day-of-week", CRON_DAYS, 0).map { |d| d % 7 }.to_set
      @dom_any = fields[2] == "*"
      @dow_any = fields[4] == "*"
    end

    # Does `time` fall inside the schedule's window: month, day and hour
    # match (the minute is when to run inside it, see #minute?).
    def covers?(time : Time) : Bool
      @months.includes?(time.month) && @hours.includes?(time.hour) && day?(time)
    end

    def minute?(time : Time) : Bool
      @minutes.includes?(time.minute)
    end

    # The next moment after `time` (within 8 days) that the window opens.
    def next_window_start(time : Time) : Time?
      hour = Time.local(time.year, time.month, time.day, time.hour, location: time.location)
      (1..192).each do |h|
        t = hour + h.hours
        return t if covers?(t) && !covers?(t - 1.hour)
      end
      nil
    end

    private def day?(time : Time) : Bool
      dom = @doms.includes?(time.day)
      dow = @dows.includes?(time.day_of_week.value % 7)
      if !@dom_any && !@dow_any
        dom || dow
      else
        dom && dow
      end
    end

    private def field(spec : String, min : Int32, max : Int32, what : String, names : Array(String)? = nil, name_base : Int32 = 0) : Set(Int32)
      values = Set(Int32).new
      spec.split(',').each do |part|
        raise ScheduleError.new("cron schedule '#{@text}' has an empty #{what} entry") if part.empty?
        range, slash, step_text = part.partition('/')
        step = 1
        unless slash.empty?
          step = step_text.to_i? || raise ScheduleError.new("cron #{what} step '#{step_text}' is not a number in '#{@text}'")
          raise ScheduleError.new("cron #{what} step must be at least 1 in '#{@text}'") if step < 1
        end
        lo, hi = if range == "*"
                   {min, max}
                 else
                   a, dash, b = range.partition('-')
                   first = number(a, min, max, what, names, name_base)
                   last = dash.empty? ? (slash.empty? ? first : max) : number(b, min, max, what, names, name_base)
                   {first, last}
                 end
        raise ScheduleError.new("cron #{what} range '#{range}' runs backwards in '#{@text}'") if hi < lo
        v = lo
        while v <= hi
          values << v
          v += step
        end
      end
      values
    end

    private def number(text : String, min : Int32, max : Int32, what : String, names : Array(String)?, name_base : Int32) : Int32
      n = text.to_i?
      if n.nil? && names && (i = names.index(text.downcase[0, 3]))
        n = i + name_base
      end
      raise ScheduleError.new("'#{text}' is not a valid cron #{what} in '#{@text}'") unless n
      raise ScheduleError.new("cron #{what} #{n} is out of range (#{min}-#{max}) in '#{@text}'") unless min <= n <= max
      n
    end
  end

  struct ScheduleWindow
    DAY_NAMES = %w(mon tue wed thu fri sat sun)

    # Set for a `schedule "<cron>"` window; days and times then cover everything.
    getter cron : CronSpec? = nil

    def self.cron(spec : CronSpec, line : Int32 = 0) : ScheduleWindow
      w = new((0..6).to_a, 0, 1440, "cron \"#{spec.text}\"", line)
      w.cron = spec
      w
    end

    protected def cron=(@cron : CronSpec?)
    end

    getter days : Array(Int32)  # 0 = Monday … 6 = Sunday, sorted
    getter start_min : Int32    # minutes after midnight
    getter end_min : Int32      # exclusive; 1440 = end of day
    getter text : String        # as written, for messages
    getter line : Int32         # where it was written, for overlap messages

    def initialize(@days, @start_min, @end_min, @text, @line = 0)
    end

    def self.weekday(time : Time) : Int32
      (time.day_of_week.value + 6) % 7 # Time: Monday = 1 … Sunday = 7
    end

    def covers?(time : Time) : Bool
      if c = @cron
        return c.covers?(time)
      end
      minute = time.hour * 60 + time.minute
      @days.includes?(ScheduleWindow.weekday(time)) && minute >= @start_min && minute < @end_min
    end

    # First moment after `time` (within a week) that this window opens.
    def next_start(time : Time) : Time?
      if c = @cron
        return c.next_window_start(time)
      end
      (0..7).each do |offset|
        day = time + offset.days
        next unless @days.includes?(ScheduleWindow.weekday(day))
        opens = Time.local(day.year, day.month, day.day, @start_min // 60, @start_min % 60, location: time.location)
        return opens if opens > time
      end
      nil
    end

    # Days shared with `other`, if the time windows also intersect.
    def overlap(other : ScheduleWindow) : Array(Int32)
      return [] of Int32 if @cron || other.cron # cron windows may overlap; they are simply a union
      return [] of Int32 unless @start_min < other.end_min && other.start_min < @end_min
      @days & other.days
    end

    # ---------------------------------------------------------------- parsing

    # "mon", "mon-fri", "tuesday"; a list of them comes from comma-separated tokens.
    def self.parse_days(specs : Array(String)) : Array(Int32)
      days = [] of Int32
      specs.each do |spec|
        first, dash, last = spec.partition('-')
        a = day_index(first)
        b = dash.empty? ? a : day_index(last)
        if b < a
          raise ScheduleError.new("day range '#{spec}' runs backwards (#{DAY_NAMES[a]} comes after #{DAY_NAMES[b]}); a day range can't wrap past Sunday, list the days instead (fri,sat,sun,mon)")
        end
        (a..b).each do |d|
          raise ScheduleError.new("#{DAY_NAMES[d]} is listed twice in the same schedule") if days.includes?(d)
          days << d
        end
      end
      days.sort
    end

    def self.day_index(name : String) : Int32
      key = name.downcase
      idx = DAY_NAMES.index { |d| key == d || (key.size > 3 && key.starts_with?(d) && full_name?(d, key)) }
      raise ScheduleError.new("'#{name}' is not a day (use mon, tue, wed, thu, fri, sat, sun)") unless idx
      idx
    end

    private def self.full_name?(short : String, key : String) : Bool
      {"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}.includes?(key)
    end

    # "08:00-16:00", "8am-4pm", "9:30-17:15" → {start, end} in minutes.
    # A bare hour ("6-7") is rejected as ambiguous.
    def self.parse_times(spec : String) : Tuple(Int32, Int32)
      parts = spec.split('-')
      unless parts.size == 2 && !parts[0].empty? && !parts[1].empty?
        raise ScheduleError.new("'#{spec}' is not a time range (use 08:00-16:00 or 8am-4pm)")
      end
      s = parse_time(parts[0], false)
      e = parse_time(parts[1], true)
      if s >= e
        why = s == e ? "are the same" : "the start is after the end"
        raise ScheduleError.new("time range '#{spec}' is empty: #{why}; windows can't run past midnight, split one into two schedule lines")
      end
      {s, e}
    end

    # 24-hour with minutes (8:00, 08:30, 16:45, 24:00 as an end) or 12-hour (8am, 4:30pm).
    # 12am is midnight, 12pm is noon.
    def self.parse_time(text : String, is_end : Bool) : Int32
      m = /\A(\d{1,2})(?::(\d{2}))?(am|pm)?\z/i.match(text) ||
          raise ScheduleError.new("'#{text}' is not a time (use 08:00 or 8am)")
      hour = m[1].to_i
      minute = m[2]?.try(&.to_i) || 0
      meridiem = m[3]?.try(&.downcase)
      raise ScheduleError.new("'#{text}' has minutes above 59") if minute > 59
      if meridiem.nil? && m[2]?.nil?
        h = hour.to_s.rjust(2, '0')
        raise ScheduleError.new("'#{text}' is ambiguous (am or pm?): write #{h}:00 for 24-hour time, or #{text}am / #{text}pm")
      end
      if meridiem
        raise ScheduleError.new("'#{text}' is not a valid 12-hour time (hour must be 1-12)") unless 1 <= hour <= 12
        hour = hour % 12
        hour += 12 if meridiem == "pm"
        return hour * 60 + minute
      end
      if hour == 24 && minute == 0 && is_end
        return 1440
      end
      raise ScheduleError.new("'#{text}' is not a valid time (hour must be 0-23; 24:00 is allowed only as an end time)") if hour > 23
      hour * 60 + minute
    end
  end

  class Schedule
    getter windows : Array(ScheduleWindow)

    def initialize(@windows = [] of ScheduleWindow)
    end

    def empty? : Bool
      @windows.empty?
    end

    # The windows as written, for messages: "mon-tue 8am-4pm; thu-fri 12am-3pm".
    def describe : String
      @windows.map(&.text).join("; ")
    end

    # When the schedule next opens, or nil if it is open now / has no windows.
    def next_start(time : Time) : Time?
      return nil if active?(time)
      @windows.compact_map(&.next_start(time)).min?
    end

    # A `schedule "<cron>"` is among the windows.
    def cron? : Bool
      @windows.any?(&.cron)
    end

    # Whether a check should run now, given when it last ran (nil = never).
    # Inside a plain window it runs every cycle. Inside a cron window it runs
    # when a minute matching the cron's minute field has passed since the last
    # run, so `*/15` means every 15 minutes whatever the daemon cycle is.
    def due?(last_run : Time?, now : Time) : Bool
      return true if last_run.nil?
      open = @windows.select(&.covers?(now))
      return true if open.empty? || open.any? { |w| w.cron.nil? }
      crons = open.compact_map(&.cron)
      # Every whole minute after the last run's minute, up to now's.
      from = last_run.at_beginning_of_minute
      t = now.at_beginning_of_minute
      steps = 0
      while t > from && steps < 1440
        return true if crons.any?(&.minute?(t))
        t -= 1.minute
        steps += 1
      end
      false
    end

    # No stanzas means "always".
    def active?(time : Time) : Bool
      @windows.empty? || @windows.any?(&.covers?(time))
    end
  end
end
