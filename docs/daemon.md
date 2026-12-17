# Daemon and alerting

`jane -d -c jane.conf` runs Jane continuously. On startup it:

1. Sets up logging from `set log`.
2. Exits if `set cycle` is less than 2 seconds.
3. Picks **one** of two modes:

| Condition | Mode |
|---|---|
| `set hq <host>` present | **HQ mode**: results go to the HQ server |
| otherwise | **Standalone alert mode**: email on new alerts |

These modes are exclusive. With HQ enabled, no email is sent from the agent.

Each mode loops forever:

```
run due checks (`every`, `schedule` windows, cron minutes) → drop unmonitored tags (state.json) → rule engine (cycle windows, actions) → send / alert → sleep cycle
```

If a cycle raises an error, the error is logged (`Error in daemon loop` / `Error in alert loop`) and the loop continues with the next cycle.

## HQ mode

Uses the host and port from `set hq <host> [port <n>]` (default port 80). The transport is chosen with `set transport tcp|udp` (default `tcp`).

Every cycle Jane builds this payload:

```json
{
  "checks":      [ /* Monitor::Check objects, see architecture.md */ ],
  "metrics":     { /* host metrics, see "Metrics" below; omitted with `set metrics off` */ },
  "unmonitored": [ "tag1", "tag2" ],
  "unmonitored_services": [ "db", "app" ],
  "config":      { "format": "control", "source": "<text of the main control file>" }
}
```

**Wire format:** the payload is serialized to a JSON string. That string is then encoded as a single **msgpack string** and written to a fresh TCP connection to `host:port`, which is then closed. Each cycle uses one connection and one message, with no length prefix. The connect timeout is `cycle` seconds. HQ should read until EOF, msgpack-decode the string, and JSON-parse it.

### Transport

| | `set transport tcp` (default) | `set transport udp` |
|---|---|---|
| Delivery | A fresh TCP connection per cycle, closed after the write. Message end is marked by EOF. | One UDP datagram per cycle. Message end is the datagram end. |
| HQ listener | TCP on `port` | UDP on `port`. If HQ also listens on TCP, use a separate port number for UDP. |
| Size limit | None | 65507 bytes. A larger payload is not sent, and an error is logged. Use TCP, or turn off `set top_procs`, if you reach it. |
| Reliability | Connection errors are logged | Fire and forget: datagrams can be lost or reordered with no error. |

Both transports carry the same msgpack-encoded payload. The `Sent N checks to server` log line is written after the send call, so with UDP it does not confirm that HQ received the data.

Notes:

- A check's `status` is `ok`, `alert`, or `unmonitored`. `unmonitored` means the check is outside its `schedule` windows and was not run; see [Schedules](control-file.md#schedules). HQ should not count it as ok or as failing.
- `metrics` is optional: HQ must cope with the key being absent.
- `checks` already excludes unmonitored checks.
- `config` is re-read from disk each cycle and only covers the main file, not the include files.
- If the send fails (for example HQ is down), the failure is logged and the payload is dropped. Nothing is buffered or retried.

### Metrics

Host metrics are sent in every HQ cycle unless you turn them off with `set metrics off` (default `on`). `checks`, `unmonitored` and `config` are sent either way. The setting has no effect in standalone alert mode, which sends nothing to HQ.

```json
"metrics": {
  "hostname": "web1", "os": "Fedora Linux 43", "kernel": "6.19.14-200.fc43.x86_64", "uptime": "5d 6h 12m",
  "cpu_model": "...", "cpu_cores": 6, "cpu_usage": "12.50%", "load_avg": "0.52, 0.40, 0.35",
  "total_memory": "31.20 GB", "used_memory": "9.80 GB", "free_memory": "21.40 GB",
  "memory_usage": "31.41%", "jane_version": "0.1.0",
  "top_procs": { /* only with `set top_procs on`, see below */ },
  "interfaces": [ /* network interface counters, see below */ ],
  "system": { "counters": { /* ... */ }, "gauges": { /* ... */ } }  /* see "System metrics" below */
}
```

Values such as `cpu_usage` and the memory sizes are formatted strings, not numbers.

### What is collected

All values are read from `/proc` and `/sys` on the host. Only Linux is supported.

| Group | Field | Meaning | Source |
|---|---|---|---|
| Host | `hostname` | Host name | `/proc/sys/kernel/hostname` |
| | `os` | OS name and version (`PRETTY_NAME`, or `Linux` if unknown) | `/etc/os-release` |
| | `kernel` | Kernel release | `/proc/sys/kernel/osrelease` |
| | `uptime` | Time since boot, as `<d>d <h>h <m>m` | `/proc/uptime` |
| | `jane_version` | Version of the agent | build |
| CPU | `cpu_model` | CPU model name | `/proc/cpuinfo` |
| | `cpu_cores` | Number of logical CPUs | `/proc/cpuinfo` |
| | `cpu_usage` | Busy share of all cores, in percent, e.g. `12.50%`. Sampled over 100 ms each cycle (everything but idle counts as busy). | `/proc/stat` |
| | `load_avg` | 1, 5 and 15 minute load averages, e.g. `0.52, 0.40, 0.35` | `/proc/loadavg` |
| Memory | `total_memory` | Installed RAM | `/proc/meminfo` |
| | `used_memory` | `total - available` | `/proc/meminfo` |
| | `free_memory` | Memory available to programs without swapping (`MemAvailable`; `MemFree + Buffers + Cached` on kernels without it). This is not `MemFree`. | `/proc/meminfo` |
| | `memory_usage` | `used_memory` as a percentage of `total_memory` | `/proc/meminfo` |
| Network | `interfaces` | Raw counters for each interface except `lo`. See [Network interfaces](#network-interfaces). | `/sys/class/net` |
| Processes | `top_procs` | Busiest processes. Only with `set top_procs on`. See [Top processes](#top-processes). | `/proc/<pid>` |
| System | `system` | Kernel counters and gauges: interrupts, paging, disk I/O, TCP/UDP/ICMP, file descriptors, OOM kills, clock, temperatures. See [System metrics](#system-metrics). | `/proc`, `/sys`, `adjtimex` |

Not part of `metrics`:

- Filesystem, process, file, program and host check results are sent under `checks`, not `metrics`.
- Swap is shown by `jane -i` but is not in `metrics`. Use a `swap usage` rule to report it as a check.
- Per-check measurements (for example the `current` value of a rule) are in each check object.

Memory sizes are formatted with binary units (1 KB = 1024 bytes) and two decimals, e.g. `31.20 GB`.

### Top processes

`set top_procs on` (default `off`, needs `set metrics on`) adds `metrics.top_procs`, the busiest processes on the host, ranked three ways:

```json
"top_procs": {
  "by_memory":  [ /* up to 30 entries, largest resident memory first */ ],
  "by_cpu":     [ /* up to 30 entries, highest CPU first; idle processes skipped */ ],
  "by_disk_io": [ /* up to 30 entries, highest read + write rate first; idle processes skipped */ ]
}
```

Each entry looks like this (the same process has the same values in every list it appears in):

```json
{
  "pid": 14360, "name": "chrome",
  "cpu_pct": 5.56, "rss_bytes": 1083265024,
  "io_read_bps": 0.0, "io_write_bps": 0.0,
  "details": {
    "cmdline": "/opt/google/chrome/chrome --type=renderer --lang=en-US ...",
    "uptime_seconds": 454732,
    "user": "mreider"
  }
}
```

| Field | Meaning |
|---|---|
| `pid`, `name` | Process id and its short name (`/proc/<pid>/comm`). |
| `cpu_pct` | CPU use as a percentage of the whole machine (100 = every core busy), measured since the previous cycle. A process that started since then counts from zero. |
| `rss_bytes` | Resident memory, in bytes. |
| `io_read_bps`, `io_write_bps` | Bytes per second actually read from and written to storage (page-cache hits don't count). **Omitted** when `/proc/<pid>/io` can't be read, which is the case for other users' processes unless Jane runs as root. |
| `details.cmdline` | Full command line with every argument. Kernel threads have none and show as `[name]`. |
| `details.uptime_seconds` | Seconds since the process started. |
| `details.user` | Owner of the process; the uid if it has no name. |

Notes:

- Rates and `cpu_pct` need two samples. On the first cycle Jane waits 100 ms for a second one; after that it compares with the previous cycle.
- Per-process network usage is not reported: Linux keeps no per-process packet counters in `/proc`.
- `cmdline` is sent exactly as the process was started, so secrets passed as arguments (tokens, passwords) go to HQ. Keep that in mind before enabling `top_procs` on hosts that run such processes.

### System metrics

`metrics.system` holds two flat maps of `name -> number`:

- `counters`: kernel counters that only ever grow. HQ turns the difference between two reports into a per-second rate; a counter that goes down (reboot) gives no rate for that report.
- `gauges`: values that go up and down. HQ keeps the average and peak per interval.

Names are `<group>.<field>`. A source that is missing on a host (no sensors, no chrony) is left out; it is never an error.

| Name | Type | Meaning | Source |
|---|---|---|---|
| `cpu.interrupts` | counter | Interrupts handled (all CPUs) | `/proc/stat` `intr` |
| `cpu.context_switches` | counter | Context switches | `/proc/stat` `ctxt` |
| `vm.pgpgin`, `vm.pgpgout` | counter | Paging I/O: KB paged in from / out to disk | `/proc/vmstat` |
| `vm.pswpin`, `vm.pswpout` | counter | Swap I/O: pages swapped in / out | `/proc/vmstat` |
| `vm.pgfault`, `vm.pgmajfault` | counter | Page faults (all / major, which needed disk) | `/proc/vmstat` |
| `vm.oom_kill` | counter | Processes killed by the kernel OOM killer (kernel 4.13+) | `/proc/vmstat` |
| `disk.<dev>.reads`, `.writes` | counter | Completed read / write operations | `/proc/diskstats` |
| `disk.<dev>.read_bytes`, `.write_bytes` | counter | Bytes read / written | `/proc/diskstats` |
| `disk.<dev>.io_ms` | counter | Milliseconds the device was busy | `/proc/diskstats` |
| `tcp.active_opens`, `tcp.passive_opens` | counter | Outgoing / incoming connections opened | `/proc/net/snmp` |
| `tcp.in_segs`, `tcp.out_segs`, `tcp.retrans_segs` | counter | Segments received / sent / retransmitted | `/proc/net/snmp` |
| `tcp.in_errs`, `tcp.in_csum_errors`, `tcp.out_rsts`, `tcp.estab_resets` | counter | Bad segments, checksum errors, resets sent, resets of established connections | `/proc/net/snmp` |
| `tcp.attempt_fails`, `tcp.listen_overflows`, `tcp.listen_drops`, `tcp.syn_retrans`, `tcp.timeouts` | counter | Handshake problems: failed attempts, full accept/SYN queues, SYN retransmits, timeouts | `/proc/net/snmp`, `/proc/net/netstat` |
| `tcp.ofo_queue`, `tcp.ofo_drop`, `tcp.ofo_merge` | counter | Out-of-order queue: segments queued / dropped / merged | `/proc/net/netstat` |
| `tcp.curr_estab` | gauge | Established connections | `/proc/net/snmp` |
| `udp.in_datagrams`, `udp.out_datagrams` | counter | Datagrams received / sent | `/proc/net/snmp` |
| `udp.in_errors`, `udp.no_ports`, `udp.rcvbuf_errors`, `udp.sndbuf_errors`, `udp.in_csum_errors` | counter | Receive errors, no listener on the port, socket buffer overflows, checksum errors | `/proc/net/snmp` |
| `icmp.in_msgs`, `icmp.out_msgs` | counter | ICMP messages received / sent | `/proc/net/snmp` |
| `icmp.in_errors`, `icmp.out_errors`, `icmp.in_csum_errors`, `icmp.in_dest_unreachs`, `icmp.out_dest_unreachs` | counter | ICMP errors and destination-unreachable messages | `/proc/net/snmp` |
| `fd.open`, `fd.max` | gauge | Open file descriptors, system-wide, and the limit (`fd.max` is left out when unlimited) | `/proc/sys/fs/file-nr` |
| `clock.synced` | gauge | `1` when the kernel considers the clock synchronized, else `0` | `adjtimex` |
| `clock.offset_us` | gauge | Clock offset from the time source in microseconds, signed. From `chronyc tracking` (last offset) when chrony runs, else the kernel's offset, which stays at 0 when nothing disciplines the clock through the kernel's offset field. | `chronyc`, `adjtimex` |
| `clock.maxerror_us` | gauge | Kernel's estimated maximum clock error in microseconds | `adjtimex` |
| `clock.stratum` | gauge | NTP stratum (chrony only) | `chronyc` |
| `temp.<chip>.<label>` | gauge | Sensor temperature in °C, e.g. `temp.coretemp.Package id 0`. Two chips with the same name get a numeric suffix. Falls back to `/sys/class/thermal` when there is no hwmon sensor. | `/sys/class/hwmon` |

Notes:

- Network I/O and packets per interface are in `metrics.interfaces` (above), not here.
- Only IPv4 statistics are collected.
- `disk.<dev>` covers whole physical devices only (`sda`, `nvme0n1`, `vda`). Partitions, loop, RAM and device-mapper/md devices are left out, so the same I/O is not counted twice.
- Temperatures outside -50..250 °C are dropped as bad sensor readings.
- `chronyc` is run at most every 30 seconds, with a 3 second limit. Without chrony, the clock fields come from the kernel alone.
- A full report carries roughly 60 counters and 25 gauges on a typical host. Check that it stays under the UDP limit (see [Transport](#transport)) when `top_procs` is on.

### Network interfaces

`metrics.interfaces` lists every network interface except `lo`, read from `/sys/class/net`, with the kernel's raw counters:

```json
{
  "name": "eth0", "operstate": "up", "mtu": 1500, "speed_mbps": 1000,
  "rx_bytes": 1530524843, "tx_bytes": 270610394,
  "rx_packets": 1379948, "tx_packets": 707059, "rx_multicast": 0,
  "rx_errors": 0, "tx_errors": 0, "rx_dropped": 2844, "tx_dropped": 7
}
```

- The counters grow from boot and are sent as is; HQ turns the difference between two reports into per-second rates. A counter that goes down (reboot, driver reload) gives no rate for that report.
- `speed_mbps` is omitted for virtual links and for links that are down.
- At most 64 interfaces are sent. On hosts with more (many containers), physical NICs are kept first.

### Debug logging

With `set log ... level debug`, the metrics sent each cycle are also logged, as `Metrics sent to HQ: {...}`.

## Standalone alert mode

Requires `[alert.email]` with `smtp.server` and `send.to`. Otherwise Jane exits with an error.

The `Alerter` remembers the last status of each check by name, in memory. After every cycle it collects the checks that are **now `alert` and were not `alert` last cycle**. If there are any, it sends **one** email listing them all.

- Alerts are edge-triggered. A check that stays in alert does not send repeated emails, unless it has several threshold levels and climbs to a higher one (e.g. memory > 80% → > 90%). Falling back to a lower level sends nothing.
- No recovery ("back to ok") email is sent.
- State is not persisted. After a restart, every check that is currently in alert sends an email again.
- Checks unmonitored by tag are removed before the alerter sees them. If you unmonitor a failing check and later re-monitor it while it is still failing, it alerts again.
- Checks outside their `schedule` reach the alerter as `unmonitored` and never alert. A check that is still failing when its window reopens alerts again.

### Email details

- **From:** `jane@<hostname>`
- **To / Cc:** `send.to`, `send.cc`
- **Subject:** `Jane Alert: N check(s) entered alert state on <hostname>`
- **Body:** name, status, current value, threshold and message for each check.

Jane uses a minimal built-in SMTP client: `EHLO`, `MAIL FROM`, `RCPT TO`, `DATA`, `QUIT`, over plain TCP with a 10 s connect timeout. There is **no TLS and no authentication**, so point it at a local MTA or a relay that accepts unauthenticated mail from the host. Send failures are logged and the alert is not retried.

## Logging

Log lines look like:

```
[2026-11-05 14:02:11]  INFO -- Jane Agent starting...
```

They go to stdout, or to the file given with `set log <file>`. See [Configuration › Settings](configuration.md#settings).

## State file

`state.json` sits next to the config file and holds the unmonitored tags (`jane unmonitor <tag>`) and unmonitored services (`jane unmonitor <service>` or `then unmonitor`):

```json
{"unmonitored_tags":["process"],"unmonitored_services":["db","app"]}
```

`jane monitor` / `jane unmonitor` write it, and the daemon reads it every cycle. If it is missing or unreadable, Jane treats it as "nothing unmonitored". The file is safe to edit by hand.

## Running under systemd (example)

```ini
[Unit]
Description=Jane monitoring agent
After=network-online.target

[Service]
ExecStart=/usr/local/bin/jane -d -c /etc/jane/jane.conf
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

The process must be able to write `/etc/jane/state.json` if you use `monitor`/`unmonitor` as that user. It must also be able to read anything the checks inspect, such as `/proc/<pid>/cmdline` for other users' processes and the paths given to file checks.
