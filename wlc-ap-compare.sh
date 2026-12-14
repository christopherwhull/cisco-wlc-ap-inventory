#!/bin/bash
#
# wlc-ap-compare.sh
# Compare the newest AP inventory copy for one controller with the most recent
# copy before it, and write a self-contained HTML report (no internet, scripts
# or extra files needed) plus a text version.
#
# Usage:
#   ./wlc-ap-compare.sh <controller-history-dir> [current-run-dir]
#
#   <controller-history-dir>  e.g. ~/wap-inventory/wlc1.example.com
#   [current-run-dir]         a specific run to report on (default: newest)
#
# Writes into the current run directory:
#   report.html   AP count, clients and MISSING APs at the top, then details
#   compare.txt   the same in plain text
#   port-moves.html / port-moves.txt
#                 APs whose switch or switch port (from CDP) changed, keyed
#                 on the AP's wired LAN-port (Ethernet) MAC
#
# Exit codes:
#   0  no changes since the previous copy (or no previous copy yet)
#   1  bad arguments or no usable inventory
#   2  changes found: missing, new, not-registered or changed APs

set -u
umask 027

usage() { sed -n '3,22p' "$0"; }

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ "$1" = "-h" ]; then
    usage
    [ "${1:-}" = "-h" ] && exit 0
    exit 1
fi

HIST="${1%/}"
[ -d "$HIST" ] || { echo "History directory not found: $HIST" >&2; exit 1; }

# Usable runs: timestamped folders holding inventory.tsv and no INCOMPLETE
# marker, oldest to newest (folder names sort by time).
mapfile -t RUNS < <(
    for d in "$HIST"/*/; do
        d="${d%/}"
        [ -f "$d/inventory.tsv" ] && [ ! -f "$d/INCOMPLETE" ] && echo "$d"
    done | sort
)

if [ "${#RUNS[@]}" -eq 0 ]; then
    echo "No complete inventory copies in $HIST" >&2
    exit 1
fi

if [ "$#" -eq 2 ]; then
    CUR="${2%/}"
    [ -f "$CUR/inventory.tsv" ] || { echo "No inventory.tsv in $CUR" >&2; exit 1; }
else
    CUR="${RUNS[${#RUNS[@]}-1]}"
fi

# Previous copy = the newest usable run older than the current one.
PREV=""
for d in "${RUNS[@]}"; do
    [ "$(basename "$d")" \< "$(basename "$CUR")" ] && PREV="$d"
done

WLC="$(basename "$HIST")"
CUR_TIME="$(basename "$CUR")"
PREV_TIME="${PREV:+$(basename "$PREV")}"
CLIENTS_NOW="$(cat "$CUR/clients.txt" 2>/dev/null || echo "n/a")"
CLIENTS_PREV="n/a"
[ -n "$PREV" ] && CLIENTS_PREV="$(cat "$PREV/clients.txt" 2>/dev/null || echo "n/a")"

TXT="$CUR/compare.txt"
HTML="$CUR/report.html"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
# Work out the differences. APs are matched on Ethernet MAC, so a renamed AP
# shows as a change, not as one missing plus one new.
#   MISSING : in the previous copy, not in this one
#   NEW     : in this copy, not in the previous one
#   DOWN    : in this copy, state is not "Registered"
#   CHANGED : same MAC, a field differs (one line per field)
# ---------------------------------------------------------------------------
PREV_INV="$TMP/empty.tsv"
: > "$PREV_INV"
[ -n "$PREV" ] && PREV_INV="$PREV/inventory.tsv"

awk -F'\t' -v OFS='\t' -v have_prev="${PREV:+1}" '
    FNR == 1 { if (++file == 2) { for (i = 1; i <= NF; i++) h[i] = $i; nf = NF }; next }
    file == 1 { old[$2] = $0; next }
    {
        cur[$2] = $0
        if ($6 != "Registered") print "DOWN", $0
        if (!have_prev) next
        if (!($2 in old)) { print "NEW", $0; next }
        split(old[$2], o, "\t")
        for (i = 1; i <= nf; i++)
            if (i != 2 && o[i] != $i) print "CHANGED", $1, $2, h[i], o[i], $i
    }
    END {
        if (!have_prev) exit
        for (m in old) if (!(m in cur)) print "MISSING", old[m]
    }
' "$PREV_INV" "$CUR/inventory.tsv" | sort > "$TMP/diff.tsv"

grep '^MISSING' "$TMP/diff.tsv" | cut -f2- | sort -t$'\t' -k1,1 > "$TMP/missing.tsv"
grep '^NEW'     "$TMP/diff.tsv" | cut -f2- | sort -t$'\t' -k1,1 > "$TMP/new.tsv"
grep '^DOWN'    "$TMP/diff.tsv" | cut -f2- | sort -t$'\t' -k1,1 > "$TMP/down.tsv"
grep '^CHANGED' "$TMP/diff.tsv" | cut -f2- > "$TMP/changed.tsv"

# ---------------------------------------------------------------------------
# Port moves, keyed on the AP's wired LAN-port (Ethernet) MAC so a renamed AP
# is still recognised. A move = the CDP switch or switch port differs from the
# previous copy. An AP that had a CDP neighbour before and none now is
# reported too ("no CDP now"), since that often means it was re-cabled.
# Columns: mac, name now, name before, switch before, port before,
#          switch now, port now, ip now
# ---------------------------------------------------------------------------
awk -F'\t' -v OFS='\t' '
    FNR == 1 { file++; next }
    file == 1 { on[$2] = $1; osw[$2] = $12; opt[$2] = $13; next }
    ($2 in on) && ($12 != osw[$2] || $13 != opt[$2]) && (osw[$2] != "" || opt[$2] != "") {
        print $2, $1, on[$2], osw[$2], opt[$2], ($12 == "" ? "(no CDP now)" : $12), $13, $5
    }
' "$PREV_INV" "$CUR/inventory.tsv" | sort > "$TMP/moves.tsv"
N_MOVES=$(wc -l < "$TMP/moves.tsv")

AP_NOW=$(($(wc -l < "$CUR/inventory.tsv") - 1))
AP_PREV="n/a"
[ -n "$PREV" ] && AP_PREV=$(($(wc -l < "$PREV/inventory.tsv") - 1))
N_MISSING=$(wc -l < "$TMP/missing.tsv")
N_NEW=$(wc -l < "$TMP/new.tsv")
N_DOWN=$(wc -l < "$TMP/down.tsv")
N_CHANGED=$(cut -f2 "$TMP/changed.tsv" | sort -u | grep -c . || true)

delta() {  # "+3", "-1", "0" or "" when there is no previous value
    case "$2" in ''|n/a) echo ""; return ;; esac
    case "$1" in ''|n/a) echo ""; return ;; esac
    local d=$(( $1 - $2 ))
    [ "$d" -gt 0 ] && echo "+$d" || echo "$d"
}
AP_DELTA="$(delta "$AP_NOW" "$AP_PREV")"
CL_DELTA="$(delta "$CLIENTS_NOW" "$CLIENTS_PREV")"

# CleanAir: worst (lowest) AQI across all APs and bands, and APs below 60.
CLEANAIR="$CUR/cleanair-per-ap.tsv"
[ -f "$CLEANAIR" ] || : > "$TMP/no-cleanair.tsv"
[ -f "$CLEANAIR" ] || CLEANAIR="$TMP/no-cleanair.tsv"
AQ_POOR=60
read -r WORST_AQ WORST_AQ_AP <<EOF_AQ
$(awk -F'\t' '{ for (i = 2; i <= 4; i++) if ($i ~ /^[0-9]+$/ && (w == "" || $i + 0 < w + 0)) { w = $i; a = $1 } }
              END { print (w == "" ? "n/a" : w), a }' "$CLEANAIR")
EOF_AQ
N_POOR_AQ=$(awk -F'\t' -v t="$AQ_POOR" '{ for (i = 2; i <= 4; i++) if ($i ~ /^[0-9]+$/ && $i + 0 < t) { n++; break } } END { print n + 0 }' "$CLEANAIR")

STATUS="OK"
RC=0
if [ "$N_MISSING" -gt 0 ] || [ "$N_DOWN" -gt 0 ] || [ "$N_NEW" -gt 0 ] || [ "$N_CHANGED" -gt 0 ]; then
    STATUS="CHANGES"
    RC=2
fi
[ "$N_MISSING" -gt 0 ] && STATUS="APs MISSING"

# ---------------------------------------------------------------------------
# Text report
# ---------------------------------------------------------------------------
{
    echo "Cisco 9800 AP inventory check: $WLC"
    echo "This copy     : $CUR_TIME"
    echo "Compared with : ${PREV_TIME:-none (first copy)}"
    echo "Status        : $STATUS"
    echo
    echo "APs           : $AP_NOW (previous ${AP_PREV}${AP_DELTA:+, $AP_DELTA})"
    echo "Clients       : $CLIENTS_NOW (previous ${CLIENTS_PREV}${CL_DELTA:+, $CL_DELTA})"
    echo "Missing APs   : $N_MISSING"
    echo "Port moves    : $N_MOVES (details: port-moves.txt / port-moves.html)"
    echo "Worst air quality (CleanAir AQI): $WORST_AQ${WORST_AQ_AP:+ on $WORST_AQ_AP}; APs below $AQ_POOR: $N_POOR_AQ"
    echo
    if [ "$N_MISSING" -gt 0 ]; then
        echo "MISSING APs (in previous copy, gone now):"
        awk -F'\t' '{ printf "  %-28s %-16s %-20s %-15s %s\n", $1, $2, $3, $5, $7 }' "$TMP/missing.tsv"
        echo
    fi
    echo "Not registered: $N_DOWN"
    awk -F'\t' '{ printf "  %-28s %-16s state=%s\n", $1, $2, $6 }' "$TMP/down.tsv"
    echo "New APs       : $N_NEW"
    awk -F'\t' '{ printf "  %-28s %-16s %-20s %s\n", $1, $2, $3, $5 }' "$TMP/new.tsv"
    echo "Changed APs   : $N_CHANGED"
    awk -F'\t' '{ printf "  %-28s %-16s %s: %s -> %s\n", $1, $2, $3, $4, $5 }' "$TMP/changed.tsv"
} > "$TXT"

# ---------------------------------------------------------------------------
# HTML report: one file, inline CSS, no scripts or external links.
# ---------------------------------------------------------------------------
esc() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }
e() { printf '%s' "$1" | esc; }

# tsv_rows <file> <col>... : print <tr> rows for the given 1-based columns
tsv_rows() {
    local f="$1"; shift
    esc < "$f" | awk -F'\t' -v cols="$*" '
        BEGIN { n = split(cols, c, " ") }
        { printf "<tr>"; for (i = 1; i <= n; i++) printf "<td>%s</td>", $c[i]; print "</tr>" }'
}

{
cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AP inventory - $(e "$WLC") - $(e "$CUR_TIME")</title>
<style>
body { margin: 0; color: #1f2328; background: #fff; font: 15px/1.5 "Segoe UI", Calibri, Arial, sans-serif; }
.wrap { max-width: 1200px; margin: 0 auto; padding: 24px; }
h1 { margin: 0 0 4px; color: #1f3864; font-size: 1.6rem; }
h2 { margin: 28px 0 8px; color: #1f3864; font-size: 1.2rem; border-bottom: 1px solid #d1d9e0; padding-bottom: 4px; }
.meta { color: #59636e; margin: 0 0 16px; }
.cards { display: flex; flex-wrap: wrap; gap: 12px; margin: 16px 0; }
.card { flex: 1 1 200px; border: 1px solid #d1d9e0; border-radius: 8px; padding: 12px 16px; background: #f6f8fa; }
.card .label { color: #59636e; font-size: 0.85rem; text-transform: uppercase; letter-spacing: 0.04em; }
.card .value { font-size: 2rem; font-weight: 700; line-height: 1.2; }
.card .sub { color: #59636e; font-size: 0.85rem; }
.card.bad { background: #fdecea; border-color: #d93025; }
.card.bad .value { color: #b3261e; }
.card.good .value { color: #1a7f37; }
.status { display: inline-block; padding: 2px 10px; border-radius: 12px; font-weight: 700; font-size: 0.85rem; }
.status.ok { background: #dafbe1; color: #1a7f37; }
.status.warn { background: #fff8c5; color: #7d4e00; }
.status.bad { background: #fdecea; color: #b3261e; }
table { width: 100%; border-collapse: collapse; margin: 8px 0 4px; font-size: 0.9rem; }
th, td { text-align: left; padding: 6px 8px; border: 1px solid #d1d9e0; vertical-align: top; }
th { background: #f6f8fa; position: sticky; top: 0; }
tr:nth-child(even) td { background: #fbfcfd; }
.missing th { background: #fdecea; }
.none { color: #59636e; font-style: italic; }
td.poor { background: #fdecea !important; color: #b3261e; font-weight: 700; }
td.num { text-align: right; }
footer { margin-top: 32px; color: #59636e; font-size: 0.8rem; }
@media print { th { position: static; } .wrap { padding: 0; } }
</style>
</head>
<body>
<div class="wrap">
<h1>AP inventory check: $(e "$WLC")</h1>
EOF

    case "$STATUS" in
        OK) CLS=ok ;; "APs MISSING") CLS=bad ;; *) CLS=warn ;;
    esac
    printf '<p class="meta">Collected %s &middot; compared with %s &middot; <span class="status %s">%s</span></p>\n' \
        "$(e "$CUR_TIME")" "$(e "${PREV_TIME:-no previous copy (first run)}")" "$CLS" "$(e "$STATUS")"

    # --- Top: AP count, clients, missing count -----------------------------
    MCLS="good"; [ "$N_MISSING" -gt 0 ] && MCLS="bad"
    cat <<EOF
<div class="cards">
  <div class="card"><div class="label">Wireless APs</div><div class="value">$AP_NOW</div>
    <div class="sub">previous: $(e "$AP_PREV")${AP_DELTA:+ ($AP_DELTA)}</div></div>
  <div class="card"><div class="label">Clients</div><div class="value">$(e "$CLIENTS_NOW")</div>
    <div class="sub">previous: $(e "$CLIENTS_PREV")${CL_DELTA:+ ($CL_DELTA)}</div></div>
  <div class="card $MCLS"><div class="label">Missing APs</div><div class="value">$N_MISSING</div>
    <div class="sub">in previous copy, gone now</div></div>
  <div class="card $( [ "$N_DOWN" -gt 0 ] && echo bad || echo good )"><div class="label">Not registered</div><div class="value">$N_DOWN</div>
    <div class="sub">listed but not Registered</div></div>
  <div class="card $( [ "$N_MOVES" -gt 0 ] && echo bad || echo good )"><div class="label">Port moves</div><div class="value">$N_MOVES</div>
    <div class="sub"><a href="port-moves.html">port-move report</a></div></div>
  <div class="card $( [ "$N_POOR_AQ" -gt 0 ] && echo bad || echo good )"><div class="label">Worst air quality</div><div class="value">$(e "$WORST_AQ")</div>
    <div class="sub">$( [ -n "$WORST_AQ_AP" ] && e "$WORST_AQ_AP" || echo "no CleanAir data" ) &middot; $N_POOR_AQ AP(s) below $AQ_POOR</div></div>
</div>
EOF

    echo '<h2>Missing APs</h2>'
    if [ -z "$PREV" ]; then
        echo '<p class="none">No previous copy to compare with yet. Run again tomorrow.</p>'
    elif [ "$N_MISSING" -eq 0 ]; then
        echo '<p class="none">None. Every AP from the previous copy is still present.</p>'
    else
        echo '<table class="missing"><tr><th>AP name</th><th>Ethernet MAC</th><th>Model</th><th>Serial</th><th>Last IP</th><th>Location</th><th>Site tag</th><th>Switch</th><th>Port</th></tr>'
        tsv_rows "$TMP/missing.tsv" 1 2 3 4 5 7 9 12 13
        echo '</table>'
    fi

    echo '<h2>Not registered</h2>'
    if [ "$N_DOWN" -eq 0 ]; then
        echo '<p class="none">None.</p>'
    else
        echo '<table class="missing"><tr><th>AP name</th><th>Ethernet MAC</th><th>State</th><th>Model</th><th>IP</th><th>Location</th></tr>'
        tsv_rows "$TMP/down.tsv" 1 2 6 3 5 7
        echo '</table>'
    fi

    echo '<h2>New APs</h2>'
    if [ "$N_NEW" -eq 0 ]; then
        echo '<p class="none">None.</p>'
    else
        echo '<table><tr><th>AP name</th><th>Ethernet MAC</th><th>Model</th><th>Serial</th><th>IP</th><th>Location</th><th>Site tag</th></tr>'
        tsv_rows "$TMP/new.tsv" 1 2 3 4 5 7 9
        echo '</table>'
    fi

    echo '<h2>Changed APs</h2>'
    if [ "$N_CHANGED" -eq 0 ]; then
        echo '<p class="none">None.</p>'
    else
        echo '<table><tr><th>AP name</th><th>Ethernet MAC</th><th>Field</th><th>Before</th><th>Now</th></tr>'
        tsv_rows "$TMP/changed.tsv" 1 2 3 4 5
        echo '</table>'
    fi

    # --- Full inventory with clients per AP --------------------------------
    CLIENTS_PER_AP="$CUR/clients-per-ap.tsv"
    if [ ! -s "$CLIENTS_PER_AP" ]; then
        CLIENTS_PER_AP="$TMP/no-clients.tsv"
        printf '\t0\n' > "$CLIENTS_PER_AP"   # placeholder row so the awk join still works
    fi
    echo "<h2>All APs ($AP_NOW)</h2>"
    echo '<table><tr><th>AP name</th><th>Clients</th><th>AQ 2.4</th><th>AQ 5</th><th>AQ 6</th><th>Interferers</th><th>State</th><th>Model</th><th>Serial</th><th>Ethernet MAC</th><th>IP</th><th>Location</th><th>Site tag</th><th>Policy tag</th><th>RF tag</th><th>Switch</th><th>Port</th></tr>'
    awk -F'\t' -v OFS='\t' '
        FILENAME == ARGV[1] { c[$1] = $2; next }
        FILENAME == ARGV[2] { a24[$1] = $2; a5[$1] = $3; a6[$1] = $4; it[$1] = $5; next }
        FNR == 1 { next }
        { print $1, (($1 in c) ? c[$1] : 0), a24[$1], a5[$1], a6[$1], it[$1], $6, $3, $4, $2, $5, $7, $9, $10, $11, $12, $13 }
    ' "$CLIENTS_PER_AP" "$CLEANAIR" "$CUR/inventory.tsv" | sort -t$'\t' -k1,1 > "$TMP/all.tsv"
    # AQ cells below the threshold are highlighted
    esc < "$TMP/all.tsv" | awk -F'\t' -v t="$AQ_POOR" '{
        printf "<tr>"
        for (i = 1; i <= NF; i++) {
            cls = ""
            if (i >= 2 && i <= 6) cls = "num"
            if (i >= 3 && i <= 5 && $i ~ /^[0-9]+$/ && $i + 0 < t) cls = "num poor"
            printf "<td%s>%s</td>", (cls ? " class=\"" cls "\"" : ""), $i
        }
        print "</tr>"
    }'
    echo '</table>'
    printf '<p class="none">AQ = CleanAir Air Quality Index, lowest radio per band (100 = clean; below %s highlighted). Interferers = non-Wi-Fi interferers seen, all bands. Raw CleanAir and RRM (auto-rf) output is in raw/.</p>\n' "$AQ_POOR"

    printf '<footer>Generated %s by wlc-ap-compare.sh from %s</footer>\n' \
        "$(e "$(date '+%F %T %Z')")" "$(e "$CUR")"
    echo '</div></body></html>'
} > "$HTML"

# ---------------------------------------------------------------------------
# Port-move report (text and standalone HTML)
# ---------------------------------------------------------------------------
MOVES_TXT="$CUR/port-moves.txt"
MOVES_HTML="$CUR/port-moves.html"
{
    echo "AP port moves: $WLC"
    echo "This copy     : $CUR_TIME"
    echo "Compared with : ${PREV_TIME:-none (first copy)}"
    echo "Key           : AP wired LAN-port (Ethernet) MAC"
    echo "Moves         : $N_MOVES"
    echo
    awk -F'\t' '{
        name = $2; if ($3 != $2) name = $2 " (was " $3 ")"
        printf "%-16s %-40s %s %s -> %s %s  ip %s\n", $1, name, $4, $5, $6, $7, $8
    }' "$TMP/moves.tsv"
} > "$MOVES_TXT"

{
cat <<EOF_HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AP port moves - $(e "$WLC") - $(e "$CUR_TIME")</title>
<style>
body { margin: 0; color: #1f2328; background: #fff; font: 15px/1.5 "Segoe UI", Calibri, Arial, sans-serif; }
.wrap { max-width: 1200px; margin: 0 auto; padding: 24px; }
h1 { margin: 0 0 4px; color: #1f3864; font-size: 1.6rem; }
.meta { color: #59636e; margin: 0 0 16px; }
.count { font-size: 2rem; font-weight: 700; }
table { width: 100%; border-collapse: collapse; margin: 8px 0; font-size: 0.9rem; }
th, td { text-align: left; padding: 6px 8px; border: 1px solid #d1d9e0; vertical-align: top; }
th { background: #f6f8fa; }
th.grp { text-align: center; background: #eaeef2; }
td.mac { font-family: Consolas, Menlo, monospace; font-weight: 700; }
td.old { color: #59636e; }
td.new { color: #1f3864; font-weight: 700; }
.none { color: #59636e; font-style: italic; }
footer { margin-top: 32px; color: #59636e; font-size: 0.8rem; }
</style>
</head>
<body>
<div class="wrap">
<h1>AP port moves: $(e "$WLC")</h1>
<p class="meta">Collected $(e "$CUR_TIME") &middot; compared with $(e "${PREV_TIME:-no previous copy (first run)}") &middot; keyed on the AP's wired LAN-port (Ethernet) MAC &middot; <a href="report.html">back to AP inventory report</a></p>
<p><span class="count">$N_MOVES</span> AP(s) moved switch or switch port</p>
EOF_HTML
    if [ -z "$PREV" ]; then
        echo '<p class="none">No previous copy to compare with yet.</p>'
    elif [ "$N_MOVES" -eq 0 ]; then
        echo '<p class="none">No AP changed switch or switch port.</p>'
    else
        echo '<table>'
        echo '<tr><th rowspan="2">AP LAN MAC</th><th rowspan="2">AP name</th><th colspan="2" class="grp">Before</th><th colspan="2" class="grp">Now</th><th rowspan="2">AP IP</th></tr>'
        echo '<tr><th>Switch</th><th>Port</th><th>Switch</th><th>Port</th></tr>'
        esc < "$TMP/moves.tsv" | awk -F'\t' '{
            name = $2; if ($3 != $2) name = $2 "<br><small>was " $3 "</small>"
            printf "<tr><td class=\"mac\">%s</td><td>%s</td><td class=\"old\">%s</td><td class=\"old\">%s</td><td class=\"new\">%s</td><td class=\"new\">%s</td><td>%s</td></tr>\n", $1, name, $4, $5, $6, $7, $8
        }'
        echo '</table>'
    fi
    echo '<p class="none">Switch and port come from CDP (show ap cdp neighbors). An AP with no CDP neighbour now shows &quot;(no CDP now)&quot;.</p>'
    printf '<footer>Generated %s by wlc-ap-compare.sh from %s</footer>\n' "$(e "$(date '+%F %T %Z')")" "$(e "$CUR")"
    echo '</div></body></html>'
} > "$MOVES_HTML"

echo "[$WLC] $STATUS: $AP_NOW AP(s), ${CLIENTS_NOW} client(s), $N_MISSING missing, $N_DOWN not registered, $N_NEW new, $N_CHANGED changed, $N_MOVES port move(s)"
echo "[$WLC] Port moves: $N_MOVES  ($MOVES_HTML)"
echo "[$WLC] Report: $HTML"
exit "$RC"
