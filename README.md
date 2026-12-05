<p align="center">
  <img src="assets/logo.png" alt="geoban logo" width="400">
</p>

<h1 align="center">GeoBan Country Blocker</h1>

<p align="center">
  Block whole countries with nftables on Linux servers
</p>

Block whole countries with **nftables**: all traffic, or only chosen TCP ports. Country lists go into
kernel interval sets, so blocked clients are dropped before Apache, nginx, PHP
or sshd ever see them: no proxy, no per-request CPU cost, no per-packet logs.

Built for bot floods that arrive as thousands of IPs sending one request each,
which per-IP tools such as fail2ban or CrowdSec scenarios never catch.

## Tested on

| OS | Environment | What was tested |
|---|---|---|
| Ubuntu 24.04 | public VPS | installer, `count` mode with real traffic from several countries, `drop` mode (rules loaded, SSH access kept), weekly refresh through systemd, rules loaded after reboot |
| AlmaLinux 9 | public VPS, SELinux enforcing | installer, list download and stored lists, `count` mode, `drop` mode confirmed from outside (blocked countries time out), rules and IP list kept after reboot, no SELinux denials |
| AlmaLinux 10 | public VPS, nftables 1.1.5, SELinux enforcing, firewalld | installer, stored lists, `count` mode, `drop` mode confirmed from outside with firewalld running, firewalld reload and restart keep geoban's rules, weekly refresh and IP list save through systemd, rules and IP list kept after reboot, no SELinux denials |
| Debian 12 | public VPS, nftables 1.0.6, mawk | installer, stored lists, `count` mode, `drop` mode confirmed from outside, IP list, weekly refresh and IP list save through systemd, rules and IP list kept after reboot |
| Ubuntu 26.04 | WSL, network namespaces | `apply`, `count`, `drop`, `remove`, IPv4 + IPv6, `ALLOW`, port mode, counters, boot file reload, broken downloads, stored lists |

Not yet tested: Debian 13. Reports are welcome.

## Quick start

```bash
git clone https://github.com/piotrdylag/geoban-nft.git
cd geoban-nft
sudo bash geoban-setup.sh
```

The wizard asks for the countries to block, your own country, the ports, IPs that
must never be blocked, IPv6 and the mode. Ports default to `all` (every port and
protocol, SSH included). It then writes `/etc/geoban/geoban.conf` (from the
commented template `geoban.conf.example`), installs the
`geoban` command (`/usr/sbin/geoban`, with bash completion) and systemd units
(reload at boot, weekly list refresh) and applies the rules.

Default mode is `count` (dry run: counts what would be blocked). Choose `drop` to block.

## Choosing countries

Codes are ISO 3166-1 alpha-2, e.g. `cn`, `ru`, `br`. The United Kingdom is `gb`, not `uk`.

```bash
geoban countries            # all codes with names
geoban countries korea      # kp  Korea (North) / kr  Korea (South)
```

The list comes from tzdata (`/usr/share/zoneinfo/iso3166.tab`), so it works offline.
The wizard and `apply` reject unknown codes before anything is downloaded.
Not sure which countries to block? Run in `count` mode for a few days and check
`sudo geoban status`, or map the client IPs in your web server log to countries
with a free GeoIP database such as [DB-IP Lite](https://db-ip.com/db/download/ip-to-country-lite).

## Without the wizard

Start from the commented template, which explains every setting:

```bash
sudo install -D -o root -g root -m 600 geoban.conf.example /etc/geoban/geoban.conf
sudo vim /etc/geoban/geoban.conf        # set COUNTRIES, PROTECT, ALLOW, MODE...
```

The main settings:

```bash
COUNTRIES="xx yy zz"     # ISO 3166-1 alpha-2 codes
PROTECT="pl"             # never blockable: your own country
PORTS="all"              # all = every port/protocol (SSH too), or TCP list "80,443"
ALLOW="203.0.113.10"     # never blocked: your IP, monitoring, payment callbacks
MODE="count"             # count = dry run, drop = block
IPV6="no"                # yes = also block IPv6 ranges
```

Then run `sudo bash geoban-setup.sh` and answer "keep it" when it finds the config:
it installs the command and units without asking the questions again.

## Commands

| Command | What it does |
|---|---|
| `sudo geoban apply` | load rules (stored lists, downloads only what is missing), save for boot |
| `sudo geoban apply --refresh` | the same, but download every list again |
| `sudo geoban print` | build and print the ruleset, change nothing |
| `sudo geoban status` | per-country table of blocked (or counted) connections |
| `sudo geoban ips [cc] [--plain]` | list the source IPs that matched (needs `TRACK_IPS="yes"`) |
| `sudo geoban remove` | delete rules and the IP list, disable the units (pause) |
| `geoban countries [name]` | list or search country codes, e.g. `geoban countries korea` |
| `geoban --help` / `--version` | help, installed version |

Country lists are stored in `/var/lib/geoban/lists/` once they have passed all checks.
`apply` reuses lists younger than 7 days, so changing `MODE`, `ALLOW` or `PORTS` takes
about a second, and adding a country downloads only that country. The weekly timer runs
`apply --refresh`. Downloads run four at a time with progress; expect a few seconds to
a few minutes, depending on the number of countries and the download server.

Change settings: `sudo vim /etc/geoban/geoban.conf && sudo geoban apply`.

## Statistics

Every country has its own counter, so you can see which blocks are worth keeping:

```
$ sudo geoban status
geoban is active, mode: drop. New connections that were dropped:

  COUNTRY                           PACKETS      BYTES
  cn  China                           18342     1.1 MB
  ru  Russia                           4211   252.7 KB
  total                               22553     1.4 MB
```

Only new connections are counted (established traffic is accepted first). The
numbers survive `apply` and the weekly refresh; they reset at reboot, `remove` or a
`MODE` change, so "dropped" never includes packets that were only counted.
In `count` mode the same table shows what *would* be dropped.

## IP list

Off by default. Set `TRACK_IPS="yes"` in the config and run `sudo geoban apply`.

```bash
sudo geoban ips              # all source IPs of the last 24 hours, most hits first
sudo geoban ips ru           # one country
sudo geoban ips --plain      # only addresses, for scripts
```

The kernel collects the addresses in sets with a fixed size, and a timer merges them
every 10 minutes into `/var/log/geoban/ips.txt` (root only). It cannot fill the disk:

- one line per address (IPv6: per /64), however many packets it sends
- an address is removed `TRACK_HOURS` (24) after its last packet
- at most `TRACK_MAX` (16384) addresses; the file is replaced, never appended to
- nothing is written when less than 200 MB of disk space is free

When the sets are full, new addresses are not listed until the next save, but blocking
continues. After a crash up to 10 minutes of data is lost; a normal reboot saves first.
Turning tracking off, `remove` and uninstall delete the list. Source addresses of UDP
packets can be forged, so check an address before you act on it. IP addresses are
personal data under the GDPR.

## Update and uninstall

```bash
cd geoban-nft && git pull
sudo bash geoban-setup.sh               # keep the config -> reinstalls command and units
sudo bash geoban-setup.sh --uninstall   # removes rules, command, units, stored lists; keeps the config
```

Manual rollback: `sudo nft delete table inet geoban`.

## Safety

- Refuses to block a country listed in `PROTECT`.
- With a port list, refuses `PORTS` that include the sshd port.
- With `PORTS="all"` SSH is blocked too: put your admin IP in `ALLOW`.
- `ct state established,related` is accepted first, so replies to connections
  the server opens itself (APIs, mirrors, DNS) and already-open sessions survive.
- `ALLOW` addresses are accepted before any block rule.
- The ruleset is validated with `nft -c` and loaded atomically.
- Every list must download completely and contain only valid networks of a plausible
  size. If a download fails (after 3 attempts), the stored copy is used, up to 30 days
  old, with a warning; without one, nothing is changed.
- Some countries have no IPv6 list at ipdeny (e.g. `kp`, `er`). geoban warns and blocks
  only their IPv4 ranges.
- Uses its own table (`inet geoban`), so it does not touch UFW, firewalld, CrowdSec or Docker
  rules. geoban runs first: its drops are final, but `ALLOW` does not open ports in firewalld
  or UFW.
- Config must be root-owned and not group/other writable (it is sourced as shell).

**Before using `drop`:** allow-list your own IP, monitoring, and payment or
shipping callback IPs. Test from outside your network (e.g. phone on mobile data).

## Limits

- Country data is only as accurate as the source; some IPs are misattributed.
- Residential proxy networks use real ISP addresses and can come from any country.
- `IPV6="no"` (default) leaves IPv6 open. If the server has a public IPv6 address,
  set `IPV6="yes"`, otherwise blocked countries can still connect over IPv6.
- Only the host's own traffic (nftables `input` hook) is filtered. Ports published
  by Docker containers go through `forward` and are **not** blocked.

## Data

Lists come from [ipdeny.com](https://www.ipdeny.com/) and are downloaded at run
time, not bundled. Refresh weekly, not constantly, and check their terms of use.

## License

MIT
