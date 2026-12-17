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

private def at(h : Int32, m : Int32, s : Int32 = 0, day : Int32 = 14) : Time
  Time.local(2026, 12, day, h, m, s) # 2026-12-14 is a Monday
end

describe Jane::CronSpec do
  it "parses fields, ranges, steps, lists and names" do
    c = Jane::CronSpec.new("*/15 9-17 * * 1-5")
    c.minutes.to_a.should eq [0, 15, 30, 45]
    c.hours.to_a.should eq (9..17).to_a
    c.dows.to_a.should eq [1, 2, 3, 4, 5]
    Jane::CronSpec.new("0,30 8 1,15 jan-mar mon,fri").months.to_a.should eq [1, 2, 3]
    Jane::CronSpec.new("10-30/10 * * * 7").dows.to_a.should eq [0]
    Jane::CronSpec.new("5/20 * * * *").minutes.to_a.should eq [5, 25, 45]
  end

  it "rejects malformed expressions" do
    ["* * * *", "61 * * * *", "* 24 * * *", "*/0 * * * *", "x * * * *", "30-10 * * * *", "* * 0 * *", "*/ * * * *"].each do |bad|
      expect_raises(Jane::ScheduleError) { Jane::CronSpec.new(bad) }
    end
  end

  it "covers month, day and hour; the minute says when to run" do
    c = Jane::CronSpec.new("*/15 9-17 * * 1-5")
    c.covers?(at(9, 7)).should be_true
    c.covers?(at(17, 59)).should be_true
    c.covers?(at(8, 59)).should be_false
    c.covers?(at(18, 0)).should be_false
    c.covers?(at(10, 0, day: 19)).should be_false # Saturday
    c.minute?(at(9, 15)).should be_true
    c.minute?(at(9, 16)).should be_false
  end

  it "matches day-of-month OR day-of-week when both are restricted" do
    c = Jane::CronSpec.new("0 12 15 * mon")
    c.covers?(at(12, 0, day: 15)).should be_true # Tuesday the 15th
    c.covers?(at(12, 0, day: 14)).should be_true # Monday the 14th
    c.covers?(at(12, 0, day: 16)).should be_false
  end

  it "finds when the window next opens" do
    c = Jane::CronSpec.new("0 9-17 * * 1-5")
    c.next_window_start(at(18, 30)).should eq at(9, 0, day: 15)
    c.next_window_start(at(10, 30, day: 19)).should eq at(9, 0, day: 21)
  end
end

describe "cron schedules" do
  window = ->(spec : String) { Jane::Schedule.new([Jane::ScheduleWindow.cron(Jane::CronSpec.new(spec))]) }

  it "are due on matching minutes, once, whatever the cycle length" do
    sch = window.call("*/15 9-17 * * 1-5")
    sch.due?(nil, at(9, 3)).should be_true            # never ran
    sch.due?(at(9, 0, 2), at(9, 0, 32)).should be_false # same minute
    sch.due?(at(9, 0, 2), at(9, 14, 59)).should be_false
    sch.due?(at(9, 0, 2), at(9, 15, 1)).should be_true
    sch.due?(at(9, 14, 59), at(9, 15, 1)).should be_true # 2 s apart, new minute
    sch.due?(at(9, 0, 2), at(9, 31, 0)).should be_true   # a 31 minute cycle still catches up
  end

  it "run every cycle when the minute field is *" do
    sch = window.call("* 9-17 * * *")
    sch.due?(at(9, 0, 2), at(9, 0, 7)).should be_false # same minute, minute is '*': once a minute
    sch.due?(at(9, 0, 2), at(9, 1, 0)).should be_true
  end

  it "mix with plain windows: a plain window runs every cycle" do
    sch = Jane::Schedule.new([
      Jane::ScheduleWindow.cron(Jane::CronSpec.new("*/15 9-11 * * *")),
      Jane::ScheduleWindow.new([0], 12 * 60, 13 * 60, "mon 12:00-13:00"),
    ])
    sch.due?(at(12, 0, 2), at(12, 0, 7)).should be_true
    sch.due?(at(10, 0, 2), at(10, 0, 7)).should be_false
  end

  it "make the Scheduler return cached results between matching minutes" do
    sch = window.call("*/15 * * * *")
    scheduler = Jane::Scheduler.new
    runs = 0
    [at(9, 0, 1), at(9, 0, 31), at(9, 7), at(9, 15, 2), at(9, 15, 32), at(9, 30)].each do |t|
      scheduler.tick
      scheduler.run("program:x", 1, sch, t) { runs += 1; [Jane::Monitor::Check.new("Program x", :ok, "-", "-", "")] }
    end
    runs.should eq 3 # 09:00 (first), 09:15, 09:30
  end

  it "are parsed from a quoted schedule and reported unmonitored outside the window" do
    parser = Jane::Conf::Parser.parse_string(%(check process sshd matching "/usr/bin/sshd"\n  schedule "*/15 9-17 * * 1-5"\n), "t.conf")
    w = parser.document.services.first.schedules.first
    w.cron.should_not be_nil
    w.text.should eq %(cron "*/15 9-17 * * 1-5")
    expect_raises(Jane::Conf::ParseError, /needs 5 fields/) do
      Jane::Conf::Parser.parse_string(%(check process s matching "s"\n  schedule "* * *"\n), "t.conf")
    end
  end
end
