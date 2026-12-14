#!/bin/bash
#
# wlc-ap-inventory.sh
# Daily access point inventory check for Cisco Catalyst 9800 wireless
# controllers. Collects the AP inventory from each controller over SSH
# (read-only show commands), saves it as a dated history copy, then compares
# it with the most recent previous copy using wlc-ap-compare.sh.
#
# Usage:
#   ./wlc-ap-inventory.sh [options] [wlc1 wlc2 ...]
#
# Options:
#   -o <directory>  History directory (default: ~/wap-inventory)
#   -u <username>   SSH username (default: current user)
#   -p <port>       SSH port (default: 22)
#   -f <file>       Read controller hostnames from a file (one per line)
#   -n              Collect only; skip the comparison
#   -h              Show help
#
# SSH must work without a password prompt (key or agent): BatchMode is on.
#
# Exit codes:
#   0  collected; no inventory changes since the last copy (or no last copy)
#   1  bad options, ssh missing, or a controller could not be collected
#   2  collected; inventory changed since the last copy (see the compare report)

set -u
umask 027

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
COMPARE="${SCRIPT_DIR}/wlc-ap-compare.sh"

HISTORY_BASE="${HOME}/wap-inventory"
SSH_USER=""
SSH_PORT="22"
WLC_FILE=""
DO_COMPARE=1

usage() {
    sed -n '3,26p' "$0"
}

while getopts ":o:u:p:f:nh" opt; do
    case "$opt" in
        o) HISTORY_BASE="$OPTARG" ;;
        u) SSH_USER="$OPTARG" ;;
        p) SSH_PORT="$OPTARG" ;;
        f) WLC_FILE="$OPTARG" ;;
        n) DO_COMPARE=0 ;;
        h) usage; exit 0 ;;
        :)  echo "Missing value for option: -$OPTARG" >&2; usage >&2; exit 1 ;;
        \?) echo "Unknown option: -$OPTARG" >&2; usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

TARGETS=("$@")

# Controller list file: one host per line; blank lines and # comments ignored.
if [ -n "$WLC_FILE" ]; then
    if [ ! -r "$WLC_FILE" ]; then
        echo "Cannot read controller list file: $WLC_FILE" >&2
        exit 1
    fi
    while IFS= read -r LINE || [ -n "$LINE" ]; do
        LINE="$(printf '%s' "$LINE" | sed 's/[[:space:]]*#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$LINE" ] && TARGETS+=("$LINE")
    done < "$WLC_FILE"
fi

if [ "${#TARGETS[@]}" -lt 1 ]; then
    echo "At least one wireless controller is required (arguments or -f <file>)." >&2
    usage >&2
    exit 1
fi

command -v ssh >/dev/null 2>&1 || { echo "ssh is required but was not found in PATH." >&2; exit 1; }
if [ "$DO_COMPARE" -eq 1 ] && [ ! -x "$COMPARE" ] && [ ! -f "$COMPARE" ]; then
    echo "Compare helper not found next to this script: $COMPARE" >&2
    exit 1
fi

# Read-only commands. Each IOS-XE SSH exec session runs exactly one command
# (IOS-XE does not accept "cmd1; cmd2"), so each one is its own connection.
# Exec-mode SSH output is not paged, so "terminal length 0" is not needed.
COMMANDS="
show clock
show version
show wireless summary
show ap summary
show ap tag summary
show ap cdp neighbors
show ap uptime
show ap config general
show wireless client summary
show ap dot11 24ghz cleanair air-quality summary
show ap dot11 5ghz cleanair air-quality summary
show ap dot11 6ghz cleanair air-quality summary
show ap dot11 24ghz cleanair device type all
show ap dot11 5ghz cleanair device type all
show ap dot11 6ghz cleanair device type all
show ap dot11 24ghz cleanair config
show ap dot11 5ghz cleanair config
show ap dot11 6ghz cleanair config
show ap auto-rf dot11 24ghz
show ap auto-rf dot11 5ghz
show ap auto-rf dot11 6ghz
"

run_cmd() {
    local host="$1" command="$2" dest="$3"
    local target="$host"
    [ -n "$SSH_USER" ] && target="${SSH_USER}@${host}"
    ssh -T -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=15 \
        "$target" "$command" > "$dest" 2>&1
}

# ---------------------------------------------------------------------------
# parse_columns <file> <header-match> <label>...
# 9800 "show ap ..." tables are fixed-width. Rather than split on spaces (AP
# locations contain spaces, and column sets differ between releases), find the
# header line, note where each wanted column label starts, and cut every data
# row at those positions. Prints one tab-separated line per row, in the order
# the labels were given; a label not found in the header gives an empty field.
# ---------------------------------------------------------------------------
parse_columns() {
    local file="$1" match="$2"
    shift 2
    awk -v match_re="$match" -v labels="$(printf '%s\n' "$@")" '
        function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
        BEGIN { n = split(labels, want, "\n"); if (want[n] == "") n-- }
        !hdr && $0 ~ match_re {
            hdr = 1
            # start column of every label present in the header
            m = 0
            for (i = 1; i <= n; i++) {
                p = index($0, want[i]); pos[i] = p
                if (p > 0) { m++; starts[m] = p }
            }
            # sort header start positions so each column ends where the next begins
            for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++)
                if (starts[j] < starts[i]) { t = starts[i]; starts[i] = starts[j]; starts[j] = t }
            # columns not asked for also bound the wanted ones: record every
            # header word start (a run of 2+ spaces separates columns)
            line = $0; off = 0; k = 0
            while (match(line, /[^ ]+( [^ ]+)*/)) {
                k++; colstart[k] = off + RSTART
                off += RSTART + RLENGTH - 1; line = substr(line, RSTART + RLENGTH)
            }
            ncol = k
            next
        }
        hdr && /^-+$/ { next }
        hdr && NF == 0 { if (seen) exit; next }
        hdr {
            seen = 1
            out = ""
            for (i = 1; i <= n; i++) {
                v = ""
                if (pos[i] > 0) {
                    # end = start of the next header column after this one
                    e = 0
                    for (c = 1; c <= ncol; c++) if (colstart[c] > pos[i]) { e = colstart[c]; break }
                    v = (e > 0) ? substr($0, pos[i], e - pos[i]) : substr($0, pos[i])
                }
                out = out (i > 1 ? "\t" : "") trim(v)
            }
            print out
        }
    ' "$file"
}

STAMP="$(date '+%Y%m%d-%H%M%S')"
OVERALL=0

for WLC in "${TARGETS[@]}"; do
    SAFE_WLC="$(printf '%s' "$WLC" | tr '/:*?\"<>|\\' '___________')"
    WLC_HIST="${HISTORY_BASE}/${SAFE_WLC}"
    RUN_DIR="${WLC_HIST}/${STAMP}"
    RAW_DIR="${RUN_DIR}/raw"
    mkdir -p "$RAW_DIR" || { echo "Cannot create $RAW_DIR" >&2; exit 1; }

    echo "[$WLC] Collecting AP inventory..."
    FAILED=0
    while IFS= read -r COMMAND; do
        [ -n "$COMMAND" ] || continue
        LABEL="$(printf '%s' "$COMMAND" | sed 's/[^A-Za-z0-9_.-]/_/g')"
        if ! run_cmd "$WLC" "$COMMAND" "${RAW_DIR}/${LABEL}.txt"; then
            echo "[$WLC] FAILED: $COMMAND" >&2
            FAILED=$((FAILED + 1))
        fi
    done <<EOF
$COMMANDS
EOF

    # Without "show ap summary" there is no inventory to save or compare.
    if ! grep -q 'Ethernet MAC' "${RAW_DIR}/show_ap_summary.txt" 2>/dev/null; then
        echo "[$WLC] ERROR: 'show ap summary' returned no AP table; see ${RAW_DIR}" >&2
        echo "incomplete: show ap summary failed" > "${RUN_DIR}/INCOMPLETE"
        OVERALL=1
        continue
    fi

    # --- Build inventory.tsv, one row per AP, keyed by Ethernet MAC --------
    parse_columns "${RAW_DIR}/show_ap_summary.txt" 'AP Name.*Ethernet MAC' \
        "AP Name" "AP Model" "Ethernet MAC" "IP Address" "State" "Location" "Country" \
        > "${RUN_DIR}/.summary.tsv"
    # "Country" is "CC" on newer releases; fill it from there if needed
    parse_columns "${RAW_DIR}/show_ap_summary.txt" 'AP Name.*Ethernet MAC' "CC" \
        > "${RUN_DIR}/.cc.tsv"
    parse_columns "${RAW_DIR}/show_ap_tag_summary.txt" 'AP Name.*Site Tag' \
        "AP Name" "Site Tag Name" "Policy Tag Name" "RF Tag Name" \
        > "${RUN_DIR}/.tags.tsv" 2>/dev/null
    parse_columns "${RAW_DIR}/show_ap_cdp_neighbors.txt" 'AP Name.*Neighbor' \
        "AP Name" "Neighbor Name" "Neighbor Port" \
        > "${RUN_DIR}/.cdp.tsv" 2>/dev/null
    # Serial numbers come from the per-AP blocks of "show ap config general"
    awk -F':' '
        /^Cisco AP Name/      { name = $2; gsub(/^[ \t]+|[ \t\r]+$/, "", name) }
        /^AP Serial Number/   { s = $2; gsub(/^[ \t]+|[ \t\r]+$/, "", s); if (name != "") print name "\t" s }
    ' "${RAW_DIR}/show_ap_config_general.txt" > "${RUN_DIR}/.serial.tsv" 2>/dev/null

    {
        printf 'ap_name\tethernet_mac\tmodel\tserial\tip_address\tstate\tlocation\tcountry\tsite_tag\tpolicy_tag\trf_tag\tcdp_neighbor\tcdp_port\n'
        awk -F'\t' -v OFS='\t' '
            FILENAME ~ /\.cc\.tsv$/     { cc[FNR] = $1; next }
            FILENAME ~ /\.tags\.tsv$/   { site[$1] = $2; pol[$1] = $3; rf[$1] = $4; next }
            FILENAME ~ /\.cdp\.tsv$/    { nb[$1] = $2; port[$1] = $3; next }
            FILENAME ~ /\.serial\.tsv$/ { ser[$1] = $2; next }
            {
                country = ($7 != "") ? $7 : cc[FNR]
                print $1, tolower($3), $2, ser[$1], $4, $5, $6, country,
                      site[$1], pol[$1], rf[$1], nb[$1], port[$1]
            }
        ' "${RUN_DIR}/.cc.tsv" "${RUN_DIR}/.tags.tsv" "${RUN_DIR}/.cdp.tsv" \
          "${RUN_DIR}/.serial.tsv" "${RUN_DIR}/.summary.tsv" | sort -t$'\t' -k2,2
    } > "${RUN_DIR}/inventory.tsv"
    rm -f "${RUN_DIR}"/.*.tsv

    # --- Clients: total, and per AP (kept apart from inventory.tsv so that
    # normal client movement doesn't show up as an inventory change) ---------
    CLIENT_FILE="${RAW_DIR}/show_wireless_client_summary.txt"
    CLIENTS="$(sed -n 's/^Number of Clients[^0-9]*\([0-9][0-9]*\).*/\1/p' "$CLIENT_FILE" 2>/dev/null | head -1)"
    parse_columns "$CLIENT_FILE" 'MAC Address.*AP Name' "AP Name" 2>/dev/null \
        | awk 'NF { n[$0]++ } END { for (a in n) print a "\t" n[a] }' | sort > "${RUN_DIR}/clients-per-ap.tsv"
    if [ -z "$CLIENTS" ]; then
        CLIENTS="$(awk -F'\t' '{ t += $2 } END { print t + 0 }' "${RUN_DIR}/clients-per-ap.tsv")"
    fi
    echo "$CLIENTS" > "${RUN_DIR}/clients.txt"

    # --- CleanAir air quality per AP: minimum AQI per band (100 = clean) and
    # the number of interferers summed across bands. Like clients, this moves
    # constantly, so it is kept out of inventory.tsv and never counts as an
    # inventory change. Bands an AP or release doesn't support stay blank. ---
    for BAND in 24ghz 5ghz 6ghz; do
        parse_columns "${RAW_DIR}/show_ap_dot11_${BAND}_cleanair_air-quality_summary.txt" \
            'AP Name.*Min AQ' "AP Name" "Min AQ" "Interferers" 2>/dev/null \
            | awk -F'\t' -v b="$BAND" -v OFS='\t' 'NF && $1 != "" { print b, $0 }'
    done | awk -F'\t' -v OFS='\t' '
        {
            ap = $2; seen[ap] = 1
            # an AP can list several radios per band: keep the worst (lowest) AQ
            if ($3 ~ /^[0-9]+$/ && (!((ap, $1) in aq) || $3 + 0 < aq[ap, $1] + 0)) aq[ap, $1] = $3
            if ($4 ~ /^[0-9]+$/) intf[ap] += $4
        }
        END {
            for (ap in seen)
                print ap, aq[ap, "24ghz"], aq[ap, "5ghz"], aq[ap, "6ghz"], intf[ap] + 0
        }' | sort > "${RUN_DIR}/cleanair-per-ap.tsv"

    AP_COUNT=$(($(wc -l < "${RUN_DIR}/inventory.tsv") - 1))
    NOT_REG=$(awk -F'\t' 'NR > 1 && $6 !~ /^Registered$/' "${RUN_DIR}/inventory.tsv" | wc -l)
    {
        echo "Cisco 9800 AP inventory"
        echo "Controller : $WLC"
        echo "Collected  : $(date '+%F %T %Z')"
        echo "APs        : $AP_COUNT"
        echo "Not registered : $NOT_REG"
        echo "Clients    : $CLIENTS"
        [ "$FAILED" -gt 0 ] && echo "Commands failed: $FAILED (see raw/)"
    } > "${RUN_DIR}/summary.txt"
    echo "[$WLC] $AP_COUNT AP(s), $NOT_REG not registered, $CLIENTS client(s). Saved: $RUN_DIR"
    [ "$FAILED" -gt 0 ] && OVERALL=1

    # --- Compare with the most recent previous copy ------------------------
    if [ "$DO_COMPARE" -eq 1 ]; then
        bash "$COMPARE" "$WLC_HIST"
        RC=$?
        if [ "$RC" -eq 2 ] && [ "$OVERALL" -eq 0 ]; then
            OVERALL=2
        elif [ "$RC" -eq 1 ]; then
            OVERALL=1
        fi
    fi
done

exit "$OVERALL"
