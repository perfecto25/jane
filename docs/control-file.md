# Control file (Monit-style config)

Jane is configured with a Monit-style control file (default `jane.conf`, or `-c FILE`):

```sh
jane -t -c /etc/jane/jane.conf   # check the syntax
jane -l /etc/jane/jane.conf      # lint syntax and layout (add --fix to repair the layout)
jane -s -c /etc/jane/jane.conf   # run the checks once
```

Most existing monitrc check blocks parse unchanged. Anything Jane can't act on yet is reported as a warning with its file and line, and never silently dropped (see [Not supported yet](#not-supported-yet)).

## Example

```
set cycle 10
set log syslog level info
set hq hq.example.com port 25900
set metrics on 
set top_procs on
set mailserver smtp.example.com port 25
set alert ops@example.com cc oncall@example.com
include /etc/jane/conf.d/*.conf

check system phoebe
    if cpu usage > 90% then alert
    if cpu (wait) > 20% then alert
    if loadavg (5min) > 8, 16 then alert
    if loadavg (1min) per core > 2 then alert
    if memory usage > 85, 90, 95 % then alert
    if swap usage > 25 % then alert
    group sys

check filesystem phoebe-/ with path /
    if space usage > 75, 80, 85, 90, 95 % then alert

check file hosts with path /etc/hosts
    if failed uid root then alert
    if failed permission 644 then alert

check process redir matching "/usr/bin/redir"
check process nginx with pidfile /var/run/nginx.pid

check host db with address 10.0.0.5
    if failed port 5432 then alert

check network bond0 with interface bond0

check bandwidth atlas with address atlas port 5201
    if bandwidth < 20 Mbps then alert
```

## Syntax

- Line breaks don't matter. A statement starts with `check`, `set`, `include` or `if`. `;` can separate statements on one line:
  `check file kernel-error with path /var/log/messages; if content = "kernel: BUG" then alert`
- `#` starts a comment that runs to the end of the line.
- Values can be bare (`/var/log/messages`, `root-/`) or quoted (`"a value with spaces"`). Inside quotes, only `\"` (or `\'`) and `\\` are escapes. Every other backslash is kept, so regexes work as written: `matching ".*myapp\.sh"`, `content = "\[error\]"`.
- The filler words `with`, `using`, `and`, `is`, `than` and `the` are optional.
- Comparisons: `>` `>=` `<` `<=` `=` `==` `!=` `<>`, or `gt` `ge` `lt` `le` `eq` `ne`.
- Units: `%`, `b` `kb` `mb` `gb` `tb` `pb` (1024-based), `bps` `kbps` `mbps` `gbps`. Units are case-insensitive and can be attached (`5GB`) or separate (`5 GB`).

### Threshold lists

Instead of repeating a rule for each level, list the levels:

```
if space usage > 75, 80, 85 % then alert      # same as 75%, 80%, 85%
```

The levels are shown as one row per check. The row shows the highest level in alert, e.g. `if memory usage > 100, 200, 300 MB` with 150 MB used shows `Memory Usage` with threshold `100 MB`, and with 1 GB used, threshold `300 MB`. When no level alerts, the row shows the lowest level (the next one to trip). Separate rules on the same test are merged the same way, and percent and size levels on the same test are shown as two rows (`Memory Usage (%)`, `Memory Usage (size)`).

Internally each level is still evaluated on its own, with its own `for N cycles` window and action, so `if memory usage > 95% then exec "..."` runs only when the 95% level fires. An email is sent when the check enters alert and again each time it climbs to a higher level.

### Rules

```
if <test> [<op> <values>] [for N cycles | [for] N times within M cycles] then <action> [else if succeeded then <action>]
```

Actions:

| Action | What happens |
|---|---|
| `alert` | The result goes into alert (email/HQ). `warn` is the same for now. |
| `exec "<command>"` | Alerts, and runs the command through `/bin/sh`. Add `repeat every N cycles` to run it again while the rule keeps failing. |
| `restart`, `start`, `stop` | Alerts, and runs the service's `stop program` then `start program` (restart), or just one of them. The program must be defined in the check, otherwise it's a config error. |
| `unmonitor` | Alerts, then stops checking the service (and the services that depend on it) from the next cycle on. It stays off, across restarts, until `jane monitor <service>`. See [Dependencies](#dependencies). |
| `else if succeeded then exec "<command>"` | Runs the command when the rule recovers. |

Commands run in the background, one after another, with a 60 second timeout, and their result is logged. The `as uid` / `as gid` options are accepted but ignored: commands run as the Jane user.

### Cycles

| Rule | Alerts when |
|---|---|
| *(none)* | the test fails once |
| `for 3 cycles` | the test failed in each of the last 3 evaluations |
| `2 times within 30 cycles` | the test failed in at least 2 of the last 30 evaluations |

Until then the result is shown as `ok` with the count in its message, e.g. `(1 of 2 failures, 2 times within 30 cycles; not alerting yet)`. A result stays in alert until fewer than the required number of failures are left in the window. For `for N cycles` that's the first passing cycle. For `2 times within 30 cycles` it can take up to 30 cycles, so a noisy log line alerts once rather than every time it repeats.

Cycles count evaluations of the check, so a check with `every 15 cycles` and `for 2 cycles` needs 2 failed runs, which is 30 daemon cycles.

`jane -s` runs every check once and shows the raw result. It ignores `every`, `schedule` and cycle windows, and runs no actions.

### Service options

| Option | Meaning |
|---|---|
| `group <name>[, <name>]` or `tag ...` | Tags, used by `jane monitor` / `jane unmonitor` and sent to HQ |
| `every N cycles` | Run the check on the first cycle and then every Nth cycle. In between, its last result is reused. |
| `schedule <days> <start>-<end>` | Only run the check inside this time window. Repeat the line for more windows. See [Schedules](#schedules). |
| `schedule "<minute> <hour> <dom> <month> <dow>"` | Cron-style schedule: the hour/day/month fields are the window, the minute field is when the check runs inside it (`*/15` = every 15 minutes, independent of `set cycle`). See [Cron schedules](#schedules). |
| `depends on <service>[, <service>]` | Dependency on other services of the file (see [Dependencies](#dependencies)). May be repeated. |
| `start program = "<cmd>"`, `stop program = "<cmd>"` | Commands used by the `start`, `stop` and `restart` actions |
| `with timeout N seconds` | `check program` only: kill the program after N seconds (default: the daemon cycle) |

### Dependencies

```
check process db matching "postgres"
    if not exist for 3 cycles then unmonitor

check process app matching "myapp"
    depends on db
    if not exist then alert
```

`depends on <service>[, <service>]` names other `check` services of the same file by their name (not their type). Use several lines or a comma list. An unknown name, a service depending on itself, and a loop (`a -> b -> a`) are config errors.

What it does today:

- `then unmonitor` on a service also unmonitors everything that depends on it, directly or not. In the example, `db` going missing for 3 cycles unmonitors `db` and `app`.
- `jane unmonitor <service>` does the same by hand, and `jane monitor <service>` turns the service and the services it depends on back on (see [CLI](cli.md#monitor--unmonitor-subcommands)).
- Unmonitored services are not run at all, are listed in `state.json` under `unmonitored_services`, and are sent to HQ as `unmonitored_services`.

What it does not do (Monit does): `start`, `stop` and `restart` actions only run the service's own programs. They don't first stop dependents or start dependencies.

### Schedules

By default a check runs every cycle, all day. Add one or more `schedule` lines to limit it to certain days and hours:

```
check process sshd matching "/usr/sbin/sshd"
    tag process
    schedule mon-tue 08:00-16:00
    schedule thu-fri 00:00-15:00
```

The check runs while the host's **local time** is inside any one of its schedule lines, and is skipped otherwise. With no `schedule` line it always runs.

**Days:** `mon tue wed thu fri sat sun` (full names such as `monday` also work). Use a range (`mon-fri`), a comma-separated list (`sat,sun`, `mon,wed,fri`), or both (`mon-tue,fri`). Days are Monday-first.

**Times:** `<start>-<end>` in 24-hour time with minutes (`08:00-16:00`, `9:30-17:15`; `24:00` is allowed as an end) or 12-hour time with `am`/`pm` (`8am-4pm`, `9:30am-5pm`). A bare hour such as `6-7` is rejected as ambiguous, so write `06:00-07:00` or `6am-7am`. 24-hour time is recommended: `12am` is midnight and `12pm` is noon. The end is exclusive, so a check on `08:00-16:00` last runs at 15:59.

A day range applies the time window to **each** day: `mon-tue 08:00-16:00` means Monday 08:00-16:00 and Tuesday 08:00-16:00, not Monday 08:00 through Tuesday 16:00.

**Validation.** Jane refuses to load a control file (`jane -t` reports it too) when a schedule line:

- has a day range that runs backwards (`fri-mon`; windows can't wrap past Sunday, so write `fri,sat,sun,mon` instead),
- has a start time at or after its end time (windows can't run past midnight: split `22:00-02:00` into `22:00-24:00` and `00:00-02:00` on the right days),
- has a bare hour with no minutes or `am`/`pm` (`6-7`),
- names an unknown day, an invalid time, or lists the same day twice in one line, or
- **overlaps** another schedule line of the same check, meaning they share a day and their times intersect. The error names both lines and the shared days:

```
jane.conf:5:5: schedule 'tue-thu 12am-5pm' overlaps schedule 'mon-wed 3am-5pm' (line 4) on tue, wed; schedules of one check must not overlap
```

Windows that touch (`08:00-12:00` and `12:00-16:00` on the same days) don't overlap.

**Cron schedules.** A quoted five-field cron expression works as a schedule line too:

```
check process sshd matching "/usr/sbin/sshd"
    schedule "*/15 9-17 * * 1-5"      # weekdays 09:00-17:59, checked every 15 minutes

check program nightly with path "/usr/local/bin/verify-backup.sh"
    schedule "30 2 * * *"             # once a day at 02:30
```

The fields are `minute hour day-of-month month day-of-week`, with `*`, lists (`1,15`), ranges (`9-17`), steps (`*/15`, `0-30/10`) and the names `jan-dec` and `sun-sat` (day of week `0` or `7` is Sunday). As in cron, if both day-of-month and day-of-week are restricted, a day matches when either does.

- The **month, day and hour** fields are the window, like `mon-fri 09:00-17:00` above (note that `9-17` includes the whole of hour 17, so it runs until 17:59). Outside it the check is reported as unmonitored, as for any schedule.
- The **minute** field says when the check runs inside the window: `*/15` runs it at :00, :15, :30 and :45, **not** every 15 cycles. It doesn't depend on `set cycle`; between runs the last result is kept. With a cycle longer than a minute, a matching minute that falls between two cycles still triggers a run on the next one.
- `*` as the minute field runs the check once a minute at most. Plain `schedule mon-fri 09:00-17:00` runs it every cycle.
- Cron lines can be mixed with plain ones and may overlap each other (the check is in the window if any line covers it). A plain line wins inside its own window: the check runs every cycle there.
- Combine with `every N cycles` only if you mean both: the check must satisfy both.
- Not supported: `@daily`-style shortcuts, `L`, `W`, `#`, and `?`.

Notes:

- Outside its windows the check does not run. Jane reports it as **unmonitored** instead of dropping it: HQ still receives the check, with `status` `"unmonitored"`, the same name as its last results, `current` `"-"`, and a message such as `Not monitored: outside schedule (mon 6pm-7pm); next run Mon 18:00`. Nothing about it can alert while it is outside its windows, and its cycle history is kept as it was. A check that has never run (the agent started outside the window) is reported once under a default name such as `Process sshd`.
- This is separate from `jane unmonitor`, which works by tag and is stored in `state.json`. Schedules never touch `state.json`, and a check whose tag is unmonitored by hand is left out entirely, schedule or not.
- `schedule` works together with `every N cycles`. The check must be inside a window and due.
- It applies only in daemon mode. `jane -s` runs every check regardless.
- Times use the host's time zone (set `TZ` for the daemon to change it).

## Check types and supported tests

[Checks](checks.md) has a worked example of every check type.

| Check | Source | Tests Jane runs today |
|---|---|---|
| `check system <name>` | — | `cpu` / `cpu usage` > %, `cpu (wait)` / `iowait` > %, `loadavg (1min\|5min\|15min)` > n, `loadavg (…) per core` > n (load ÷ online CPUs), `memory` / `memory usage` > % or size, `swap` / `swap usage` > % or size (`n/a` without swap) |
| `check filesystem <name>` | `with path <mount point or device>` | `space usage` > % or size; `space free`, `inode usage`, `inode free`, `changed fsflags` (see below) |
| `check file <name>` | `with path <path>` | always checks that a regular file exists at the path; `failed uid <user>`, `failed gid <group>`, `failed permission <octal>`; timestamp, size and checksum tests; `content = "<regex>"` / `content != "<regex>"` (see below) |
| `check directory <name>` | `with path <path>` | always checks that a directory exists; owner, group, permission and timestamp tests |
| `check fifo <name>` | `with path <path>` | always checks that a named pipe exists; owner, group, permission and timestamp tests |
| `check process <name>` | `matching "<pattern>"` or `with pidfile <path>` | always checks that the process is running (`matching` works as described in [Checks › Process](checks.md#process)); resource tests below |
| `check program <name>` | `with path "<command>"` | `status <op> <n>` on the exit code; `content = "<regex>"` / `content != "<regex>"` on stdout+stderr. Without rules it just runs. |
| `check host <name>` | `with address <host>` | `failed port <n> [type tcp\|udp] [expect "<regex>"]`, one connection check per port (named `<name>:<port>`, or `<name>:<port>/udp`, when there are several); `failed ping [count <n>]`, an ICMP echo check (`<name>:ping`). See [Port checks](#port-checks) and [Ping](#ping) |
| `check network <name>` | `with interface <iface>` | always checks that the link is up; `link errors`, `changed link capacity`, `saturation`, `upload`/`download` rates and `total uploaded`/`downloaded` ([details](#network-interface-tests)) |
| `check bandwidth <name>` (Jane only) | `with address <host> [port <n>]` | `bandwidth < <n> Mbps` via iperf3 (default port 5201) |

Only one `check system` is allowed. Service names must be unique.

### Filesystem tests

```
check filesystem data with path /data              # a mount point, or a device such as /dev/sdb1
    if space usage > 80, 90, 95 % then alert
    if space free < 10 GB then alert
    if inode usage > 90% then alert
    if inode free < 5000 then alert
    if changed fsflags then alert                  # e.g. remounted read-only after disk errors
```

| Test | Meaning |
|---|---|
| `space usage <op> <% or size>` | Used space (`> ` only), as a % of the filesystem size or in bytes |
| `space free <op> <% or size>` | Space available to non-root users, like `df`'s "Avail" |
| `inode usage <op> <% or count>` | Used inodes |
| `inode free <op> <% or count>` | Free inodes |
| `changed fsflags` | Fires in the cycle the mount options change, e.g. `rw` → `ro` |

As in Monit, the path must be a mount point (or a mounted device). If it isn't, the check alerts with `not mounted` instead of quietly reporting the filesystem underneath it, and a missing path alerts with `missing`. Then no other results are produced for that cycle. Filesystems that don't count inodes (btrfs, vfat, …) show inode tests as `n/a`.

Usage is read with `stat -f` with a timeout of one cycle minus 1 second, so a hung network mount alerts (`did not respond within Ns`) instead of freezing Jane.

### Process tests

These run only while the process is running. If several processes match `matching`, Jane uses the oldest one, as Monit does.

```
check process app matching "/usr/bin/app"
    start program = "/bin/systemctl start app"
    stop program  = "/bin/systemctl stop app"
    if not exist for 2 cycles then restart
    if cpu > 80% for 5 cycles then alert
    if total memory > 2 GB then alert
    if threads > 500 then alert
    if children > 20 then alert
    if uptime < 3 minutes then alert
    if total disk write > 50 MB/s for 3 cycles then alert
    if disk read > 500 operations/s then alert
    if changed pid then alert
    if failed port 8080 then restart
    if failed host 10.0.0.5 port 22 expect "^SSH-" then alert
```

| Test | Measures |
|---|---|
| `cpu` | CPU used by the process since the previous cycle, as a % of the whole machine (100% = every core busy). The first measurement (and `jane -s`) samples over 100 ms. |
| `total cpu` | The same, for the process plus all of its descendants |
| `memory` | Resident memory (RSS), as a size or a % of RAM |
| `total memory` | RSS of the process plus all of its descendants |
| `threads` | Number of threads |
| `children` | Number of descendants (children, grandchildren, …) |
| `uptime` | Time since the process started; units `s`, `min`/`m`, `hours`/`h`, `days`/`d` |
| `disk read`, `disk write` | Disk I/O rate since the previous cycle, as bytes (`10 MB/s`) or read/write calls (`500 operations/s`, also `ops`). The period can be `/s`, `/min`, `/h` or `/day`; it's converted to per second. `rate` is optional (`disk read rate`). |
| `total disk read`, `total disk write` | The same, for the process plus all of its descendants |
| `changed pid`, `changed ppid` | Fires in the cycle the PID (a restart) or the parent PID changes. The next cycle is ok again. |
| `failed port <n>` | TCP connection to `localhost:<n>`; `failed host <addr> port <n>` for another address |

Disk bytes are what actually reached storage (`read_bytes` / `write_bytes` in `/proc/<pid>/io`). Reads served from the page cache and writes to tmpfs don't count. Operations count every read/write call, including on pipes and sockets. Reading another user's `/proc/<pid>/io` needs root, so when Jane runs as a normal user, disk tests on other users' processes alert with a "permission denied" message instead of reporting zero. Like `cpu`, the first measurement (and `jane -s`) samples over 100 ms.

Note that `matching` often finds a wrapper shell whose work happens in child processes. Use `total disk …` / `total cpu` to include them.

The comparisons `>`, `>=`, `<`, `<=`, `=`, `!=` all work here. Each test is its own result, named e.g. `Process app cpu > 80%`.

### Network interface tests

```
check network eth0 with interface eth0
    if link down then alert
    if changed link capacity then alert
    if saturation > 90% then alert
    if upload > 500 kB/s then alert
    if download > 1000 packets/s then alert
    if total downloaded > 1 GB in last 2 hours then alert
```

| Test | Meaning |
|---|---|
| `link down` | The interface's operstate is not `up` (also the default check) |
| `link errors` | New transmit or receive errors since the previous check |
| `changed link capacity` | Link speed or duplex changed (`changed link` also works) |
| `saturation <op> <n>%` | The busier of upload and download as a percentage of the link speed; `n/a` without a link speed |
| `upload <op> <n> <unit>/s`, `download …` | Average rate since the previous check. Units: `B`, `kB`, `MB`, `GB`, … per second (or `/min`, `/h`), or `packets/s` |
| `total uploaded <op> <size> in last <n> minutes\|hours\|day`, `total downloaded …` | Traffic within the window, in bytes (`1 GB`) or `packets`. The window is at most one day; `uploaded` / `downloaded` without `total` also work. |

`for N cycles` and every action work on each rule. `in last` is only valid on the total tests. Selecting the interface by IP address (`with address`) isn't supported yet. More in [Checks › Network interface](checks.md#network-interface).

### Port checks

`if failed port <n> ...` (in `check host`, or in `check process` for `localhost` / `failed host <addr> port <n>`) passes when the TCP connection succeeds and every option below holds:

```
check host web with address www.example.com
    if failed port 443 protocol https request "/health" with hostheader "api.example.com"
       and status = 200 and content = "ok" and certificate valid > 30 days
       with timeout 5 seconds and ssl options {verify: enable}
       for 2 cycles then alert
    if failed port 80 protocol http then alert
    if failed port 25 expect "^220" then alert
```

| Option | Meaning |
|---|---|
| `type tcp` / `type tcpssl` | Plain TCP (default) or TLS |
| `protocol http` / `protocol https` | Send `GET <request>` and check the response. https implies TLS. Other protocols are accepted with a warning and only the connection is checked. |
| `request "/path"` | Path (and query) to request; default `/` |
| `hostheader "name"` | `Host` header, also used for TLS SNI and hostname verification. Default: the address (plus `:port` if it isn't 80/443). |
| `status <op> <code>` | Required status, e.g. `status = 200`, `status < 500`. Default: any status below 400. Redirects aren't followed. |
| `content = "<regex>"` / `content != "<regex>"` | The response body (first 1 MB) must / must not match |
| `expect "<regex>"` | Non-HTTP: the first line the server sends must match, e.g. `expect "^SSH-"` |
| `certificate valid <op> <n> days` | TLS: days until the server certificate expires, e.g. `certificate valid > 30 days` |
| `ssl options {verify: enable}` | Verify the certificate chain and hostname. Off by default, as in Monit, so self-signed and internal certificates work. With a bare IP address, only the chain is verified unless `hostheader` gives a name. |
| `timeout <n> seconds` | Connect/read timeout; default one daemon cycle minus 1 second |
| `type udp` | Test a UDP port instead of TCP: see [UDP ports](#udp-ports) |

`with`, `and` and `using` are optional filler. The result shows the status and days left (e.g. `200 OK, cert 45d`), and the message says which condition failed. Each rule is one result: `Network Connection web` for a single rule, or `web:443`, `web:80`, `web:80 (2)` when there are several. `retry` (use `for N cycles`) and protocol tests other than http/https (and dns/ntp over UDP) aren't supported.

#### UDP ports

```
check host dns with address 10.0.0.2
    if failed port 53 type udp protocol dns then alert
    if failed port 123 type udp protocol ntp then alert
    if failed port 9999 type udp send "PING\n" expect "^PONG" then alert
    if failed port 5060 type udp then alert
```

UDP has no handshake, so what "open" means depends on what you ask for:

| Test | Passes when |
|---|---|
| `protocol dns` | The server answers a DNS query (for the root NS records) with a response carrying the same id |
| `protocol ntp` | The server answers an NTP client packet with a server reply |
| `send "<text>"` and/or `expect "<regex>"` | The server answers, and the reply's first line matches `expect`. `send` takes `\r`, `\n`, `\t`, `\\` and `\xNN`. With no `send`, an empty datagram is sent. |
| nothing else | The port isn't refused: Jane sends an empty datagram and fails only if the host answers with ICMP "port unreachable". Silence passes, because an open port that ignores the datagram looks the same as a filtered one. |

A test with a protocol, `send`/`expect` fails on silence after the `timeout` (default one cycle minus 1 second). `type udp` can't be combined with `protocol http`/`https`, `type tcpssl`, `ssl` or `certificate`, and `send` needs `type udp`. UDP also works in `check process` port tests.

### Ping

```
check host gateway with address 10.0.0.1
    if failed ping then alert
    if failed ping count 5 with timeout 10 seconds then alert
    if failed icmp type echo count 3 interface eth1 then alert
```

Sends ICMP echo requests and fails when **none** of them is answered. `icmp type echo` is Monit's spelling of the same test.

| Option | Meaning |
|---|---|
| `count <n>` | Echo requests to send (default 3, at most 100) |
| `timeout <n> seconds` | How long to wait for the last reply. Default: one cycle minus 1 second, at most 5 |
| `interface <name>` | Send from this interface (`ping -I`) |
| `family ipv4\|ipv6` | Force the address family |
| `size <n>` | Payload size in bytes |
| `address <host>` | Ping this host instead of the service's `with address` |

Jane runs the system `ping` command, so it needs no raw-socket privileges of its own. `ping` must be installed and permitted for the Jane user (setuid, `cap_net_raw`, or `net.ipv4.ping_group_range` covering its group, which is the default on most current distributions); if it isn't, the result is an alert whose message is `ping`'s own error. The result shows `received/sent replies, avg <ms>`. The whole check takes up to `count` seconds plus the timeout when the host is down, so keep `count` low on short cycles.

### File, directory and fifo tests

```
check file heartbeat with path /var/run/app/heartbeat
    if modify timestamp > 5 minutes then alert
    if size > 2 GB then alert
    if size = 0 then alert
    if changed size then alert
    if failed checksum expect "d41d8cd98f00b204e9800998ecf8427e" then alert
    if changed sha256 checksum then exec "/usr/local/bin/notify-config-change"

check directory spool with path /var/spool/app
    if timestamp > 1 hour then alert
    if failed uid app then alert
```

| Test | Meaning |
|---|---|
| `timestamp > <duration>` | Age of the newer of the modify and change time (as in Monit). Durations: `s`, `min`/`m`, `hours`/`h`, `days`/`d`. |
| `modify timestamp`, `change timestamp`, `access timestamp` | Age of that one time (mtime, ctime, atime). Use `modify timestamp` for "has this file been written recently": the change time also moves on `chmod`, `chown` and `touch -d`. |
| `changed timestamp` (any of the four) | Fires in the cycle the time changes |
| `size <op> <size>` | File size; a plain number is bytes (`if size = 0`) |
| `changed size` | Fires in the cycle the size changes |
| `failed [md5\|sha1\|sha256] checksum expect "<hash>"` | Alerts while the file's hash differs from `<hash>`. The algorithm can be left out; it's taken from the hash length (32 = md5, 40 = sha1, 64 = sha256). Monit's `and expect the sum <hash>` form also works. |
| `failed [md5\|sha1\|sha256] checksum` | Without a hash: alerts while the file differs from what it was when Jane started |
| `changed [md5\|sha1\|sha256] checksum` | Fires in the cycle the content changes (default md5) |

`changed` tests compare with the previous evaluation, so they never fire on the first cycle, and with `every N cycles` they compare with N cycles ago. Checksums are only recomputed when the file's inode, size, modify or change time changed, so large files aren't re-read every cycle. Size, checksum and content tests only work on `check file`.

With `check file`, a directory or fifo at the path is an alert (`'…' is a directory, not a regular file`).

### File content

`if content = "<regex>"` reads the file like `tail -f`. Each cycle it looks only at the complete lines added since the previous cycle. `=` fires when a new line matches, `!=` when a new line doesn't match. As in Monit, Jane starts at the end of the file when it first sees it, so lines written before Jane started are ignored (and `jane -s` never matches). If the file is rotated or truncated, Jane starts again from the beginning of the new file. At most 1 MB is read per check per cycle; the rest is read on the next cycle.

The result shows how many lines matched, with the last matching line as the message.

## Settings

| Statement | Meaning |
|---|---|
| `set cycle <seconds>` | Seconds between cycles (default 10). Monit's `set daemon <seconds>` is still accepted, with a warning to use `set cycle`. |
| `set log syslog [level <level>]` / `set log <file> [level <level>]` | Log destination and level |
| `set hq <host> [port <n>]` | Send results to Jane HQ (default port 80) |
| `set transport tcp\|udp` | Send results to HQ over TCP (default) or UDP |
| `set metrics on\|off` | Send host metrics to HQ (default `on`) |
| `set top_procs on\|off` | Add the top 30 processes (memory, CPU, disk I/O, with command line, run time and owner) to the metrics sent to HQ (default `off`). See [Top processes](daemon.md#top-processes). |
| `set mailserver <host> [port <n>]` | SMTP server for alert emails (default port 25) |
| `set alert <email> [cc <email>]` | Alert email recipient and cc (a second `set alert` line becomes the cc) |
| `include <glob>` | Parses the matching files in sorted order, as if their text were pasted at this point. Relative paths are relative to the including file. |

Other monitrc settings (`set httpd`, `set eventqueue`, `set idfile`, …) are skipped with a warning. See [Configuration](configuration.md) for defaults and details.

## Not supported yet

These parse, but the check engine can't act on them yet. Each one produces a warning:

| Feature | What happens today |
|---|---|
| `every "<cron spec>"` | The check runs every cycle. Use `schedule "<cron spec>"` instead |
| filesystem `read rate` / `write rate` / `service time`, protocol tests other than http/https (and dns/ntp over UDP), … | The rule is skipped (`protocol` falls back to a plain connection check) |
| `>` only | Other comparisons on cpu, memory, loadavg and filesystem rules are skipped |

The full list of missing tests is tracked in [issue #2](https://github.com/perfecto25/jane/issues/2).
