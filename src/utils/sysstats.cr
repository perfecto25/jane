require "json"

# # System statistics for the metrics sent to HQ (`metrics.system`).
##
# # Two flat maps of name => number:
# #   counters  kernel counters that only ever grow (HQ turns the difference between
# #             two reports into a per-second rate, like the network interface counters)
# #   gauges    values that go up and down (HQ keeps average and peak per interval)
##
# # Names are `<group>.<field>`, e.g. `tcp.retrans_segs`; per-device names are
# # `disk.<device>.<field>` and `temp.<chip>.<label>`. A source that is missing on a
# # host (no /proc/net/snmp, no sensors, no chrony) is skipped, never an error.

{% if flag?(:linux) %}
  lib LibTimex
    struct Timeval
      sec : Int64
      usec : Int64
    end

    # struct timex from <sys/timex.h> (64-bit Linux, identical on x86_64 and aarch64).
    struct Timex
      modes : UInt32
      offset : Int64
      freq : Int64
      maxerror : Int64
      esterror : Int64
      status : Int32
      constant : Int64
      precision : Int64
      tolerance : Int64
      time : Timeval
      tick : Int64
      ppsfreq : Int64
      jitter : Int64
      shift : Int32
      stabil : Int64
      jitcnt : Int64
      calcnt : Int64
      errcnt : Int64
      stbcnt : Int64
      tai : Int32
      pad : StaticArray(Int32, 11)
    end

    fun adjtimex(buf : Timex*) : Int32
  end
{% end %}

module Jane
  module SysStats
    extend self

    struct Result
      include JSON::Serializable
      property counters : Hash(String, Int64)
      property gauges : Hash(String, Float64)

      def initialize(@counters = {} of String => Int64, @gauges = {} of String => Float64)
      end
    end

    # /proc/net/snmp field => our name. Only the fields the HQ dashboards use.
    SNMP_FIELDS = {
      "Tcp" => {
        "ActiveOpens" => "tcp.active_opens", "PassiveOpens" => "tcp.passive_opens",
        "AttemptFails" => "tcp.attempt_fails", "EstabResets" => "tcp.estab_resets",
        "InSegs" => "tcp.in_segs", "OutSegs" => "tcp.out_segs", "RetransSegs" => "tcp.retrans_segs",
        "InErrs" => "tcp.in_errs", "OutRsts" => "tcp.out_rsts", "InCsumErrors" => "tcp.in_csum_errors",
      },
      "Udp" => {
        "InDatagrams" => "udp.in_datagrams", "OutDatagrams" => "udp.out_datagrams",
        "NoPorts" => "udp.no_ports", "InErrors" => "udp.in_errors",
        "RcvbufErrors" => "udp.rcvbuf_errors", "SndbufErrors" => "udp.sndbuf_errors",
        "InCsumErrors" => "udp.in_csum_errors",
      },
      "Icmp" => {
        "InMsgs" => "icmp.in_msgs", "OutMsgs" => "icmp.out_msgs",
        "InErrors" => "icmp.in_errors", "OutErrors" => "icmp.out_errors",
        "InCsumErrors" => "icmp.in_csum_errors",
        "InDestUnreachs" => "icmp.in_dest_unreachs", "OutDestUnreachs" => "icmp.out_dest_unreachs",
      },
    }

    # /proc/net/netstat TcpExt fields: handshake trouble and the out-of-order queue.
    TCPEXT_FIELDS = {
      "ListenOverflows" => "tcp.listen_overflows", "ListenDrops" => "tcp.listen_drops",
      "TCPSynRetrans" => "tcp.syn_retrans", "TCPTimeouts" => "tcp.timeouts",
      "TCPOFOQueue" => "tcp.ofo_queue", "TCPOFODrop" => "tcp.ofo_drop", "TCPOFOMerge" => "tcp.ofo_merge",
    }

    # /proc/vmstat field => our name (paging, swapping, faults, OOM kills).
    VMSTAT_FIELDS = {
      "pgpgin" => "vm.pgpgin", "pgpgout" => "vm.pgpgout",
      "pswpin" => "vm.pswpin", "pswpout" => "vm.pswpout",
      "pgfault" => "vm.pgfault", "pgmajfault" => "vm.pgmajfault",
      "oom_kill" => "vm.oom_kill",
    }

    # Sensible range for a temperature reading, in °C; anything else is a bad sensor.
    TEMP_MIN = -50.0
    TEMP_MAX = 250.0

    def collect(proc_root : String = "/proc", sys_root : String = "/sys") : Result
      r = Result.new
      parse_stat(read(File.join(proc_root, "stat")), r)
      parse_vmstat(read(File.join(proc_root, "vmstat")), r)
      parse_snmp(read(File.join(proc_root, "net/snmp")), r)
      parse_tcpext(read(File.join(proc_root, "net/netstat")), r)
      parse_file_nr(read(File.join(proc_root, "sys/fs/file-nr")), r)
      parse_diskstats(read(File.join(proc_root, "diskstats")), physical_disks(File.join(sys_root, "block")), r)
      collect_temps(sys_root, r)
      collect_clock(r) if proc_root == "/proc"
      r
    end

    private def read(path : String) : String
      File.read(path)
    rescue
      ""
    end

    # `intr` (total interrupts since boot, first number) and `ctxt` (context switches).
    def parse_stat(text : String, r : Result)
      text.each_line do |line|
        f = line.split
        case f[0]?
        when "intr" then f[1]?.try(&.to_i64?).try { |v| r.counters["cpu.interrupts"] = v }
        when "ctxt" then f[1]?.try(&.to_i64?).try { |v| r.counters["cpu.context_switches"] = v }
        end
      end
    end

    def parse_vmstat(text : String, r : Result)
      text.each_line do |line|
        k, _, v = line.partition(' ')
        if name = VMSTAT_FIELDS[k]?
          v.strip.to_i64?.try { |n| r.counters[name] = n }
        end
      end
    end

    # Both snmp-style files come in pairs of lines: `Proto: names...` then `Proto: values...`.
    private def each_pair(text : String, &)
      header = nil.as(Array(String)?)
      proto = ""
      text.each_line do |line|
        f = line.split
        next if f.empty?
        if header && f[0] == proto
          yield proto.chomp(':'), header, f
          header = nil
        else
          proto = f[0]
          header = f
        end
      end
    end

    def parse_snmp(text : String, r : Result)
      each_pair(text) do |proto, names, values|
        fields = SNMP_FIELDS[proto]?
        next unless fields
        names.each_with_index do |n, i|
          next unless i > 0 && (name = fields[n]?)
          values[i]?.try(&.to_i64?).try { |v| r.counters[name] = v }
        end
        if proto == "Tcp" && (i = names.index("CurrEstab")) && (v = values[i]?.try(&.to_f?))
          r.gauges["tcp.curr_estab"] = v
        end
      end
    end

    def parse_tcpext(text : String, r : Result)
      each_pair(text) do |proto, names, values|
        next unless proto == "TcpExt"
        names.each_with_index do |n, i|
          next unless i > 0 && (name = TCPEXT_FIELDS[n]?)
          values[i]?.try(&.to_i64?).try { |v| r.counters[name] = v }
        end
      end
    end

    # allocated, unused, max
    def parse_file_nr(text : String, r : Result)
      f = text.split
      return unless f.size >= 3
      alloc, unused, max = f[0].to_i64?, f[1].to_i64?, f[2].to_i64?
      r.gauges["fd.open"] = (alloc - (unused || 0_i64)).to_f if alloc
      # An unlimited max shows up as a huge number; keep it, HQ treats it as "no limit".
      r.gauges["fd.max"] = max.to_f if max && max < 1_i64 << 52
    end

    # Whole physical block devices (sda, nvme0n1, vda). Partitions, loop, ram, and
    # device-mapper/md devices are left out so the same I/O is not counted twice.
    def physical_disks(block_dir : String) : Set(String)
      set = Set(String).new
      Dir.each_child(block_dir) { |d| set << d if File.exists?(File.join(block_dir, d, "device")) }
      set
    rescue
      Set(String).new
    end

    # major minor name reads reads_merged sectors_read ms_reading writes writes_merged sectors_written ms_writing in_flight io_ms ...
    def parse_diskstats(text : String, disks : Set(String), r : Result)
      text.each_line do |line|
        f = line.split
        next unless f.size >= 13 && disks.includes?(f[2])
        d = f[2]
        {"reads" => 3, "writes" => 7, "io_ms" => 12}.each do |k, i|
          f[i].to_i64?.try { |v| r.counters["disk.#{d}.#{k}"] = v }
        end
        # Sectors are always 512 bytes in /proc/diskstats.
        f[5].to_i64?.try { |v| r.counters["disk.#{d}.read_bytes"] = v * 512 }
        f[9].to_i64?.try { |v| r.counters["disk.#{d}.write_bytes"] = v * 512 }
      end
    end

    # Temperatures from hwmon (`temp*_input`, millidegrees), falling back to thermal zones.
    def collect_temps(sys_root : String, r : Result)
      hwmon = File.join(sys_root, "class/hwmon")
      chips = (Dir.children(hwmon).sort rescue [] of String)
      names = chips.map { |c| read(File.join(hwmon, c, "name")).strip.presence || c }
      chips.each_with_index do |chip, ci|
        # Two chips with the same name (nvme0, nvme1) get a numeric suffix.
        chip_name = names.count(names[ci]) > 1 ? "#{names[ci]}#{names[0...ci].count(names[ci])}" : names[ci]
        dir = File.join(hwmon, chip)
        (Dir.children(dir).select(&.matches?(/\Atemp\d+_input\z/)).sort rescue [] of String).each do |f|
          idx = f.sub("_input", "")
          milli = read(File.join(dir, f)).strip.to_i64?
          next unless milli
          label = read(File.join(dir, "#{idx}_label")).strip.presence || idx
          add_temp(r, "temp.#{chip_name}.#{label}", milli / 1000.0)
        end
      end
      return if r.gauges.keys.any?(&.starts_with?("temp."))
      thermal = File.join(sys_root, "class/thermal")
      (Dir.children(thermal).select(&.starts_with?("thermal_zone")).sort rescue [] of String).each do |z|
        milli = read(File.join(thermal, z, "temp")).strip.to_i64?
        next unless milli
        type = read(File.join(thermal, z, "type")).strip.presence || z
        add_temp(r, "temp.#{type}.#{z}", milli / 1000.0)
      end
    end

    private def add_temp(r : Result, name : String, c : Float64)
      r.gauges[name] = c.round(1) if c >= TEMP_MIN && c <= TEMP_MAX
    end

    @@chrony_at = nil.as(Time::Instant?)
    @@chrony = nil.as(Tuple(Float64, Float64)?)

    # Clock state and offset. Always from the kernel (adjtimex); when chrony is
    # running, its measured offset and stratum are used instead, because chrony
    # slews the clock itself and leaves the kernel's offset field at 0.
    #   clock.synced        1 when the kernel considers the clock synchronized
    #   clock.offset_us     offset from the time source in microseconds (signed)
    #   clock.maxerror_us   kernel's estimated maximum error in microseconds
    #   clock.stratum       NTP stratum (chrony only)
    def collect_clock(r : Result)
      {% if flag?(:linux) %}
        tx = LibTimex::Timex.new
        tx.modes = 0_u32 # read only
        state = LibTimex.adjtimex(pointerof(tx))
        if state >= 0
          unsynced = state == 5 || (tx.status & 0x40) != 0 # TIME_ERROR / STA_UNSYNC
          r.gauges["clock.synced"] = unsynced ? 0.0 : 1.0
          nano = (tx.status & 0x2000) != 0 # STA_NANO: offset is in ns, not µs
          r.gauges["clock.offset_us"] = nano ? tx.offset / 1000.0 : tx.offset.to_f
          r.gauges["clock.maxerror_us"] = tx.maxerror.to_f
        end
      {% end %}
      if c = chrony_tracking
        r.gauges["clock.offset_us"] = c[0]
        r.gauges["clock.stratum"] = c[1]
      end
    end

    # `chronyc -c tracking`, at most every 30 s. Returns {last offset in µs, stratum}.
    private def chrony_tracking : Tuple(Float64, Float64)?
      now = Time.instant
      last = @@chrony_at
      return @@chrony if last && now - last < 30.seconds
      @@chrony_at = now
      @@chrony = begin
        # No -t flag: its meaning differs between chrony versions, so bound the run ourselves.
        proc = Process.new("chronyc", ["-c", "tracking"], output: Process::Redirect::Pipe, error: Process::Redirect::Close)
        done = Channel(String).new(1)
        spawn { done.send(proc.output.gets_to_end) }
        select
        when text = done.receive
          proc.wait.success? ? parse_chrony(text) : nil
        when timeout(3.seconds)
          proc.terminate rescue nil
          nil
        end
      rescue
        nil # chronyc not installed
      end
    end

    # CSV: refid,name,stratum,ref time,system time,last offset(s),rms offset,freq,...
    def parse_chrony(csv : String) : Tuple(Float64, Float64)?
      f = csv.strip.split(',')
      return nil unless f.size >= 6
      stratum, offset = f[2].to_f?, f[5].to_f?
      return nil unless stratum && offset
      {offset * 1_000_000.0, stratum}
    end
  end
end
