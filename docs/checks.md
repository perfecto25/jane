# Checks

Each check type below has a [control file](control-file.md) example. [Configuration](configuration.md) covers the global settings (`set cycle`, `set hq`, …), tags and include files.

| Type | Control file | Result name(s) |
|---|---|---|
| [System](#system-cpu-load-memory-swap) | `check system <name>` | `CPU Usage`, `CPU IO Wait`, `Load Avg (1min/5min/15min)`, `Load Avg (…) per core`, `Memory Usage`, `Swap Usage` |
| [Filesystem](#filesystem) | `check filesystem <name> with path <mount>` | `Filesystem <name>`, plus one row per extra test |
| [Network interface](#network-interface) | `check network <name> with interface <iface>` | `Network Interface <name> (<iface>)` |
| [Host / port](#host-and-port) | `check host <name> with address <host>` | `Network Connection <name>`, or `<name>:<port>` for several ports |
| [Bandwidth](#bandwidth) | `check bandwidth <name> with address <host>` | `Bandwidth <name>` |
| [Process](#process) | `check process <name> matching "<pattern>"` / `with pidfile <path>` | `Process <name>`, plus one row per resource test |
| [Program](#program) | `check program <name> with path "<command>"` | `Program <name>` |
| [File](#file) | `check file <name> with path <path>` | `File <name>`, plus `… user`, `… group`, `… mode` and one row per test |
| [Directory](#directory-and-fifo) | `check directory <name> with path <path>` | `Directory <name>`, … |
| [Fifo](#directory-and-fifo) | `check fifo <name> with path <path>` | `Fifo <name>`, … |

Every check can carry tags, used by `jane monitor` / `jane unmonitor` and sent to HQ: `group <name>[, <name>]` (see [Configuration › Tags](configuration.md#tags)). Any rule can also use `for N cycles`, `N times within M cycles`, `then exec "<cmd>"`, `then unmonitor`, `every N cycles`, `schedule <days> <start>-<end>` or `schedule "<cron>"`, and `depends on <service>` (see [Control file › Rules](control-file.md#rules) and [Dependencies and unmonitor](#dependencies-and-unmonitor)).

A threshold list (`> 80, 90, 95 %`) is shown as **one row**: the highest level in alert, or the lowest level when none alerts. Each level keeps its own cycles and action, and an email is sent each time the check climbs a level.

---

## System: CPU, load, memory, swap

```
check system myhost
    if cpu usage > 80, 90 % then alert
    if cpu (wait) > 20% for 3 cycles then alert
    if loadavg (1min) > 8 then alert
    if loadavg (5min) per core > 1.5 then alert
    if memory usage > 85, 90, 95 % then alert
    if memory usage > 30 GB then exec "/usr/local/bin/top-mem.sh"
    if swap usage > 25% then alert
    group sys
```

| Test | Measures | Units |
|---|---|---|
| `cpu` / `cpu usage` | Non-idle CPU %, sampled from `/proc/stat` over 100 ms | % only |
| `cpu (wait)` / `iowait` | IO wait %, sampled the same way | % only |
| `loadavg (1min\|5min\|15min)` | Load average from `/proc/loadavg` (default `1min`) | number |
| `loadavg (…) per core` | The same load divided by the number of online CPUs | number |
| `memory` / `memory usage` | `MemTotal − MemAvailable` from `/proc/meminfo` (on old kernels, `MemFree + Buffers + Cached`) | % or size |
| `swap` / `swap usage` | `SwapTotal − SwapFree` | % or size |

All tests alert when the value is **above** the limit (`>`). Only one `check system` is allowed.

- **Per-core load:** one limit fits hosts of every size. A load of 8 is saturation on 4 CPUs but light on 32. The per-core row shows the divided value, and its alert message names the CPU count.
- **No swap:** `Swap Usage` shows `n/a` and stays OK on a host without swap.

## Filesystem

```
check filesystem root with path /
    if space usage > 80, 90, 95 % then alert

check filesystem data with path /dev/sdb1          # a mount point or a mounted device
    if space usage > 500 GB then alert
    if space free < 10 GB for 2 cycles then alert
    if inode usage > 90% then alert
    if inode free < 5000 then alert
    if changed fsflags then exec "/usr/local/bin/notify-ro.sh"
    group storage
```

| Test | Meaning |
|---|---|
| `space usage > <% or size>` | Used space, as a % of the filesystem size or in bytes |
| `space free <op> <% or size>` | Space available to non-root users, like `df`'s "Avail" |
| `inode usage <op> <% or count>` | Used inodes |
| `inode free <op> <% or count>` | Free inodes |
| `changed fsflags` | Fires in the cycle the mount options change, e.g. `rw` → `ro` after disk errors |

Usage is read with `stat -f` with a timeout of one cycle minus 1 second, so a hung network mount alerts (`did not respond within Ns`) instead of freezing Jane.

- **Missing path:** alerts with `missing`.
- **Not a mount point:** alerts with `not mounted`, as in Monit, instead of quietly reporting the filesystem underneath.
- **No inode counts:** filesystems that don't count inodes (btrfs, vfat, …) show inode tests as `n/a`.

## Network interface

```
check network bond0 with interface bond0
    if link down for 2 cycles then alert
    group network
```

Reads `/sys/class/net/<interface>/operstate`. `up` is OK. Any other state (`down`, `unknown`, …), or a missing interface, is an alert. The check always runs; the optional `if link down` rule only adds cycles or an action.

Traffic, saturation and link tests (the same as Monit's), each its own result row:

```
check network eth0 with interface eth0
    if link down then alert
    if changed link capacity then alert                   # speed or duplex changed
    if link errors then alert                             # transmit/receive errors since the last check
    if saturation > 90% for 3 cycles then alert           # busier direction vs. the link speed
    if upload > 500 kB/s then alert
    if download > 10 MB/s for 5 cycles then alert
    if upload > 1000 packets/s then alert
    if total downloaded > 1 GB in last 2 hours then alert
    if total uploaded > 10 GB in last day then alert
    if total uploaded > 900000 packets in last hour then alert
    group network
```

- **Rates** (`upload`, `download`) are the average over the time since the previous reading, in bytes (`kB/s`, `MB/s`, …) or `packets/s`. `upload` is transmit, `download` is receive.
- **`saturation`** is the busier direction as a percentage of the link speed from `/sys/class/net/<iface>/speed`. Interfaces with no speed (loopback, virtual links, links that are down) show `n/a` and never alert.
- **`changed link capacity`** fires in the check where the speed or duplex differs from the previous one. The first reading is the baseline.
- **Totals** (`total uploaded` / `total downloaded … in last N minutes|hours|day`) cover at most one day. Jane keeps the readings in memory, so after a start or restart a total only covers the time Jane has been watching (the message says "window not full yet"). A counter that goes backwards (reboot, driver reload) clears the history.
- Rates and totals need two readings, so the first check after a start shows `Measuring`. They only mean something in the daemon; `jane -s` takes a single reading.

See [Control file › Network interface tests](control-file.md#network-interface-tests).

## Host and port

```
check host db with address 10.0.0.5
    if failed port 5432 for 2 cycles then alert
    if failed port 22 expect "^SSH-" then alert
    group db

check host web with address www.example.com
    if failed port 443 protocol https request "/health"
       and status = 200 and content = "ok"
       and certificate valid > 30 days
       with timeout 5 seconds then alert
    if failed port 80 protocol http status < 500 then alert

check host gateway with address 10.0.0.1
    if failed ping count 5 with timeout 10 seconds then alert    # ICMP echo
    if failed port 53 type udp protocol dns then alert           # UDP, DNS answer
    if failed port 123 type udp protocol ntp then alert
```

`if failed ping` (also written `failed icmp type echo`) fails when none of the `count` echo requests (default 3) is answered; see [Control file › Ping](control-file.md#ping). With several rules the results are named `gateway:ping`, `gateway:53/udp`, and so on.

Each `if failed port` rule opens a TCP connection (or sends a datagram, with `type udp`); DNS and connect use a timeout of one cycle minus 1 second unless `timeout` is given. With one rule the result is `Network Connection db`. With several rules the results are `db:5432`, `db:22`, and so on.

- **`expect "<regex>"`:** the first line the server sends must match. Useful for banners such as SSH and SMTP.
- **UDP:** `type udp`, with `protocol dns`, `protocol ntp`, or `send "<text>"` and `expect "<regex>"`. Without any of those the port passes unless the host answers "port unreachable". See [Control file › UDP ports](control-file.md#udp-ports).
- **HTTP/TLS:** `protocol http`/`https`, `request`, `hostheader`, `status`, `content`, `certificate valid > N days` and `ssl options {verify: enable}`. See [Control file › Port checks](control-file.md#port-checks) for every option.

## Bandwidth

```
check bandwidth atlas with address atlas port 5201   # port is optional, default 5201
    if bandwidth < 20 Mbps for 3 cycles then alert
    group trading, network
```

Jane-only (Monit has no equivalent). Runs `iperf3 -c <address> -p <port> -t <duration> -J` and reads `end.sum_sent.bits_per_second`. The duration is the cycle minus 2 seconds, minimum 1. Needs `iperf3` locally and `iperf3 -s` running on the remote host.

- **Alerts when below the limit,** unlike the other checks, which alert when above.
- **No limit:** the measurement is reported as OK.
- **Failed run:** an alert is also raised if `iperf3` is missing or the run fails.

## Process

```
check process sshd matching "/usr/sbin/sshd -D"
    group ssh

check process nginx with pidfile /var/run/nginx.pid
    start program = "/bin/systemctl start nginx"
    stop program  = "/bin/systemctl stop nginx"
    if not exist for 2 cycles then restart
    if failed port 80 protocol http then restart
    if total cpu > 80% for 5 cycles then alert
    if total memory > 2 GB then alert
    if children > 200 then alert
    if total disk write > 50 MB/s for 3 cycles then alert
    if uptime < 3 minutes then alert
    if changed pid then exec "/usr/local/bin/notify-restart.sh nginx"
```

| Selector | How it decides "running" |
|---|---|
| `matching "<pattern>"` | Some process's command line (`/proc/<pid>/cmdline`, NULs replaced by spaces) matches. The pattern is tried as a **substring**, a **glob** (`*`, `?`, whole line) and a **regex** (unanchored), and any hit counts. If several processes match, the oldest is used, as in Monit. |
| `with pidfile <path>` | The pidfile exists, holds an integer, and `/proc/<pid>` exists |

The process not running is an alert. `if not exist` only adds cycles or an action such as `restart`, which runs `stop program` and then `start program`.

**Resource tests**, which run while the process is running: `cpu`, `total cpu`, `memory`, `total memory`, `threads`, `children`, `uptime`, `disk read`/`write` (bytes or operations per second), `changed pid`/`ppid`, and port tests (`failed port <n>` against localhost, or `failed host <addr> port <n>`). See [Control file › Process tests](control-file.md#process-tests).

## Program

```
check program backup with path "/usr/local/bin/check-backup.sh --verbose"
    with timeout 60 seconds
    every 30 cycles
    if status != 0 then alert
    if content = "WARN|ERROR" then alert
    group backup

check program queue with path "redis-cli llen jobs"
    if content != "^[0-9]{1,3}$" for 3 cycles then alert   # more than 999 jobs queued
```

Runs the command through `/bin/sh` each time the check is evaluated. It's killed after `timeout` seconds, or after one cycle by default, and that is an alert (`timed out`).

| Test | Meaning |
|---|---|
| `status <op> <n>` | Exit status, e.g. `status != 0`, `status > 1` |
| `content = "<regex>"` / `content != "<regex>"` | stdout+stderr must not / must match |

`then restart` re-runs the program: it runs the check's `stop program` (if any) and then its `start program`, which defaults to the check's own command.

```
check program myscript with path /home/user/myscript.sh
    timeout 600                       # seconds
    if content != "ok" then alert
    if status != 0 then restart
```

Without rules the program just runs and the result shows its exit status and first line of output. Use `every N cycles` for slow commands.

More program examples (the zombie and TCP checks run on a slower cycle and are limited to a time window):

```
check program onload-mod-loaded with path "/bin/grep -e ^onload /proc/modules"
    if status != 0 then alert

check program signal_generator_zombie with path "/etc/monit/scripts/zombie.sh signal_gen"
    every 15 cycles                   # each cycle is 5 s, so every 75 s
    schedule mon-fri 08:00-17:00
    if content == "zombie state" then alert
    group trading_hours

check program prod_risk_server_tcp_health with path "/etc/monit/scripts/risk_tcp_check.py prod"
    schedule "*/3 * * * *"            # every 3 minutes, whatever the cycle length
    if content != "ok" then alert
    group risk_server_tcp
```

## File

```
check file hosts with path /etc/hosts
    if failed uid root then alert
    if failed gid root then alert
    if failed permission 644 then alert
    if changed sha256 checksum then alert

check file heartbeat with path /var/run/app/heartbeat
    if modify timestamp > 5 minutes for 2 cycles then alert

check file applog with path /var/log/app.log
    if size > 2 GB then exec "/usr/sbin/logrotate -f /etc/logrotate.d/app"
    if content = "FATAL|panic:" then alert
```

- **`File <name>`** alerts if nothing exists at the path, or if it isn't a regular file. Then the other tests are skipped.
- **`failed uid <user>`:** the owner is not that user.
- **`failed gid <group>`:** the group is not that group.
- **`failed permission <octal>`:** the permission bits differ. The comparison is exact, so write `644` (or `4755` with setuid), not `0644`.

**Other tests:** the `timestamp` / `modify` / `change` / `access timestamp` age tests, `size`, `checksum` (md5, sha1, sha256), `changed …`, and `content = "<regex>"`, which follows the file like `tail -f` and only looks at new lines. See [Control file › File, directory and fifo tests](control-file.md#file-directory-and-fifo-tests) and [File content](control-file.md#file-content).

## Directory and fifo

```
check directory spool with path /var/spool/app
    if failed uid app then alert
    if failed permission 750 then alert
    if timestamp > 1 hour then alert       # nothing written for an hour

check fifo events with path /run/app/events.fifo
    if failed gid app then alert
    if changed modify timestamp then alert
```

Like `check file`, but the path must be a directory or a named pipe. Anything else at the path, or nothing, is an alert. The owner, group, permission and timestamp tests work the same. Size, checksum and content tests are only for `check file`.

## Dependencies and unmonitor

```
check filesystem data with path /data
    if space usage > 95% then unmonitor      # alerts once, then stops checking /data

check process db matching "postgres"
    depends on data
    start program = "/bin/systemctl start postgresql"
    stop program  = "/bin/systemctl stop postgresql"
    if not exist for 3 cycles then restart

check process app matching "myapp"
    depends on db, data                      # several services in one line
    if not exist for 2 cycles then alert

check process worker matching "myworker"
    depends on app                           # or one `depends on` per line
    depends on db
    if not exist then unmonitor
```

- `then unmonitor` alerts once, then stops running the service **and every service that depends on it** (above, `data` unmonitored also switches off `db`, `app` and `worker`). It stays off until you run `jane monitor <service>`.
- `depends on <service>` takes service names from the same file, not types. An unknown name, a service depending on itself, or a loop is a config error.
- `jane unmonitor app` switches off `app` and `worker`; `jane monitor worker` switches back on `worker`, `app` and `db`, which it depends on, and `data`. See [CLI](cli.md#monitor--unmonitor-subcommands).
- `start`, `stop` and `restart` only run the service's own `start program` / `stop program`. They don't stop dependents or start dependencies first.

Details: [Control file › Dependencies](control-file.md#dependencies).
