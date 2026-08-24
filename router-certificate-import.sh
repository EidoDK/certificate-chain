#!/bin/sh
# SPDX-License-Identifier: MIT

##############################################################################
# router-certificate-import.sh - finish the weekly certificate handoff.
#
# Purpose:
# Import the primary certificate staged by certificate-chain.sh, preserve the
# router's previous certificate, archive the consumed input and finish the
# maintenance window with an orderly mesh and main-router reboot sequence.
#
# The NAS side runs at 04:45 and writes one known certificate set to Incoming.
# This router-side job runs at 06:00. Incoming is therefore a small filesystem
# handoff contract, not a general queue of arbitrary certificate candidates.
#
# Roadmap:
#   1. Require the complete staged certificate, key and CA set.
#   2. Parse the certificate and prove that its public key matches the key file.
#   3. Back up the router's currently active certificate under one timestamp.
#   4. Install the staged files and restart the router web service.
#   5. Move the consumed source set to Imported and prune old history.
#   6. Derive a live child-first mesh order, then reboot the main router last.
#
# Usage:
#   router-certificate-import.sh       Import, archive and reboot.
#   router-certificate-import.sh test  Show the live reboot order only.
#
# Operational notes:
# There is deliberately no certificate-age or expiry threshold here. The staged
# files come from the same day's controlled certificate-chain run, so the useful
# questions are whether all files exist, whether the certificate parses and
# whether the private key actually belongs to it.
#
# The mesh order is deliberately discovered at runtime. SYNO.Mesh.Node.List
# supplies each node's parent and backhaul type, allowing the script to prove
# the full parent graph before any reboot command is sent. Descendants always
# precede their parents. Among nodes that are safe to schedule next, wireless
# nodes precede indirect ethernet nodes, followed by ethernet nodes attached
# directly to node 0.
#
# Backup and Imported retain 75 days of timestamped history. Cleanup accepts
# only immediate child directories named YYYYMMDD-HHMMSS. A strange directory
# name gets ignored, and a cleanup failure is only a warning: housekeeping must
# not turn a completed certificate import into a skipped maintenance reboot.
#
# The final sudo calls are intentional. They preserve the configured admin/root
# execution flexibility at the privileged reboot boundary; they are not meant
# as an access-control mechanism for a script only the administrator can reach.
#
# P.S. If this script is exciting at 06:00, something has already gone wrong.
#      The comments are here to keep the normal Friday path pleasantly boring.
##############################################################################

set -e

# All exchanged and historical data lives on the router's shared certificate
# volume. Timestamped directories keep one run's three files together.

BASE="/volumeUSB1/usbshare1-1/@sharebin/Certificates"

INCOMING="$BASE/Incoming"
BACKUP="$BASE/Backup"
IMPORTED="$BASE/Imported"
RETENTION_DAYS=75

# Turn one complete SYNO.Mesh.Node.List response into the safest full-mesh
# restart order. A node becomes eligible only after all its children have been
# scheduled. Backhaul type then chooses among the eligible nodes, preserving the
# desired wireless, indirect ethernet and direct ethernet priority.

build_mesh_restart_order()
{
    awk '
function scalar(line) {
    sub(/^[^:]*:[[:space:]]*/, "", line)
    sub(/,[[:space:]]*$/, "", line)
    return line
}

function string_value(line) {
    sub(/^[^:]*:[[:space:]]*"/, "", line)
    sub(/",[[:space:]]*$/, "", line)
    gsub(/\|/, "/", line)
    return line
}

function fail(message) {
    print "Invalid mesh topology: " message > "/dev/stderr"
    invalid=1
}

function node_depth(start, current, steps, token) {
    current=start
    steps=0
    token=++walk_token

    while (current != 0) {
        if (current == -1) {
            fail("node " start " reaches -1 before node 0")
            return -1
        }

        if (!(current in parent)) {
            fail("node " start " references missing parent " current)
            return -1
        }

        if (walk_seen[current] == token) {
            fail("parent loop detected from node " start)
            return -1
        }

        walk_seen[current]=token
        current=parent[current]
        steps++
    }

    return steps
}

function restart_group(id) {
    if (wireless[id] == "true")
        return 1
    if (parent[id] != 0)
        return 2
    return 3
}

function has_pending_child(candidate, child) {
    for (child in parent) {
        if (child != 0 && !emitted[child] && parent[child] == candidate)
            return 1
    }

    return 0
}

/"is_wireless"[[:space:]]*:/ {
    record_wireless=scalar($0)
}
/"name"[[:space:]]*:/ {
    record_name=string_value($0)
}
/"node_id"[[:space:]]*:/ {
    record_id=scalar($0)
}
/"parent_node_id"[[:space:]]*:/ {
    record_parent=scalar($0)
}
/"signalstrength"[[:space:]]*:/ {
    if (record_id !~ /^[0-9]+$/) {
        fail("invalid node ID " record_id)
    } else if (record_parent !~ /^-?[0-9]+$/) {
        fail("invalid parent for node " record_id)
    } else if (record_wireless != "true" && record_wireless != "false") {
        fail("invalid backhaul type for node " record_id)
    } else if (record_id in parent) {
        fail("duplicate node ID " record_id)
    } else {
        parent[record_id]=record_parent
        wireless[record_id]=record_wireless
        name[record_id]=record_name
        node_count++
    }

    record_id=""
    record_name=""
    record_parent=""
    record_wireless=""
}

END {
    if (invalid)
        exit 1

    if (node_count == 0) {
        fail("API returned no nodes")
        exit 1
    }

    restart_count=0

    for (id in parent) {
        if (id == 0)
            continue

        depth[id]=node_depth(id)
        group[id]=restart_group(id)
        restart_count++
    }

    if (invalid)
        exit 1

    # Selection sorting avoids non-POSIX awk sorting extensions. Only nodes
    # without an unscheduled child are eligible. Backhaul group, depth and
    # numeric node ID then provide stable priority and tie-breakers.
    for (position=1; position<=restart_count; position++) {
        best=""

        for (id in parent) {
            if (id == 0 || emitted[id])
                continue

            if (has_pending_child(id))
                continue

            if (best == "" ||
                group[id] < group[best] ||
                (group[id] == group[best] && depth[id] > depth[best]) ||
                (group[id] == group[best] && depth[id] == depth[best] &&
                 (id + 0) < (best + 0)))
                best=id
        }

        if (best == "") {
            fail("could not produce a complete restart order")
            exit 1
        }

        if (wireless[best] == "true")
            link="wireless"
        else
            link="ethernet"

        if (name[best] == "")
            name[best]="unnamed"

        print best "|" parent[best] "|" link "|" depth[best] "|" name[best]
        position_of[best]=position
        emitted[best]=1
    }

    # Verify the finished list independently of the selection condition. Every
    # API node must occur once, and every child must precede its non-root parent.
    for (id in parent) {
        if (id == 0)
            continue

        if (!emitted[id]) {
            fail("node " id " is missing from the restart order")
            continue
        }

        upstream=parent[id]

        if (upstream != 0 && position_of[id] >= position_of[upstream])
            fail("node " id " does not precede parent " upstream)
    }

    if (invalid)
        exit 1
}
'
}

# Fetch the topology once and build the complete order before taking action.
# A failed API call or invalid graph is fatal: a partial guessed order is never
# safer than leaving the fully running mesh alone.

calculate_mesh_restart_order()
{
    mesh_status=$(
        /usr/syno/bin/synowebapi --exec \
            api="SYNO.Mesh.Node.List" \
            method="get" \
            version=4
    ) || return 1

    printf '%s\n' "$mesh_status" | build_mesh_restart_order
}

# Present the exact order shared by test and deployment. Node 0 is shown as the
# final step but never enters the mesh API; SRM requires a real router reboot.

show_mesh_restart_order()
{
    restart_order=$1
    restart_position=1

    while IFS='|' read -r node_id parent_id link_type node_depth node_name; do
        [ -n "$node_id" ] || continue

        printf '%s. name="%s" node=%s parent=%s link=%s depth=%s\n' \
            "$restart_position" "$node_name" "$node_id" "$parent_id" \
            "$link_type" "$node_depth"
        restart_position=$((restart_position + 1))
    done <<EOF
$restart_order
EOF

    echo "$restart_position. main router node=0 via /sbin/reboot"
}

# One API call per node preserves the calculated order. A list containing every
# ID in one call would leave command execution order up to SRM.

restart_mesh_node()
{
    node_id=$1

    if ! restart_response=$(sudo /usr/syno/bin/synowebapi --exec \
        api="SYNO.Mesh.System" \
        method="reboot" \
        version=1 \
        node_id_list="[$node_id]"); then
        return 1
    fi

    printf '%s\n' "$restart_response"

    # A zero process status alone does not prove that SRM accepted the request.
    # Require the API response itself to report success before continuing.
    if ! printf '%s\n' "$restart_response" |
        grep -q '"success"[[:space:]]*:[[:space:]]*true'; then
        return 1
    fi

    return 0
}

# Prune one history root conservatively. Only direct timestamp-named directories
# older than the retention period qualify; find -prune prevents descent while
# determining the age of the directory entry itself.

prune_old_directories()
{
    prune_root=$1

    [ -d "$prune_root" ] || return 0

    for prune_dir in "$prune_root"/*; do
        # This also makes an unmatched literal * harmless on an empty root.
        [ -d "$prune_dir" ] || continue

        prune_name=${prune_dir##*/}

        # The name is the deletion allowlist. Age alone is never permission.
        case "$prune_name" in
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9])
                ;;
            *)
                continue
                ;;
        esac

        prune_match=$(
            find "$prune_dir" \
                -prune \
                -mtime +"$RETENTION_DAYS" \
                -print
        ) || return 1

        [ -n "$prune_match" ] || continue

        echo "Removing old certificate directory: $prune_dir"

        # rm -rf is bounded by the root, direct-child loop and exact name check.
        rm -rf "$prune_dir" || return 1
    done

    return 0
}

# No argument preserves the scheduled production behavior. Test mode stops
# before certificate path discovery, directory creation or any service action.

ACTION=${1:-deploy}

if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [deploy|test]" >&2
    exit 2
fi

case "$ACTION" in
    deploy|test)
        ;;
    *)
        echo "Usage: $0 [deploy|test]" >&2
        exit 2
        ;;
esac

if ! RESTART_ORDER=$(calculate_mesh_restart_order); then
    echo "ERROR: Could not calculate a safe mesh restart order" >&2
    exit 30
fi

if [ "$ACTION" = "test" ]; then
    echo "Mesh reboot dry run - no certificates or services will be changed"
    show_mesh_restart_order "$RESTART_ORDER"
    echo "Dry run completed - no reboot commands were sent"
    exit 0
fi

# One timestamp identifies the backup and imported copy from this invocation.

STAMP="$(date +%Y%m%d-%H%M%S)"

# Incoming names are stable because the NAS producer and router consumer share
# this tiny interface. No discovery or newest-file guessing belongs here.

CRT_SRC="$INCOMING/cert.pem"
KEY_SRC="$INCOMING/privkey.pem"
CHAIN_SRC="$INCOMING/chain.pem"

# Ask SRM for its real active certificate paths instead of hard-coding an
# internal layout that Synology may move in a future release.

CRT_DST="$(/usr/syno/bin/synocerttool --server-crt)"
KEY_DST="$(/usr/syno/bin/synocerttool --server-key)"
CHAIN_DST="$(/usr/syno/bin/synocerttool --server-intercrt)"

# Both historical directories use the same run stamp, making the before and
# after material easy to correlate later.

BACKUP_DIR="$BACKUP/$STAMP"
IMPORTED_DIR="$IMPORTED/$STAMP"

echo "Router certificate import started: $STAMP"

# Ensure the handoff and history roots exist before checking this run's payload.

mkdir -p "$INCOMING" "$BACKUP" "$IMPORTED"

# Missing or empty handoff files get distinct exit codes. With set -e, every
# later unhandled failure also stops the script before the reboot sequence.

[ -s "$CRT_SRC" ] || { echo "Missing $CRT_SRC"; exit 10; }
[ -s "$KEY_SRC" ] || { echo "Missing $KEY_SRC"; exit 11; }
[ -s "$CHAIN_SRC" ] || { echo "Missing $CHAIN_SRC"; exit 12; }

# Parsing catches a malformed leaf certificate before any active file changes.

openssl x509 -in "$CRT_SRC" -noout >/dev/null

# Compare digests of the derived public keys. SHA-1 is only a compact equality
# fingerprint here; it is not being trusted as a certificate signature scheme.

CERT_PUB="$(openssl x509 -in "$CRT_SRC" -pubkey -noout | openssl sha1)"
KEY_PUB="$(openssl pkey -in "$KEY_SRC" -pubout | openssl sha1)"

[ "$CERT_PUB" = "$KEY_PUB" ] || {
    echo "Certificate and private key do not match"
        exit 20
        }

        # Nothing below runs until the complete input set has passed validation.

        mkdir -p "$BACKUP_DIR" "$IMPORTED_DIR"

        # Preserve the currently active server material before overwriting it.
        # An absent intermediate certificate is tolerated because older router
        # state may legitimately not have one to copy.

        cp "$CRT_DST" "$BACKUP_DIR/server.crt"
        cp "$KEY_DST" "$BACKUP_DIR/server.key"
        cp "$CHAIN_DST" "$BACKUP_DIR/server-ca.crt" 2>/dev/null || true

        # Install exactly the three staged files. set -e stops on the first copy
        # failure, leaving the timestamped previous state available for recovery.

        cp "$CRT_SRC" "$CRT_DST"
        cp "$KEY_SRC" "$KEY_DST"
        cp "$CHAIN_SRC" "$CHAIN_DST"

        # SRM's web service reads these as root:system. The private material and
        # its companions are intentionally not left generally readable.

        chown root:system "$CRT_DST" "$KEY_DST" "$CHAIN_DST"
        chmod 400 "$CRT_DST" "$KEY_DST" "$CHAIN_DST"

        # Apply the new certificate before acknowledging the Incoming handoff.

        /usr/syno/sbin/synoservicectl --restart httpd-sys

        # A successful service restart consumes the handoff. Moving rather than
        # copying leaves Incoming empty and preserves the exact imported set.

        mv "$CRT_SRC" "$IMPORTED_DIR/cert.pem"
        mv "$KEY_SRC" "$IMPORTED_DIR/privkey.pem"
        mv "$CHAIN_SRC" "$IMPORTED_DIR/chain.pem"

        # Cleanup is useful but not part of certificate correctness. Warn and
        # continue if the shared volume refuses an old-directory deletion.

        prune_old_directories "$BACKUP" ||
            echo "Warning: Could not prune old backup directories"

        prune_old_directories "$IMPORTED" ||
            echo "Warning: Could not prune old imported directories"

        # Record what SRM now has. Dates are diagnostic output, not an acceptance
        # threshold, because this certificate came from the same morning's run.

        openssl x509 -in "$CRT_DST" -noout -subject -issuer -dates

        echo "Router certificate import complete: $STAMP"

        # Certificate work is complete. RESTART_ORDER was validated before any
        # certificate change: every mesh node has a complete path to node 0, and
        # every child precedes its parent. The main router remains available
        # until every individual mesh command has been sent.

        echo "Starting weekly reboot schedule $STAMP"
        show_mesh_restart_order "$RESTART_ORDER"
        echo "Mesh nodes rebooting $STAMP"

        while IFS='|' read -r node_id parent_id link_type node_depth node_name; do
            [ -n "$node_id" ] || continue

            if ! restart_mesh_node "$node_id"; then
                printf 'ERROR: Reboot was not accepted for "%s", node %s; parent nodes will not be rebooted\n' \
                    "$node_name" "$node_id" >&2
                exit 31
            fi

            printf 'Sent reboot command to "%s", node %s (parent %s, %s, depth %s)\n' \
                "$node_name" "$node_id" "$parent_id" "$link_type" "$node_depth"

            # The pause staggers API submission. It deliberately does not wait
            # for a node to complete its full reboot before the next command.
            sleep 2
        done <<EOF
$RESTART_ORDER
EOF

        # Synology does not expose the main router as a usable mesh node. A real
        # reboot is therefore mandatory after every leaf command has been sent.

        echo "Main router rebooting NOW!"
        sudo /sbin/reboot

        # Kept as documentation of the tempting non-solution: node 0 is not the
        # main-router reboot interface SRM declines to provide.
        # sudo /usr/syno/bin/synowebapi --exec api="SYNO.Mesh.System" method="reboot" version=1 node_id_list='[0]'
