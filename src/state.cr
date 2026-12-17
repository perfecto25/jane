require "json"

## state.cr — state.json, next to the control file
##
##   unmonitored_tags      set by `jane unmonitor <tag>`
##   unmonitored_services  set by `jane unmonitor <service>` and by `then unmonitor`

module Jane
  module State
    extend self

    def path(config_path : String) : String
      File.join(File.dirname(config_path), "state.json")
    end

    def load(config_path : String) : Hash(String, JSON::Any)
      p = path(config_path)
      return default_state unless File.exists?(p)
      parsed = JSON.parse(File.read(p))
      parsed.as_h
    rescue
      default_state
    end

    # Writes the tag list, keeping the unmonitored services.
    def save(config_path : String, unmonitored_tags : Array(String))
      write(config_path, unmonitored_tags, unmonitored_services(config_path))
    end

    # Writes the service list, keeping the unmonitored tags.
    def save_services(config_path : String, services : Array(String))
      write(config_path, unmonitored_tags(config_path), services)
    end

    def unmonitored_tags(config_path : String) : Array(String)
      strings(config_path, "unmonitored_tags")
    end

    def unmonitored_services(config_path : String) : Array(String)
      strings(config_path, "unmonitored_services")
    end

    # Adds services to the unmonitored list; returns the ones that were new.
    def unmonitor_services(config_path : String, names : Array(String)) : Array(String)
      current = unmonitored_services(config_path)
      added = names.reject { |n| current.includes?(n) }
      save_services(config_path, current + added) unless added.empty?
      added
    end

    # Removes services from the unmonitored list; returns the ones that were removed.
    def monitor_services(config_path : String, names : Array(String)) : Array(String)
      current = unmonitored_services(config_path)
      removed = names.select { |n| current.includes?(n) }
      save_services(config_path, current - removed) unless removed.empty?
      removed
    end

    private def strings(config_path : String, key : String) : Array(String)
      if list = load(config_path)[key]?
        list.as_a.map(&.as_s)
      else
        [] of String
      end
    rescue
      [] of String
    end

    private def write(config_path : String, tags : Array(String), services : Array(String))
      File.write(path(config_path), {"unmonitored_tags" => tags, "unmonitored_services" => services}.to_json)
    end

    private def default_state : Hash(String, JSON::Any)
      parsed = JSON.parse(%({"unmonitored_tags": [], "unmonitored_services": []}))
      parsed.as_h
    end
  end
end
