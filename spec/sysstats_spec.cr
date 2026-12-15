require "file_utils"
require "./spec_helper"

describe Jane::SysStats do
  it "parses /proc/stat, vmstat and file-nr" do
    r = Jane::SysStats::Result.new
    Jane::SysStats.parse_stat("cpu  1 2 3\nintr 5000 1 2\nctxt 777\n", r)
    Jane::SysStats.parse_vmstat("pgpgin 10\npswpout 3\noom_kill 2\nnr_free_pages 9\n", r)
    Jane::SysStats.parse_file_nr("1200\t200\t9223372036854775807\n", r)
    r.counters["cpu.interrupts"].should eq 5000
    r.counters["cpu.context_switches"].should eq 777
    r.counters["vm.pgpgin"].should eq 10
    r.counters["vm.oom_kill"].should eq 2
    r.counters.has_key?("vm.nr_free_pages").should be_false
    r.gauges["fd.open"].should eq 1000.0
    r.gauges.has_key?("fd.max").should be_false # unlimited
  end

  it "parses snmp and netstat tables by field name" do
    r = Jane::SysStats::Result.new
    Jane::SysStats.parse_snmp(<<-T, r)
      Tcp: RtoAlgorithm ActiveOpens AttemptFails CurrEstab InSegs RetransSegs
      Tcp: 1 7 3 44 900 12
      Udp: InDatagrams NoPorts InErrors
      Udp: 5 6 7
      Icmp: InMsgs InErrors
      Icmp: 8 9
      T
    Jane::SysStats.parse_tcpext(<<-T, r)
      TcpExt: SyncookiesSent TCPOFOQueue ListenDrops
      TcpExt: 0 21 4
      IpExt: InNoRoutes
      IpExt: 1
      T
    r.counters["tcp.active_opens"].should eq 7
    r.counters["tcp.attempt_fails"].should eq 3
    r.counters["tcp.retrans_segs"].should eq 12
    r.gauges["tcp.curr_estab"].should eq 44.0
    r.counters["udp.no_ports"].should eq 6
    r.counters["icmp.in_errors"].should eq 9
    r.counters["tcp.ofo_queue"].should eq 21
    r.counters["tcp.listen_drops"].should eq 4
  end

  it "reads only physical disks from diskstats, in bytes" do
    r = Jane::SysStats::Result.new
    text = "   8  0 sda 100 0 2000 50 200 0 4000 60 0 70 0\n   8  1 sda1 1 0 1 1 1 0 1 1 0 1 0\n 253 0 dm-0 5 0 5 5 5 0 5 5 0 5 0\n"
    Jane::SysStats.parse_diskstats(text, Set{"sda"}, r)
    r.counters["disk.sda.reads"].should eq 100
    r.counters["disk.sda.read_bytes"].should eq 2000 * 512
    r.counters["disk.sda.write_bytes"].should eq 4000 * 512
    r.counters["disk.sda.io_ms"].should eq 70
    r.counters.keys.none?(&.includes?("sda1")).should be_true
    r.counters.keys.none?(&.includes?("dm-0")).should be_true
  end

  it "reads hwmon temperatures and ignores bad sensors" do
    root = File.tempname("jane-sys")
    Dir.mkdir_p(File.join(root, "class/hwmon/hwmon0"))
    Dir.mkdir_p(File.join(root, "class/hwmon/hwmon1"))
    File.write(File.join(root, "class/hwmon/hwmon0/name"), "coretemp\n")
    File.write(File.join(root, "class/hwmon/hwmon0/temp1_input"), "45500\n")
    File.write(File.join(root, "class/hwmon/hwmon0/temp1_label"), "Package id 0\n")
    File.write(File.join(root, "class/hwmon/hwmon1/name"), "bogus\n")
    File.write(File.join(root, "class/hwmon/hwmon1/temp1_input"), "-274000\n")
    r = Jane::SysStats::Result.new
    Jane::SysStats.collect_temps(root, r)
    r.gauges["temp.coretemp.Package id 0"].should eq 45.5
    r.gauges.size.should eq 1
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "parses chronyc tracking in microseconds" do
    Jane::SysStats.parse_chrony("45C5B1EA,x,3,1797368659.07,0.000186151,-0.000294927,0.0004,-44.4,0.002,0.06,0.04,0.001,258.2,Normal\n").should eq({-294.927, 3.0})
    Jane::SysStats.parse_chrony("garbage").should be_nil
  end

  it "collects from the real /proc without raising" do
    r = Jane::SysStats.collect
    r.counters.has_key?("cpu.context_switches").should be_true
    r.counters.has_key?("tcp.in_segs").should be_true
    r.to_json.should contain("counters")
  end
end
