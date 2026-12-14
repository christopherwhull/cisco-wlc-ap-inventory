# cisco-wlc-ap-inventory

Daily access point inventory check for **Cisco Catalyst 9800** wireless controllers, run by hand once a day. It collects the AP inventory over SSH (read-only `show` commands), saves a dated history copy, and compares it with the most recent previous copy.

The result is a single, self-contained HTML report (no internet, scripts or extra files needed) with these at the top:

- **Wireless AP count**, with the change since the last copy
- **Number of clients**, with the change since the last copy
- **Missing APs**: in the last copy, gone now
- **Not registered**, **port moves** and **worst CleanAir air quality**

Then new APs, changed APs, and a per-AP table with clients, CleanAir air quality per band, interferers, model, serial, IP, location, tags, and switch/port.

A separate **port-move report** lists APs whose switch or switch port changed, keyed on the AP's wired LAN-port (Ethernet) MAC, so a renamed AP is still recognised.

Full documentation: https://christopherwhull.github.io/cisco-wlc-ap-inventory/

## Requirements

- Bash, awk and `ssh` on a management workstation or Linux host
- SSH to each 9800 without a password prompt (key or agent; the scripts use `BatchMode=yes`)
- A read-only (privilege 1 or monitor) login on the controller is enough

## Usage

```bash
./wlc-ap-inventory.sh wlc1.example.com
./wlc-ap-inventory.sh -f wlc-controllers.txt      # list from solarwinds-node-export
./wlc-ap-inventory.sh -u netops -o /data/wap-inventory -f wlc-controllers.txt
```

| Option | Meaning | Default |
|---|---|---|
| `-o <dir>` | History folder | `~/wap-inventory` |
| `-u <user>` | SSH user | current user |
| `-p <port>` | SSH port | `22` |
| `-f <file>` | Controller list, one per line, `#` comments | |
| `-n` | Collect only, skip the comparison | |
| `-h` | Help | |

To re-run the comparison on its own (for example after deleting a bad copy):

```bash
./wlc-ap-compare.sh ~/wap-inventory/wlc1.example.com
```

## Output

```
~/wap-inventory/<controller>/<YYYYMMDD-HHMMSS>/
    report.html          main report: counts, missing APs, all APs
    port-moves.html      AP port moves, keyed on LAN MAC
    compare.txt          main report as text
    port-moves.txt       port moves as text
    inventory.tsv        one row per AP (the copy that is compared)
    clients-per-ap.tsv   clients per AP
    cleanair-per-ap.tsv  CleanAir AQI per band and interferers per AP
    summary.txt          counts for this copy
    raw/                 the output of every command
```

"Most recent history copy" = the newest earlier folder for the same controller that completed. A run where `show ap summary` failed is marked `INCOMPLETE` and is never used for comparison.

## What is compared

APs are matched on their wired LAN-port (Ethernet) MAC.

| Result | Meaning |
|---|---|
| Missing | In the previous copy, not in this one |
| New | In this copy, not in the previous one |
| Not registered | Present, but state is not `Registered` |
| Changed | Same MAC, but name, model, serial, IP, state, location, country, tags, switch or port changed |
| Port move | CDP switch or switch port changed (also listed under Changed) |

Clients and CleanAir readings change all the time, so they are shown but never count as inventory changes.

## Commands sent (all read-only)

`show clock`, `show version`, `show wireless summary`, `show ap summary`, `show ap tag summary`, `show ap cdp neighbors`, `show ap uptime`, `show ap config general`, `show wireless client summary`, and for each band (2.4, 5, 6 GHz): `show ap dot11 <band> cleanair air-quality summary`, `... cleanair device type all`, `... cleanair config`, `show ap auto-rf dot11 <band>`.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Collected; no changes since the last copy (or first copy) |
| 1 | Bad options, ssh missing, or a controller could not be collected |
| 2 | Collected; something changed (missing, new, not registered, changed or moved APs) |

## First run on your network

The parsers were built from the 9800's documented output formats and tested with sample output, not a live controller. On the first real run, compare `raw/show_ap_summary.txt` with `inventory.tsv`. If columns don't line up on your release, send the raw file.

## Related projects

See [`project.json`](project.json). Controller lists come from [solarwinds-node-export](https://github.com/christopherwhull/solarwinds-node-export); the switch side of a port move is covered by [cisco-switch-precheck](https://github.com/christopherwhull/cisco-switch-precheck).
