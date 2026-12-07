require "./spec_helper"
require "file_utils"

describe Jane::Network::Stats do
  it "reads interface counters from sysfs, skipping loopback" do
    root = File.tempname("jane-net")
    {"lo", "eth0", "veth1"}.each do |n|
      Dir.mkdir_p(File.join(root, n, "statistics"))
      File.write(File.join(root, n, "operstate"), n == "veth1" ? "down\n" : "up\n")
      File.write(File.join(root, n, "mtu"), "1500\n")
      File.write(File.join(root, n, "speed"), n == "eth0" ? "1000\n" : "-1\n")
      %w(rx_bytes tx_bytes rx_packets tx_packets multicast rx_errors tx_errors rx_dropped tx_dropped).each_with_index do |c, i|
        File.write(File.join(root, n, "statistics", c), "#{i + 1}\n")
      end
    end
    Dir.mkdir_p(File.join(root, "eth0", "device"))

    ifaces = Jane::Network::Stats.collect(root)
    ifaces.map(&.name).should eq ["eth0", "veth1"]
    eth0 = ifaces[0]
    eth0.speed_mbps.should eq 1000
    eth0.rx_multicast.should eq 5
    eth0.tx_dropped.should eq 9
    ifaces[1].speed_mbps.should be_nil
    ifaces[1].operstate.should eq "down"
    ifaces[1].to_json.should_not contain("speed_mbps")
  ensure
    FileUtils.rm_rf(root) if root
  end
end
