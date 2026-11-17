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

module Jane
  class ScheduleError < Exception
  end

  struct ScheduleWindow
    DAY_NAMES = %w(mon tue wed thu fri sat sun)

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
      minute = time.hour * 60 + time.minute
      @days.includes?(ScheduleWindow.weekday(time)) && minute >= @start_min && minute < @end_min
    end

    # First moment after `time` (within a week) that this window opens.
    def next_start(time : Time) : Time?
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

    # No stanzas means "always".
    def active?(time : Time) : Bool
      @windows.empty? || @windows.any?(&.covers?(time))
    end
  end
end
