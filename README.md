





# <img src="logo.png" alt="jane" width="150">

*Plain Jane - Fresh, organic, farm to table metrics and events.

---

Jane is a lightweight sytem and process monitoring software. It is inspired by Tildeslash Monit and uses the same philosophy to report on a system's metrics and observability.

Jane consists of 2 parts

1. Jane agent - a basic monitoring agent that runs on a managed host and reports Metrics and Checks

Metrics show things like CPU utilization, memory usage, process uptime, etc

Checks show whether configured thresholds are over the limit and issue alerts

2. Jane HQ - a central server that receives agent events and uses logical rules to send alerts to users based on Check thresholds. 

---

For installation and usage, see DOCS


## Install

Each tagged release (`v*`) on GitHub has, for x86_64 (`amd64`) and aarch64 (`arm64`):

- `jane_<version>_<arch>.deb` and `jane-<version>-1.<arch>.rpm` packages
- `jane-linux-<arch>`, the bare binary
- `SHA256SUMS`

The packages install `/usr/bin/jane` and the `jane.service` systemd unit, and create `/etc/jane`. If `/etc/jane/jane.conf` does not exist, it is generated with `jane --generate`; an existing file is never overwritten. The service is not started automatically. Edit the config (set `hq`, or `mailserver` and `alert`), then run `systemctl enable --now jane`.

The workflow is [.github/workflows/release.yml](.github/workflows/release.yml); packaging files are in [packaging/](packaging/). Push a tag such as `v0.1.3` (matching `shard.yml`) to run it.

## Roadmap

- add additional utils (network, process) (done)
- ability to send alerts from agent via smtp host (done)
- add Slack alert functionality

- alert on offline alert on back online
- separate metrics db
- add threshold prediction to metrics
- multiple actions on alert ie

if memory usage > 80, 85, 90, 95 % then alert, send_top(memory)

  built-in jane alert functions, 
 - send_top - sends to 25 procs using most mem, 
 - send_audit - shows all user actions for this time frame (later phase)




## Contributing

1. Fork it (<https://github.com/perfecto25/jane/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [perfecto25](https://github.com/perfecto25) - creator and maintainer
