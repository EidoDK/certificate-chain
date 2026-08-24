#!/bin/sh
# SPDX-License-Identifier: MIT

##############################################################################
# mesh-health - Friday morning proof that the mesh came back as intended.
#
# Purpose:
# Inspect every SRM mesh node after the 06:00 certificate import and ordered
# reboot sequence, combine uptime with live topology and health information,
# and put one deliberately yellow line per node into the Synology system log.
#
# This job runs at 08:00 on Friday. At that point the useful question is no
# longer whether reboot commands were accepted; it is whether every node is
# online again, attached to the expected parent and showing the expected link.
# An uptime around two hours also confirms the morning's reboot in plain sight.
#
# Roadmap:
#   1. Ask synomeshctl for node IDs, names and uptime counters.
#   2. Convert raw uptime seconds into one readable fixed-width value.
#   3. Ask the stable SYNO.Mesh.Node.List v4 API for live node state.
#   4. Join both views by node ID and derive root, wireless or ethernet links.
#   5. Send one RFC 5424 syslog frame per node through SRM's local socket.
#
# Operational notes:
# Every normal node line is WARNING on purpose. Synology renders warnings yellow,
# making this small weekly report visible inside the surrounding INFO spam. The
# level is a visual highlighter, not a claim that a healthy node is unhealthy.
#
# Collection and parse failures use the same yellow channel but include an
# explicit mesh-health error field. They remain observational findings, so the
# scheduled task still exits 0 after reporting them. HUP, INT and TERM are real
# process interruptions and therefore retain a nonzero exit after cleanup.
#
# The parser intentionally follows this ten-year-old API's established field
# order. It is not trying to become a general JSON parser for a stable private
# interface that already gives us the mesh list in node order.
#
# P.S. The network has had two hours to recover. If a node is still missing now,
#      the yellow line has earned the attention it was designed to steal. :-)
##############################################################################

# TAG becomes the RFC 5424 message ID. Python is addressed by absolute path so
# SRM's minimal root shell and cron environment do not need a command lookup.
# PID-qualified files keep simultaneous manual and scheduled runs separate.

TAG="mesh-health"
PYTHON=${MESH_HEALTH_PYTHON:-/usr/bin/python}

NODEINFO_FILE="/tmp/mesh-health-nodeinfo.$$"
UPTIME_FILE="/tmp/mesh-health-uptime.$$"
STATUS_FILE="/tmp/mesh-health-status.$$"
REPORT_FILE="/tmp/mesh-health-report.$$"

# Remove every intermediate representation on normal exit and on interruption.

cleanup() {
    rm -f "$NODEINFO_FILE" "$UPTIME_FILE" "$STATUS_FILE" "$REPORT_FILE"
}

# POSIX trap 0 owns cleanup. Signal traps exit explicitly so the shell cannot
# resume work after its temporary files have just been removed.

trap cleanup 0
trap 'exit 1' HUP INT TERM

# Send one already-formatted message to SRM's private RFC 5424 syslog socket.
# The standard logger applet writes to a different path on this router and does
# not create the yellow System entries this report is intended to produce.

send_log() {
    priority=$1
    message=$2

    "$PYTHON" - "$TAG" "$priority" "$message" <<'PY'
import socket
import sys
import time

tag = sys.argv[1]
priority = sys.argv[2]
message = sys.argv[3]
host = socket.gethostname() or "localhost"

pri = {
    "user.info": 14,
    "user.warning": 12,
}.get(priority, 14)

# RFC 5424 wants the numeric timezone offset written with a colon.
ts = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime())
ts = ts[:-2] + ":" + ts[-2:]

# Keep Synology's System app name so the line lands beside the INFO traffic we
# want to stand out from. TAG occupies the message-ID field.
frame = "<%d>1 %s %s System - %s - %s\n" % (
    pri,
    ts,
    host,
    tag,
    message,
)

try:
    stream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    stream.connect("/var/run/syslog")
    stream.sendall(frame.encode("utf-8"))
    stream.close()
except Exception as exc:
    sys.stderr.write("mesh-health: syslog write failed: %s\n" % exc)
    sys.exit(1)
PY
}

# Health collection errors deserve the same yellow visibility as node reports.
# If syslog itself is the broken component, stderr is the last honest fallback.

report_failure() {
    failure=$1

    send_log "user.warning" "WARNING mesh-health error=\"$failure\"" ||
        printf 'mesh-health: %s\n' "$failure" >&2
}

# Python is present in SRM at this absolute path. Testing the executable directly
# avoids the unsupported command -v builtin in this old ash implementation.

[ -x "$PYTHON" ] || {
    printf 'mesh-health: required command not executable: %s\n' "$PYTHON" >&2
    exit 0
}

# Capture synomeshctl first instead of piping it directly into awk. POSIX sh has
# no portable pipefail, and the separate step preserves the command's real
# status before the uptime parser gets involved.

if ! /usr/syno/sbin/synomeshctl getnodeinfo > "$NODEINFO_FILE"; then
    report_failure "synomeshctl getnodeinfo failed"
    exit 0
fi

# synomeshctl exposes uptime as seconds. Convert it once and retain only the
# node ID plus the readable value needed by the final report.

if ! awk '
/^[0-9]+:$/ {
    id=$1
    sub(/:$/, "", id)
}
/^[[:space:]]*Name:/ {
    name=$0
    sub(/^[[:space:]]*Name:[[:space:]]*/, "", name)
}
/^[[:space:]]*Uptime:/ {
    seconds=$0
    sub(/^[[:space:]]*Uptime:[[:space:]]*/, "", seconds)

    days=int(seconds/86400)
    hours=int((seconds%86400)/3600)
    minutes=int((seconds%3600)/60)
    secs=seconds%60

    printf "%s|%s|%dd%02dh%02dm%02ds\n", id, name, days, hours, minutes, secs
}
' "$NODEINFO_FILE" > "$UPTIME_FILE"; then
    report_failure "could not parse node uptime"
    exit 0
fi

# The API supplies the live mesh list, including topology, connection type,
# client count and the node health values that synomeshctl does not provide.

if ! /usr/syno/bin/synowebapi --exec \
    api="SYNO.Mesh.Node.List" \
    method="get" \
    version=4 > "$STATUS_FILE" 2>/dev/null; then
    report_failure "SYNO.Mesh.Node.List failed"
    exit 0
fi

# Join the two trusted SRM views by node ID. The first input populates the uptime
# table; the second walks the API's long-established per-node field sequence.

if ! awk -F'|' '
FNR==NR {
    uptime[$1]=$3
    next
}

# The API is pretty-printed one property per line. These two helpers remove the
# JSON key and trailing comma from string and scalar values respectively.

function strval(line) {
    sub(/^[^:]*:[[:space:]]*"/, "", line)
    sub(/",[[:space:]]*$/, "", line)
    return line
}

function numval(line) {
    sub(/^[^:]*:[[:space:]]*/, "", line)
    sub(/,[[:space:]]*$/, "", line)
    return line
}

# Field order is deliberate here. signalstrength is the final consumed property
# for a node and therefore the point where one complete report line is emitted.

/"band"[[:space:]]*:/ {
    band=strval($0)
}
/"connected_devices"[[:space:]]*:/ {
    clients=numval($0)
}
/"is_wireless"[[:space:]]*:/ {
    wireless=numval($0)
}
/"name"[[:space:]]*:/ {
    name=strval($0)
}
/"network_status"[[:space:]]*:/ {
    network=strval($0)
}
/"node_id"[[:space:]]*:/ {
    id=numval($0)
}
/"node_status"[[:space:]]*:/ {
    status=strval($0)
}
/"parent_node_id"[[:space:]]*:/ {
    parent=numval($0)
}
/"signalstrength"[[:space:]]*:/ {
    signal=numval($0)

    if (parent == -1)
        link="root"
    else if (wireless == "true")
        link=band
    else
        link="ethernet"

#    The conventional policy is left here as documentation, not disabled code
#    waiting for repair. All lines remain WARNING because yellow is the feature.
#
#    priority="user.info"
#    level="INFO"
#
#    if (network != "online" || status != "good") {
        priority="user.warning"
        level="WARNING"
#    }

    printf "%s|%s|node=%s name=\"%s\" uptime=%s network=%s status=%s parent=%s link=%s clients=%s signal=%s\n",
        priority, level, id, name, uptime[id], network, status, parent, link, clients, signal
}
' "$UPTIME_FILE" "$STATUS_FILE" > "$REPORT_FILE"; then
    report_failure "could not combine mesh status and uptime"
    exit 0
fi

# A report file separates parsing from delivery. That lets the shell see awk's
# own status and prevents a downstream logger from hiding a parse failure.

send_failed=0

# Send every node even if one socket write fails. There is little value in
# allowing a single lost line to suppress the remaining mesh observations.

while IFS='|' read -r priority level message
do
    send_log "$priority" "$level $message" || send_failed=1
done < "$REPORT_FILE"

# Syslog failure cannot be reported through syslog. Leave it on stderr for the
# scheduled-task log and preserve the health check's observational exit policy.

[ "$send_failed" -eq 0 ] ||
    printf 'mesh-health: one or more syslog writes failed\n' >&2

# The yellow lines are the result. Cron status is intentionally not an alarm.

exit 0
