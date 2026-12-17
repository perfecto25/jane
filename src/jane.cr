require "option_parser"
require "./version"
require "./config"
require "./info"
require "./monitor"
require "./daemon"
require "./logger"
require "./state"
require "./lint"
require "./alert"
require "./utils/generate"

module Jane
  class CLI
    def self.run
      mode = :info
      config_path = DEFAULT_CONFIG
      lint_path = ""
      # `--fix` is a modifier for -l; pull it out first so `jane -l --fix FILE` works
      fix = !ARGV.delete("--fix").nil?

      # Check for positional subcommands before option parsing
      if ARGV[0]? == "unmonitor" || ARGV[0]? == "monitor"
        subcommand = ARGV[0]
        # Tag list is optional; if omitted (or next arg is a flag), apply to all tags
        tag = ARGV[1]?
        tag = nil if tag && tag.starts_with?("-")

        # Allow -c flag after subcommand args
        config_path_idx = ARGV.index("-c") || ARGV.index("--config")
        if config_path_idx && config_path_idx + 1 < ARGV.size
          config_path = ARGV[config_path_idx + 1]
        end

        config = Config.from_file(config_path)

        case subcommand
        when "unmonitor"
          handle_unmonitor(config, config_path, tag)
        when "monitor"
          handle_monitor(config, config_path, tag)
        end
        return
      end

      OptionParser.parse do |parser|
        parser.banner = "Usage: jane [options]"

        parser.on("-i", "--info", "Show system information") { mode = :info }
        parser.on("-s", "--status", "Show system status vs config") { mode = :status }
        parser.on("-d", "--daemon", "Run as daemon") { mode = :daemon }
        parser.on("-g", "--generate", "Print a starter control file") { mode = :generate }
        parser.on("-t", "--test", "Check the config file syntax") { mode = :test }
        parser.on("-l FILE", "--lint=FILE", "Lint a control file's syntax and style") { |f| mode = :lint; lint_path = f }
        parser.on("-c FILE", "--config=FILE", "Control file path (default: #{DEFAULT_CONFIG})") { |f| config_path = f }
        parser.on("-h", "--help", "Show help") { mode = :help }
        parser.on("-v", "--version", "Show version") do
          puts "Jane Agent v#{VERSION}"
          exit 0
        end
      end

      case mode
      when :info
        Info.display
      when :status
        config = Config.from_file(config_path)
        Monitor.display_status(config, config_path)
      when :daemon
        config = Config.from_file(config_path)
        Daemon.run(config, config_path)
      when :generate
        Generate.make_config
      when :lint
        exit Lint.run(lint_path, fix)
      when :test
        exit test_config(config_path)
      when :help
        puts "Usage: jane [options]"
        puts "  -i, --info              Show system information"
        puts "  -s, --status            Show system status vs config"
        puts "  -d, --daemon            Run as daemon"
        puts "  -g, --generate          Print a starter control file"
        puts "  -t, --test              Check the control file syntax"
        puts "  -l, --lint FILE         Lint a control file's syntax and style"
        puts "      --fix               With -l, rewrite the file to fix style issues"
        puts "  -c, --config FILE       Control file path (default: #{DEFAULT_CONFIG})"
        puts "  -h, --help              Show help"
        puts "  -v, --version           Show version"
        puts ""
        puts "Subcommands:"
        puts "  unmonitor <tag|service> Unmonitor the checks with the given tag (group), or a service"
        puts "                          and the services depending on it"
        puts "  monitor <tag|service>   Re-monitor a tag, or a service and the services it depends on"
      end
    end

    # jane -t: like `monit -t`. Prints warnings, reports OK or the error, and
    # returns the exit code.
    def self.test_config(config_path : String) : Int32
      config, warnings = Config.load(config_path)
      warnings.each { |w| STDERR.puts "⚠  Warning: #{w}".colorize(:yellow) }
      checks = config.check
      count = (checks.cpu ? 1 : 0) + (checks.memory ? 1 : 0) + checks.filesystems.size +
              checks.network_interfaces.size + checks.network_connections.size +
              checks.network_bandwidths.size + checks.processes.size + checks.files.size +
              checks.programs.size
      puts "Control file syntax OK (#{config_path}: #{count} check(s), #{warnings.size} warning(s))"
      0
    rescue ex
      STDERR.puts "Error: #{ex.message}".colorize(:red)
      1
    end

    def self.parse_tag_arg(tag_arg : String) : Array(String)
      tag_arg.split(",").map(&.strip).reject(&.empty?)
    end

    def self.handle_unmonitor(config : Config, config_path : String, tag_arg : String?)
      input_tags = tag_arg ? parse_tag_arg(tag_arg) : all_tags(config)
      if input_tags.empty?
        puts "No tags found in config"
        return
      end
      unmonitored = State.unmonitored_tags(config_path)
      all_matching = [] of String
      added_tags = [] of String

      input_tags.each do |tag|
        # A service name unmonitors that service and the ones depending on it.
        if config.depends.has_key?(tag)
          names = config.with_dependents(tag)
          added = State.unmonitor_services(config_path, names)
          puts added.empty? ? "Service '#{tag}' is already unmonitored" : "Unmonitored: #{added.join(", ")}"
          puts "To monitor again, run: jane monitor #{tag}"
        end
        matching = find_checks_with_tag(config, tag)
        if matching.empty?
          puts "No checks found with tag '#{tag}'" unless config.depends.has_key?(tag)
          next
        end
        all_matching.concat(matching)
        unless unmonitored.includes?(tag)
          unmonitored << tag
          added_tags << tag
        end
      end

      return if all_matching.empty?

      State.save(config_path, unmonitored) unless added_tags.empty?

      puts "These services will be unmonitored:"
      all_matching.uniq.each { |name| puts "  - #{name}" }
      if tag_arg
        puts "\nTo monitor them again, run: jane monitor #{input_tags.join(",")}"
      else
        puts "\nTo monitor them again, run: jane monitor"
      end
    end

    def self.handle_monitor(config : Config, config_path : String, tag_arg : String?)
      unmonitored = State.unmonitored_tags(config_path)
      # With no tag given, re-monitor everything currently unmonitored
      input_tags = tag_arg ? parse_tag_arg(tag_arg) : unmonitored.dup
      resumed = [] of String
      if tag_arg.nil?
        resumed = State.monitor_services(config_path, State.unmonitored_services(config_path))
        puts "Monitored again: #{resumed.join(", ")}" unless resumed.empty?
      end
      if input_tags.empty?
        puts "All checks are already monitored" if resumed.empty? && (tag_arg.nil? || !config.depends.has_key?(tag_arg))
        return
      end
      all_matching = [] of String
      removed_any = false

      input_tags.each do |tag|
        # A service name resumes that service and the ones it depends on.
        if config.depends.has_key?(tag)
          removed = State.monitor_services(config_path, config.with_dependencies(tag))
          puts removed.empty? ? "Service '#{tag}' is already monitored" : "Monitored again: #{removed.join(", ")}"
          next unless unmonitored.includes?(tag)
        end
        unless unmonitored.includes?(tag)
          puts "Tag '#{tag}' is already monitored"
          next
        end
        all_matching.concat(find_checks_with_tag(config, tag))
        unmonitored.delete(tag)
        removed_any = true
      end

      if removed_any
        State.save(config_path, unmonitored)
        puts "These services are now monitored:"
        all_matching.uniq.each { |name| puts "  - #{name}" }
      end
    end

    def self.all_tags(config : Config) : Array(String)
      tags = [] of String
      checks = config.check
      checks.cpu.try { |c| tags.concat(c.tags) }
      checks.memory.try { |m| tags.concat(m.tags) }
      checks.filesystems.each_value { |c| tags.concat(c.tags) }
      checks.network_interfaces.each_value { |c| tags.concat(c.tags) }
      checks.network_connections.each_value { |c| tags.concat(c.tags) }
      checks.network_bandwidths.each_value { |c| tags.concat(c.tags) }
      checks.processes.each_value { |c| tags.concat(c.tags) }
      checks.files.each_value { |c| tags.concat(c.tags) }
      checks.programs.each_value { |c| tags.concat(c.tags) }
      tags.uniq
    end

    def self.find_checks_with_tag(config : Config, tag : String) : Array(String)
      names = [] of String
      checks = config.check

      if cpu = checks.cpu
        names << "CPU" if cpu.tags.includes?(tag)
      end
      if mem = checks.memory
        names << "Memory" if mem.tags.includes?(tag)
      end
      checks.filesystems.each do |name, fs|
        names << "Filesystem #{name}" if fs.tags.includes?(tag)
      end
      checks.network_interfaces.each do |name, iface|
        names << "Network Interface #{name}" if iface.tags.includes?(tag)
      end
      checks.network_connections.each do |name, conn|
        names << "Network Connection #{name}" if conn.tags.includes?(tag)
      end
      checks.network_bandwidths.each do |name, bw|
        names << "Bandwidth #{name}" if bw.tags.includes?(tag)
      end
      checks.processes.each do |name, proc_check|
        names << "Process #{name}" if proc_check.tags.includes?(tag)
      end
      checks.files.each do |name, file_check|
        names << "#{file_check.prefix} #{name}" if file_check.tags.includes?(tag)
      end
      checks.programs.each do |name, prog|
        names << "Program #{name}" if prog.tags.includes?(tag)
      end

      names
    end
  end
end

begin
  Jane::CLI.run
rescue ex
  puts "Error running Jane: #{ex.message}"
end
