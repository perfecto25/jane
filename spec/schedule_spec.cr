require "./spec_helper"

DAYS = %w(mon tue wed thu fri sat sun)

private def day_name(time : Time) : String
  DAYS[Jane::ScheduleWindow.weekday(time)]
end

private def config_for(schedule : String?) : Jane::Config
  src = String.build do |io|
    io << "check filesystem root with path /\n    if space usage > 99.9 % then alert\n    tag t\n"
    io << "    schedule #{schedule}\n" if schedule
  end
  parser = Jane::Conf::Parser.parse_string(src, "test.conf")
  Jane::Conf::Builder.new(parser.document, parser.warnings).build
end

describe "checks outside their schedule" do
  tomorrow = day_name(Time.local + 1.day)
  today = day_name(Time.local)

  it "run normally while a window is open" do
    sch = Jane::Scheduler.new
    sch.tick
    results = Jane::Monitor.perform_checks(config_for("#{today} 00:00-24:00"), sch)
    results.map(&.name).should eq ["Filesystem root"]
    results.none?(&.unmonitored?).should be_true
  end

  it "are reported as unmonitored, not dropped, and never run" do
    sch = Jane::Scheduler.new
    sch.tick
    results = Jane::Monitor.perform_checks(config_for("#{tomorrow} 00:00-24:00"), sch)
    results.size.should eq 1
    c = results.first
    {c.name, c.status, c.current, c.tags}.should eq({"Filesystem root", "unmonitored", "-", ["t"]})
    c.alert?.should be_false
    c.message.should contain "outside schedule (#{tomorrow} 00:00-24:00)"
    c.message.should contain "next run"
    sch.last("filesystem:root").should be_nil # not run
  end

  it "keep the names of their last results" do
    sch = Jane::Scheduler.new
    sch.tick
    Jane::Monitor.perform_checks(config_for(nil), sch).map(&.name).should eq ["Filesystem root"]
    sch.tick
    idle = Jane::Monitor.perform_checks(config_for("#{tomorrow} 00:00-24:00"), sch)
    idle.map { |c| {c.name, c.status} }.should eq [{"Filesystem root", "unmonitored"}]
  end

  it "run in jane -s (no scheduler) whatever the schedule" do
    results = Jane::Monitor.perform_checks(config_for("#{tomorrow} 00:00-24:00"))
    results.map(&.status).should_not contain "unmonitored"
  end

  it "report the next opening" do
    s = config_for("mon 08:00-09:00\n    schedule wed 10:00-11:00").check.filesystems["root"].schedule
    now = Time.local(2026, 11, 17, 12, 0) # Tuesday
    s.next_start(now).should eq Time.local(2026, 11, 18, 10, 0)
    s.next_start(Time.local(2026, 11, 18, 10, 30)).should be_nil # open now
    s.next_start(Time.local(2026, 11, 18, 11, 0)).should eq Time.local(2026, 11, 23, 8, 0)
  end
end
