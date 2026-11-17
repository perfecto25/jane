## topprocs.cr — the busiest processes, for the metrics sent to HQ (`set top_procs on`)
##
## Top 30 by memory (RSS), CPU and disk I/O. Network usage is not included:
## Linux keeps no per-process packet counters in /proc.

require "json"
require "./proctable"

module Jane
  module TopProcs
    extend self

    LIMIT = 30

    # Extra facts about a process, read only for the processes that made a list.
    struct Details
      include JSON::Serializable
      property cmdline : String      # full command line, arguments included
      property uptime_seconds : Int64 # how long the process has been running
      property user : String         # owner (uid if it has no name)

      def initialize(@cmdline, @uptime_seconds, @user)
      end
    end

    struct ProcStat
      include JSON::Serializable
      property pid : Int32
      property name : String
      property cpu_pct : Float64 # % of the whole machine, like process checks
      property rss_bytes : Int64
      # Absent when /proc/<pid>/io can't be read (other users' processes, unless root).
      @[JSON::Field(emit_null: false)]
      property io_read_bps : Float64?
      @[JSON::Field(emit_null: false)]
      property io_write_bps : Float64?
      @[JSON::Field(emit_null: false)]
      property details : Details?

      def initialize(@pid, @name, @cpu_pct, @rss_bytes, @io_read_bps, @io_write_bps, @details = nil)
      end

      def io_bps : Float64
        (io_read_bps || 0.0) + (io_write_bps || 0.0)
      end
    end

    struct Result
      include JSON::Serializable
      property by_memory : Array(ProcStat)
      property by_cpu : Array(ProcStat)
      property by_disk_io : Array(ProcStat)

      def initialize(@by_memory, @by_cpu, @by_disk_io)
      end
    end

    def collect(limit : Int32 = LIMIT) : Result
      cpu = ProcTable.cpu_by_pid
      snap = ProcTable.snapshot
      io = ProcTable.io_rates_by_pid(snap.entries.keys)

      stats = {} of Int32 => ProcStat
      snap.entries.each do |pid, entry|
        rate = io[pid]?
        stats[pid] = ProcStat.new(pid, "", cpu[pid]? || 0.0, entry.rss, rate.try(&.read_bytes), rate.try(&.write_bytes))
      end
      all = stats.values

      by_memory = all.sort_by { |s| -s.rss_bytes }.first(limit)
      by_cpu = all.select { |s| s.cpu_pct > 0 }.sort_by { |s| -s.cpu_pct }.first(limit)
      by_io = all.select { |s| s.io_bps > 0 }.sort_by { |s| -s.io_bps }.first(limit)

      # Names and details are read only for the processes that made a list.
      full = {} of Int32 => ProcStat
      users = {} of String => String
      (by_memory + by_cpu + by_io).each do |s|
        next if full.has_key?(s.pid)
        name = comm(s.pid)
        full[s.pid] = ProcStat.new(s.pid, name, s.cpu_pct, s.rss_bytes, s.io_read_bps, s.io_write_bps,
          details(s.pid, name, snap.entries[s.pid], users))
      end
      Result.new(by_memory.map { |s| full[s.pid] }, by_cpu.map { |s| full[s.pid] }, by_io.map { |s| full[s.pid] })
    end

    private def details(pid : Int32, name : String, entry : ProcTable::Entry, users : Hash(String, String)) : Details
      Details.new(cmdline(pid, name), ProcTable.uptime_of(entry).to_i64, owner(pid, users))
    end

    # /proc/<pid>/cmdline is NUL-separated. Kernel threads have none; they
    # are shown as "[name]", like ps.
    private def cmdline(pid : Int32, name : String) : String
      raw = File.read("/proc/#{pid}/cmdline")
      return "[#{name}]" if raw.empty?
      raw.chomp('\0').gsub('\0', ' ')
    rescue File::Error
      "[#{name}]"
    end

    private def owner(pid : Int32, users : Hash(String, String)) : String
      uid = File.each_line("/proc/#{pid}/status") do |line|
        if line.starts_with?("Uid:")
          break line.split[1]
        end
      end
      return "?" unless uid.is_a?(String)
      users[uid] ||= (System::User.find_by?(id: uid).try(&.username) || uid)
    rescue File::Error
      "?"
    end

    private def comm(pid : Int32) : String
      File.read("/proc/#{pid}/comm").strip
    rescue File::Error
      "?"
    end
  end
end
