require "socket"
require "http/client"
require "openssl"
require "../version"
require "./tls"
require "json"
require "../info"
require "../monitor"
require "../config"

## all metrics, checks and anything related to Network
## submodules: Interface, Connection, Bandwidth

module Jane
  module Network
    extend self

    # ----------------------------------------------------------------
    # Network::Interface — checks if a network interface is up or down
    # ----------------------------------------------------------------
    module Interface
      extend self

      # Reads the operstate of a network interface from sysfs.
      # Returns "up", "down", "unknown", etc.
      private def read_operstate(iface_name : String) : String
        path = "/sys/class/net/#{iface_name}/operstate"
        return "missing" unless File.exists?(path)
        File.read(path).strip.downcase
      end

      # Reads basic interface statistics from /sys/class/net/<iface>/statistics
      private def read_iface_stats(iface_name : String) : Hash(Symbol, Int64)?
        base = "/sys/class/net/#{iface_name}/statistics"
        return nil unless Dir.exists?(base)

        result = Hash(Symbol, Int64).new
        {% for counter in [:rx_bytes, :tx_bytes, :rx_packets, :tx_packets, :rx_errors, :tx_errors, :rx_dropped, :tx_dropped] %}
          file = File.join(base, {{ counter.id.stringify }})
          result[{{ counter }}] = File.read(file).strip.to_i64 if File.exists?(file)
        {% end %}
        result
      rescue
        nil
      end

      private def iface_exists?(iface_name : String) : Bool
        File.exists?("/sys/class/net/#{iface_name}")
      end

      # ---------- CHECKS

      # One reading of an interface's counters.
      record Sample, at : Time::Instant, rx_bytes : Int64, tx_bytes : Int64, rx_packets : Int64, tx_packets : Int64,
        errors : Int64

      # Readings kept per check, for rates (the last two) and for totals over
      # a window (back to the longest window of the check's rules).
      @@samples = {} of String => Array(Sample)
      # Last `<speed> <duplex>` per check, for `if changed link capacity`.
      @@capacity = {} of String => String

      def check_iface(name : String, iface_check : InterfaceCheck) : Array(Monitor::Check)
        results = [] of Monitor::Check

        iface_name = iface_check.interface
        label = "Network Interface #{name} (#{iface_name})"

        unless iface_exists?(iface_name)
          results << Monitor::Check.new(
            label,
            :alert,
            "missing",
            "present",
            "Interface not found on system",
            description: iface_check.name,
            policy: iface_check.policy
          )
          return results
        end

        state = read_operstate(iface_name)
        status = (state == "up") ? :ok : :alert
        msg = status == :alert ? "Interface is #{state}" : "Interface is up"

        results << Monitor::Check.new(
          label,
          status,
          state,
          "up",
          msg,
          description: iface_check.name,
          policy: iface_check.policy
        )

        unless iface_check.rules.empty?
          key = name
          sample = take_sample(key, iface_name, iface_check.rules)
          iface_check.rules.each do |rule|
            results << evaluate(key, label, iface_name, rule, sample, iface_check)
          end
        end

        return results
      end # check_iface

      # Link speed in Mbit/s, nil when the kernel doesn't know it (virtual
      # links, links that are down).
      def read_speed(iface_name : String) : Int32?
        n = File.read("/sys/class/net/#{iface_name}/speed").strip.to_i?
        n && n > 0 ? n : nil
      rescue
        nil
      end

      def read_duplex(iface_name : String) : String
        File.read("/sys/class/net/#{iface_name}/duplex").strip.downcase
      rescue
        "unknown"
      end

      # Reads the counters and records them. A counter that went backwards
      # (reboot, driver reload) discards the history. Returns nil when the
      # counters can't be read.
      private def take_sample(key : String, iface_name : String, rules : Array(InterfaceRule)) : Sample?
        stats = read_iface_stats(iface_name) || return nil
        now = Time.instant
        sample = Sample.new(now,
          stats[:rx_bytes]? || 0_i64, stats[:tx_bytes]? || 0_i64,
          stats[:rx_packets]? || 0_i64, stats[:tx_packets]? || 0_i64,
          (stats[:rx_errors]? || 0_i64) + (stats[:tx_errors]? || 0_i64))

        history = (@@samples[key] ||= [] of Sample)
        if (last = history.last?) && counters_reset?(last, sample)
          history.clear
        end
        history << sample

        # Keep the newest reading at or before the start of the longest window
        # and everything after it; with no totals, just the previous reading.
        horizon = rules.compact_map(&.window).max?.try(&.seconds) || 0.seconds
        while history.size > 2 && history[1].at <= now - horizon
          history.shift
        end
        sample
      end

      private def counters_reset?(a : Sample, b : Sample) : Bool
        b.rx_bytes < a.rx_bytes || b.tx_bytes < a.tx_bytes || b.rx_packets < a.rx_packets || b.tx_packets < a.tx_packets
      end

      private def evaluate(key : String, label : String, iface_name : String, rule : InterfaceRule,
                           sample : Sample?, iface_check : InterfaceCheck) : Monitor::Check
        name = "#{label} #{rule.label}"
        if rule.test == "capacity"
          return evaluate_capacity(key, name, iface_name, rule)
        end
        unless sample
          return Monitor::Check.new(name, :alert, "error", rule.label, "Cannot read the counters of #{iface_name}", policy: rule.policy)
        end
        history = @@samples[key]
        prev = history.size >= 2 ? history[-2] : nil

        case rule.test
        when "upload", "download"
          rate_check(name, rule, prev, sample)
        when "saturation"
          saturation_check(name, iface_name, rule, prev, sample)
        when "errors"
          return measuring(name, rule) unless prev
          delta = sample.errors - prev.errors
          Monitor::Check.new(name, delta > 0 ? :alert : :ok, "#{delta} new", "0",
            delta > 0 ? "#{iface_name} had #{delta} transmit/receive errors since the last check" : "No new link errors",
            policy: rule.policy)
        else # total_up, total_down
          total_check(name, rule, history, sample)
        end
      end

      private def measuring(name : String, rule : InterfaceRule) : Monitor::Check
        Monitor::Check.new(name, :ok, "-", rule.format_value, "Measuring: needs two readings", policy: rule.policy)
      end

      private def rate_check(name : String, rule : InterfaceRule, prev : Sample?, cur : Sample) : Monitor::Check
        return measuring(name, rule) unless prev
        dt = (cur.at - prev.at).total_seconds
        return measuring(name, rule) unless dt > 0
        up = rule.test == "upload"
        delta = if rule.unit == :bytes_rate
                  up ? cur.tx_bytes - prev.tx_bytes : cur.rx_bytes - prev.rx_bytes
                else
                  up ? cur.tx_packets - prev.tx_packets : cur.rx_packets - prev.rx_packets
                end
        rate = delta / dt
        shown = rule.unit == :bytes_rate ? "#{Jane.format_size(rate)}/s" : "#{Jane.trim_float(rate.round(1))} packets/s"
        failed = Jane.compare(rate, rule.op, rule.value)
        Monitor::Check.new(name, failed ? :alert : :ok, shown, "#{Jane.op_symbol(rule.op)} #{rule.format_value}",
          failed ? "#{rule.test.capitalize} rate #{shown} is #{Jane.op_symbol(rule.op)} #{rule.format_value}" : "#{rule.test.capitalize} rate #{shown}",
          policy: rule.policy)
      end

      private def saturation_check(name : String, iface_name : String, rule : InterfaceRule, prev : Sample?, cur : Sample) : Monitor::Check
        speed = read_speed(iface_name)
        unless speed
          return Monitor::Check.new(name, :ok, "n/a", rule.format_value, "#{iface_name} reports no link speed, saturation can't be computed", policy: rule.policy)
        end
        return measuring(name, rule) unless prev
        dt = (cur.at - prev.at).total_seconds
        return measuring(name, rule) unless dt > 0
        busiest = Math.max(cur.rx_bytes - prev.rx_bytes, cur.tx_bytes - prev.tx_bytes)
        percent = busiest * 8 / dt / (speed * 1_000_000.0) * 100
        shown = "#{"%.1f" % percent}% of #{speed} Mbit/s"
        failed = Jane.compare(percent, rule.op, rule.value)
        Monitor::Check.new(name, failed ? :alert : :ok, shown, "#{Jane.op_symbol(rule.op)} #{rule.format_value}",
          failed ? "#{iface_name} is #{shown} saturated, limit #{Jane.op_symbol(rule.op)} #{rule.format_value}" : "Saturation #{shown}",
          policy: rule.policy)
      end

      # Traffic within the last `window` seconds. Until Jane has been
      # watching that long, the total covers what it has seen so far.
      private def total_check(name : String, rule : InterfaceRule, history : Array(Sample), cur : Sample) : Monitor::Check
        window = rule.window.not_nil!.seconds
        base = history.reverse.find { |s| s.at <= cur.at - window } || history.first
        span = cur.at - base.at
        return measuring(name, rule) unless span > 0.seconds
        up = rule.test == "total_up"
        total = if rule.unit == :bytes
                  (up ? cur.tx_bytes - base.tx_bytes : cur.rx_bytes - base.rx_bytes).to_f64
                else
                  (up ? cur.tx_packets - base.tx_packets : cur.rx_packets - base.rx_packets).to_f64
                end
        shown = rule.unit == :bytes ? Jane.format_size(total) : "#{total.to_i64} packets"
        covered = span >= window ? "last #{Jane.format_duration(window.total_seconds)}" : "the last #{Jane.format_duration(span.total_seconds)} (window not full yet)"
        failed = Jane.compare(total, rule.op, rule.value)
        Monitor::Check.new(name, failed ? :alert : :ok, shown, "#{Jane.op_symbol(rule.op)} #{rule.format_value}",
          "#{shown} #{up ? "uploaded" : "downloaded"} in #{covered}#{failed ? ", limit #{Jane.op_symbol(rule.op)} #{rule.format_value}" : ""}",
          policy: rule.policy)
      end

      private def evaluate_capacity(key : String, name : String, iface_name : String, rule : InterfaceRule) : Monitor::Check
        speed = read_speed(iface_name)
        now = speed ? "#{speed} Mbit/s #{read_duplex(iface_name)}" : "unknown"
        prev = @@capacity[key]?
        @@capacity[key] = now
        changed = !prev.nil? && prev != now
        Monitor::Check.new(name, changed ? :alert : :ok, now, prev || "-",
          changed ? "Link capacity of #{iface_name} changed from #{prev} to #{now}" : "Link capacity unchanged (#{now})",
          policy: rule.policy)
      end

    end # Interface

    # ----------------------------------------------------------------
    # Network::Stats — per-interface counters for the metrics sent to HQ
    # ----------------------------------------------------------------
    # The agent sends the kernel's raw, ever-growing counters; HQ turns the
    # difference between two reports into per-second rates. Keeping the agent
    # stateless means a restart loses nothing, and a reboot (counters back to
    # zero) is easy for HQ to detect.
    module Stats
      extend self

      # Hosts with many containers have hundreds of veth/cali interfaces;
      # beyond this many, physical NICs are kept first.
      LIMIT = 64

      struct Iface
        include JSON::Serializable
        property name : String
        property operstate : String # "up", "down", "unknown", ...
        property mtu : Int32
        # Link speed in Mbit/s; absent for virtual links and links that are down.
        @[JSON::Field(emit_null: false)]
        property speed_mbps : Int32?
        property rx_bytes : Int64
        property tx_bytes : Int64
        property rx_packets : Int64
        property tx_packets : Int64
        property rx_multicast : Int64
        property rx_errors : Int64
        property tx_errors : Int64
        property rx_dropped : Int64
        property tx_dropped : Int64

        def initialize(@name, @operstate, @mtu, @speed_mbps, @rx_bytes, @tx_bytes, @rx_packets, @tx_packets,
                       @rx_multicast, @rx_errors, @tx_errors, @rx_dropped, @tx_dropped)
        end
      end

      # Every interface except loopback, read from /sys/class/net.
      def collect(root : String = "/sys/class/net") : Array(Iface)
        return [] of Iface unless Dir.exists?(root)
        names = Dir.children(root).reject { |n| n == "lo" }
        # Physical devices have a `device` link; list them first so the cap
        # drops virtual interfaces before real ones.
        names = names.sort_by { |n| {File.exists?(File.join(root, n, "device")) ? 0 : 1, n} }.first(LIMIT)
        names.compact_map { |n| read(root, n) }.sort_by(&.name)
      end

      private def read(root : String, name : String) : Iface?
        dir = File.join(root, name)
        stats = File.join(dir, "statistics")
        return nil unless Dir.exists?(stats)
        c = ->(f : String) { read_i64(File.join(stats, f)) || 0_i64 }
        speed = read_i64(File.join(dir, "speed")).try { |s| s > 0 ? s.to_i32 : nil }
        Iface.new(
          name: name,
          operstate: (File.read(File.join(dir, "operstate")).strip.downcase rescue "unknown"),
          mtu: (read_i64(File.join(dir, "mtu")) || 0_i64).to_i32,
          speed_mbps: speed,
          rx_bytes: c.call("rx_bytes"), tx_bytes: c.call("tx_bytes"),
          rx_packets: c.call("rx_packets"), tx_packets: c.call("tx_packets"),
          rx_multicast: c.call("multicast"),
          rx_errors: c.call("rx_errors"), tx_errors: c.call("tx_errors"),
          rx_dropped: c.call("rx_dropped"), tx_dropped: c.call("tx_dropped"),
        )
      rescue
        nil
      end

      # `speed` raises EINVAL on links that are down, hence the rescue.
      private def read_i64(path : String) : Int64?
        File.read(path).strip.to_i64?
      rescue
        nil
      end
    end # Stats

    # ----------------------------------------------------------------
    # Network::Connection — checks if a host/port is reachable
    # Covers both remote hosts and local service ports (e.g. postfix)
    # ----------------------------------------------------------------
    module Connection
      extend self

      record ProbeResult, ok : Bool, current : String, message : String

      MAX_BODY = 1024 * 1024

      # Opens a TCP connection. With `expect`, also reads the first line the
      # server sends and requires it to match (e.g. "^SSH-"); without it,
      # completing the handshake is enough (HTTP, databases, ...).
      # Returns {ok, message}.
      def port_check(address : String, port : Int32, timeout : Int32, expect : Regex? = nil) : Tuple(Bool, String)
        r = probe(PortProbe.new(address, port, expect), timeout)
        {r.ok, r.message}
      end

      # Runs a port test: TCP connect, optional TLS (with certificate expiry),
      # then an HTTP request or an `expect` banner check. Every configured
      # condition must hold.
      def probe(p : PortProbe, default_timeout : Int32) : ProbeResult
        p.udp ? udp_probe(p, default_timeout) : tcp_probe(p, default_timeout)
      end

      # ---------------------------------------------------------------- UDP

      # How long a UDP test with no protocol and no `expect` waits for a
      # reply. An ICMP "port unreachable" (closed port) comes back within
      # milliseconds, so there is no need to wait the whole timeout.
      UDP_QUIET_WAIT = 1.second

      # Sends one datagram and judges the answer:
      #   a valid reply                 → open
      #   ICMP port unreachable         → closed (the kernel reports it as "connection refused")
      #   no answer, with a protocol
      #   or `expect`                   → failed (those must reply)
      #   no answer, otherwise          → ok: UDP can't tell an open port from a filtered one
      def udp_probe(p : PortProbe, default_timeout : Int32) : ProbeResult
        timeout = Math.max(p.timeout || default_timeout, 1).seconds
        target = "#{p.address}:#{p.port}/udp"
        must_reply = !!(p.udp_protocol || p.expect)
        request, validate = udp_request(p)

        info = Socket::Addrinfo.udp(p.address, p.port, timeout: timeout).first
        socket = UDPSocket.new(info.family)
        begin
          socket.connect(info)
          socket.read_timeout = must_reply ? timeout : Math.min(timeout, UDP_QUIET_WAIT)
          socket.write_timeout = timeout
          socket.send(request)
          buffer = Bytes.new(2048)
          size = socket.read(buffer)
          reply = buffer[0, size]
          if error = validate.call(reply)
            return ProbeResult.new(false, "bad reply", "#{target} #{error}")
          end
          if pattern = p.expect
            text = String.new(reply).scrub
            unless pattern.matches?(text.lines.first? || "")
              return ProbeResult.new(false, "unexpected", "#{target} answered #{text[0, 80].inspect}, expected #{pattern.source.inspect}")
            end
          end
          ProbeResult.new(true, "reply", "UDP port #{p.port} answered (#{size} bytes)")
        rescue ex : IO::TimeoutError
          if must_reply
            ProbeResult.new(false, "timeout", "#{target} did not answer within #{timeout.total_seconds.to_i} seconds")
          else
            ProbeResult.new(true, "no refusal", "UDP port #{p.port} sent no ICMP port-unreachable (open or filtered)")
          end
        rescue IO::Error
          ProbeResult.new(false, "closed", "#{target} refused the datagram (ICMP port unreachable)")
        ensure
          socket.try &.close rescue nil
        end
      rescue ex : Socket::Error
        ProbeResult.new(false, "error", "Cannot reach #{p.address}:#{p.port}/udp — #{ex.message}")
      end

      # The datagram to send and a check of the reply (nil = fine, else why not).
      private def udp_request(p : PortProbe) : Tuple(Bytes, Proc(Bytes, String?))
        accept = ->(_r : Bytes) { nil.as(String?) }
        case p.udp_protocol
        when "ntp"
          packet = Bytes.new(48)
          packet[0] = 0x1b_u8 # LI 0, version 3, mode 3 (client)
          {packet, ->(r : Bytes) {
            if r.size < 48
              "sent a #{r.size} byte reply, an NTP packet has 48"
            elsif (r[0] & 0x07) != 4 && (r[0] & 0x07) != 5
              "sent an NTP packet that is not a server reply"
            elsif r[1] == 0
              "NTP server has no usable time (stratum 0)"
            end
          }}
        when "dns"
          id = Random.rand(UInt16)
          q = IO::Memory.new
          q.write_bytes(id, IO::ByteFormat::BigEndian)
          q.write_bytes(0x0100_u16, IO::ByteFormat::BigEndian) # recursion desired
          q.write_bytes(1_u16, IO::ByteFormat::BigEndian)       # one question
          3.times { q.write_bytes(0_u16, IO::ByteFormat::BigEndian) }
          q.write_byte(0_u8)                                   # the root name "."
          q.write_bytes(2_u16, IO::ByteFormat::BigEndian)       # type NS
          q.write_bytes(1_u16, IO::ByteFormat::BigEndian)       # class IN
          {q.to_slice, ->(r : Bytes) {
            if r.size < 12
              "sent a #{r.size} byte reply, a DNS header has 12"
            elsif ((r[0].to_u16 << 8) | r[1]) != id
              "answered a different DNS query id"
            elsif (r[2] & 0x80) == 0
              "sent a DNS query, not a response"
            end
          }}
        else
          {(p.send || "").to_slice, accept}
        end
      end

      private def tcp_probe(p : PortProbe, default_timeout : Int32) : ProbeResult
        timeout = Math.max(p.timeout || default_timeout, 1).seconds
        target = "#{p.address}:#{p.port}"
        tcp = TCPSocket.new(p.address, p.port, dns_timeout: timeout, connect_timeout: timeout)
        tcp.read_timeout = timeout
        tcp.write_timeout = timeout
        io = tcp.as(IO)
        cert_note = nil

        if p.ssl
          tls = tls_connect(tcp, p)
          io = tls
          if op = p.cert_op
            cert = tls.peer_certificate
            return ProbeResult.new(false, "no certificate", "#{target} sent no certificate") unless cert
            days = TLSInfo.days_left(cert)
            expires = (Time.utc + days.days).to_s("%Y-%m-%d")
            cert_note = "cert #{days.floor.to_i}d"
            unless Jane.compare(days, op, p.cert_days)
              return ProbeResult.new(false, cert_note,
                "Certificate of #{target} (#{TLSInfo.subject(cert)}) expires in #{days.floor.to_i} days (#{expires}), " \
                "required: valid #{Jane.op_symbol(op)} #{Jane.trim_float(p.cert_days)} days")
            end
          end
        end

        if p.http
          ok, current, message = http_request(io, p)
          current = "#{current}, #{cert_note}" if cert_note
          return ProbeResult.new(ok, current, ok ? "#{p.protocol_name.upcase} #{target}#{p.request}: #{message}" : message)
        end

        if pattern = p.expect
          line = (io.gets || "").strip
          unless pattern.matches?(line)
            return ProbeResult.new(false, "unexpected", "#{target} answered #{line[0, 80].inspect}, expected #{pattern.source.inspect}")
          end
        end
        ProbeResult.new(true, cert_note ? "open, #{cert_note}" : "open", "Port #{p.port} is reachable")
      rescue ex : OpenSSL::SSL::Error
        ProbeResult.new(false, "tls error", "TLS handshake with #{p.address}:#{p.port} failed — #{ex.message}")
      rescue ex : IO::TimeoutError
        ProbeResult.new(false, "timeout", "#{p.address}:#{p.port} timed out — #{ex.message}")
      rescue ex
        ProbeResult.new(false, "closed", "Cannot connect to #{p.address}:#{p.port} — #{ex.message}")
      ensure
        io.try &.close rescue nil
        tcp.try &.close rescue nil
      end

      private def tls_connect(tcp : TCPSocket, p : PortProbe) : OpenSSL::SSL::Socket::Client
        ctx = OpenSSL::SSL::Context::Client.new
        ctx.verify_mode = p.verify ? OpenSSL::SSL::VerifyMode::PEER : OpenSSL::SSL::VerifyMode::NONE
        name = p.host_header || p.address
        # SNI and hostname verification need a name, not an IP address.
        hostname = Socket::IPAddress.valid?(name) ? nil : name
        OpenSSL::SSL::Socket::Client.new(tcp, ctx, sync_close: false, hostname: hostname)
      end

      # Returns {ok, current, message}.
      private def http_request(io : IO, p : PortProbe) : Tuple(Bool, String, String)
        headers = HTTP::Headers{
          "Host"       => p.host_header || (p.port.in?(80, 443) ? p.address : "#{p.address}:#{p.port}"),
          "User-Agent" => "Jane/#{Jane::VERSION}",
          "Accept"     => "*/*",
          "Connection" => "close",
        }
        HTTP::Request.new("GET", p.request, headers).to_io(io)
        io.flush

        result = HTTP::Client::Response.from_io(io, ignore_body: false) do |resp|
          code = resp.status_code
          current = "#{code} #{resp.status_message}".strip
          status_ok = if op = p.status_op
                        Jane.compare(code.to_f64, op, p.status.to_f64)
                      else
                        code < 400
                      end
          unless status_ok
            required = p.status_op ? "#{Jane.op_symbol(p.status_op.not_nil!)} #{p.status}" : "< 400"
            return {false, current, "#{p.protocol_name.upcase} #{p.address}:#{p.port}#{p.request} returned #{current}, required status #{required}"}
          end

          if pattern = p.content
            body = read_capped(resp.body_io)
            matched = pattern.matches?(body)
            want_match = !p.content_op.try(&.ne?)
            if matched != want_match
              return {false, current, "#{p.protocol_name.upcase} #{p.address}:#{p.port}#{p.request} content #{want_match ? "does not match" : "matches"} #{pattern.source.inspect}"}
            end
          end
          {true, current, current}
        end
        result || {false, "no response", "#{p.address}:#{p.port} closed the connection without an HTTP response"}
      end

      private def read_capped(io : IO) : String
        buf = IO::Memory.new
        IO.copy(io, buf, MAX_BODY)
        String.new(buf.to_slice)
      rescue IO::Error
        String.new(buf.not_nil!.to_slice)
      end

      def check_connection(name : String, conn_check : ConnectionCheck, cycle : Int32) : Array(Monitor::Check)
        if ping = conn_check.ping
          r = Ping.run(ping, cycle)
          return [Monitor::Check.new("Network Connection #{name}", r.ok ? :ok : :alert, r.current, "ping reply", r.message,
            description: conn_check.name)]
        end
        p = conn_check.probe || PortProbe.new(conn_check.address, conn_check.port, conn_check.expect)
        r = probe(p, cycle)
        [Monitor::Check.new(
          "Network Connection #{name}",
          r.ok ? :ok : :alert,
          r.current,
          p.http ? "#{p.protocol_name} ok" : (p.udp ? "udp #{p.udp_protocol || p.expect ? "reply" : "not refused"}" : "open"),
          r.message,
          description: conn_check.name
        )]
      end # check_connection

    end # Connection

    # ----------------------------------------------------------------
    # Network::Ping — ICMP echo, by way of the system `ping`
    # ----------------------------------------------------------------
    # Raw ICMP sockets need root or CAP_NET_RAW; `ping` already has what it
    # needs (setuid, file capabilities or net.ipv4.ping_group_range), so Jane
    # runs it rather than asking for privileges of its own.
    module Ping
      extend self

      DEFAULT_TIMEOUT_MAX = 5

      record Result, ok : Bool, current : String, message : String
      record Stats, sent : Int32, received : Int32, avg_ms : Float64?

      # The `ping` arguments for a probe; `cycle` only sets the default timeout.
      def arguments(p : PingProbe, cycle : Int32) : Array(String)
        timeout = timeout_for(p, cycle)
        # -c: packets to send, -W: how long to wait for the last reply
        args = ["-n", "-c", p.count.to_s, "-W", timeout.to_s]
        args.concat(["-I", p.interface.not_nil!]) if p.interface
        args << "-#{p.family}" if p.family
        args.concat(["-s", p.size.to_s]) if p.size
        args << p.address
        args
      end

      def timeout_for(p : PingProbe, cycle : Int32) : Int32
        p.timeout || Math.min(Math.max(cycle - 1, 1), DEFAULT_TIMEOUT_MAX)
      end

      def run(p : PingProbe, cycle : Int32) : Result
        ping = Process.find_executable("ping")
        return Result.new(false, "no ping", "the 'ping' command is not installed") unless ping

        buf = IO::Memory.new
        status = Process.run(ping, arguments(p, cycle), input: Process::Redirect::Close, output: buf, error: buf)
        text = buf.to_s
        stats = parse(text)
        if stats && stats.received > 0
          avg = stats.avg_ms.try { |ms| ", avg #{"%.2f" % ms} ms" } || ""
          current = "#{stats.received}/#{stats.sent} replies#{avg}"
          Result.new(true, current, "#{p.address} answered #{stats.received} of #{stats.sent} pings#{avg}")
        elsif stats
          Result.new(false, "no reply", "#{p.address} did not answer #{stats.sent} pings within #{timeout_for(p, cycle)} seconds")
        else
          # ping itself failed: unknown host, no permission, bad option, ...
          why = text.lines.map(&.strip).reject(&.empty?).first? || "ping exited with status #{status.exit_code}"
          Result.new(false, "error", "ping #{p.address} failed: #{why}")
        end
      rescue ex
        Result.new(false, "error", "ping #{p.address} failed: #{ex.message}")
      end

      # "3 packets transmitted, 2 received, 33% packet loss" and
      # "rtt min/avg/max/mdev = 0.040/0.052/0.063/0.009 ms" (iputils, busybox).
      def parse(text : String) : Stats?
        m = text.match(/(\d+) packets transmitted, (\d+) (?:packets )?received/) || return nil
        avg = text.match(/=\s*[\d.]+\/([\d.]+)\/[\d.]+/).try(&.[1].to_f?)
        Stats.new(m[1].to_i, m[2].to_i, avg)
      end
    end # Ping

    # ----------------------------------------------------------------
    # Network::Bandwidth — checks if bandwidth usage exceeds threshold
    # ----------------------------------------------------------------
    module Bandwidth
      extend self

      def check_bandwidth(name : String, bw_check : BandwidthCheck, cycle : Int32) : Array(Monitor::Check)
        results = [] of Monitor::Check
        address = bw_check.address
        port = bw_check.port
        duration = cycle - 1
        duration = 1 if duration < 1

        begin
          unless Process.find_executable("iperf3")
            results << Monitor::Check.new(
              "Bandwidth #{name}",
              :alert,
              "error",
              "",
              "iperf3 is not installed on this system",
              description: bw_check.name
            )
            return results
          end

          output = IO::Memory.new
          error = IO::Memory.new
          connect_timeout_ms = (duration * 1000).to_s
          status = Process.run("iperf3",
            ["-c", address, "-p", port.to_s, "-t", duration.to_s, "--connect-timeout", connect_timeout_ms, "-J"],
            output: output, error: error)

          unless status.success?
            err_msg = error.to_s.strip
            # Parse JSON error if available
            if output.to_s.strip.starts_with?("{")
              begin
                err_json = JSON.parse(output.to_s)
                if err = err_json["error"]?
                  err_msg = err.as_s
                end
              rescue
              end
            end
            results << Monitor::Check.new(
              "Bandwidth #{name}",
              :alert,
              "error",
              "",
              "iperf3 to #{address}:#{port} failed: #{err_msg}",
              description: bw_check.name
            )
            return results
          end

          json = JSON.parse(output.to_s)
          bits_per_second = json["end"]["sum_sent"]["bits_per_second"].as_f
          mbps = bits_per_second / 1_000_000.0

          current = "%.2f Mbps" % mbps

          if limit = bw_check.limit
            status_sym = mbps < limit ? :alert : :ok
            msg = status_sym == :alert ? "Bandwidth below limit" : "Bandwidth OK"
            results << Monitor::Check.new(
              "Bandwidth #{name}",
              status_sym,
              current,
              "%.2f Mbps" % limit,
              msg,
              description: bw_check.name
            )
          else
            results << Monitor::Check.new(
              "Bandwidth #{name}",
              :ok,
              current,
              "",
              "Bandwidth measured (no limit set)",
              description: bw_check.name
            )
          end
        rescue ex
          results << Monitor::Check.new(
            "Bandwidth #{name}",
            :alert,
            "error",
            "",
            "Bandwidth check failed: #{ex.message}",
            description: bw_check.name
          )
        end

        results
      end # check_bandwidth
    end # Bandwidth

  end # Network
end # Jane
