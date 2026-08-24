#!/bin/sh
# SPDX-License-Identifier: MIT

##############################################################################
# nas-boot.sh - rebuild NAS plumbing that does not survive a reboot.
#
# Purpose:
# Restore the TUN device and kernel module, then remount the router's Certificates
# share so both the TUN interface and certificate handoff are available after any
# planned or accidental NAS restart.
#
# These are not ordinary persistent files. /dev is recreated during boot, kernel
# modules start from a new runtime state and CIFS mounts disappear with the old
# session. A perfectly healthy NAS can therefore come back without all three.
#
# Roadmap:
#   1. Recreate /dev/net/tun with Linux's standard 10:200 device numbers.
#   2. Load tun.ko unless the kernel already reports the module as active.
#   3. Leave an existing router-cert mount alone.
#   4. Otherwise create the mount point and validate the credentials file.
#   5. Give the booting network six chances to make the router share available.
#   6. Verify the Certificates mount and its required Incoming directory.
#
# Operational notes:
# The script is deliberately idempotent. Existing device, module and mount state
# are acknowledged and preserved, making repeated manual runs harmless.
#
# Long NAS uptimes naturally mean very few real boot tests. The explicit checks,
# bounded retries and final readiness validation therefore matter more than the
# number of successful steady-state runs observed between restarts.
#
# Root is not an arbitrary policy here. Creating a device node, loading a kernel
# module and mounting CIFS are privileged kernel operations; a non-root run could
# never complete the promised recovery.
#
# The first mount attempt is immediate. Five ten-second waits separate the six
# attempts, giving the NAS network and router up to roughly 50 seconds to settle.
# SMB vers=1.0 is an explicit compatibility choice for this router share, not a
# general recommendation for unrelated file servers.
#
# P.S. This job exists for the least interesting kind of disaster recovery:
#      the NAS rebooted successfully and merely forgot its useful plumbing. :-)
##############################################################################

set -u

# Synology Task Scheduler retains stderr. Timestamp every decision there so a
# boot log explains both work performed and work correctly skipped.

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

log "NAS boot task started"

# Fail before touching anything if the scheduled task was assigned the wrong
# execution user. All later privileged failures would only obscure the cause.

if [ "$(id -u)" -ne 0 ]; then
    log "ERROR: NAS boot task must run as root"
    exit 1
fi

# /dev is runtime state. Recreate the directory and canonical TUN character node
# only when the boot process has not already done so.

if [ ! -c /dev/net/tun ]; then
    log "/dev/net/tun is missing"

    if [ ! -d /dev/net ]; then
        log "Creating directory /dev/net"
        if ! mkdir -m 755 /dev/net; then
            log "ERROR: Could not create /dev/net"
            exit 1
        fi
    fi

    # Linux assigns the TUN/TAP driver miscellaneous-device major/minor 10:200.

    log "Creating /dev/net/tun"
    if ! mknod /dev/net/tun c 10 200; then
        log "ERROR: Could not create /dev/net/tun"
        exit 1
    fi

    # Preserve the established router/NAS permission policy for this device.

    if ! chmod 0755 /dev/net/tun; then
        log "ERROR: Could not set permissions on /dev/net/tun"
        exit 1
    fi

    log "/dev/net/tun was created"
else
    log "/dev/net/tun already exists"
fi

# A device node is only the front door. Make sure the kernel driver behind major
# 10:200 is present as well. The anchored module name avoids false substring
# matches against unrelated lsmod entries.

if lsmod | grep -q '^tun '; then
    log "TUN module is already loaded"
else
    log "Loading TUN module"

    if insmod /lib/modules/tun.ko; then
        log "TUN module was loaded"
    else
        log "ERROR: Could not load /lib/modules/tun.ko"
        exit 1
    fi
fi

# The certificate chain writes its router handoff through the Certificates share.
# Checking both source and target in /proc/mounts distinguishes that real share
# from a merely existing directory or an unrelated filesystem at the same path.

if grep -qs '^//192\.168\.1\.1/Certificates /volume1/router-cert ' /proc/mounts; then
    log "/volume1/router-cert is already mounted"
else
    log "/volume1/router-cert is not mounted"

    # A missing mount point is normal after first setup or manual cleanup.

    if [ ! -d /volume1/router-cert ]; then
        log "Creating mount directory /volume1/router-cert"

        if ! mkdir -p /volume1/router-cert; then
            log "ERROR: Could not create /volume1/router-cert"
            exit 1
        fi
    fi

    # Network retries cannot repair a missing local secret. Fail immediately and
    # leave one useful explanation instead of six identical mount failures.

    if [ ! -r /root/.smbcredentials ]; then
        log "ERROR: Cannot read /root/.smbcredentials"
        exit 1
    fi

    MOUNT_OK=0

    # Boot ordering is not network readiness. Retry the same bounded operation
    # while the NAS interface, router and CIFS service finish coming online.

    for i in 1 2 3 4 5 6; do
        log "Mount attempt $i of 6"

        if mount -t cifs //192.168.1.1/Certificates /volume1/router-cert \
            -o credentials=/root/.smbcredentials,nounix,vers=1.0; then
            log "Router certificate share was mounted"
            MOUNT_OK=1
            break
        fi

        # There is no seventh attempt, so there is no pointless final sleep.

        if [ "$i" -lt 6 ]; then
            log "Mount failed; retrying in 10 seconds"
            sleep 10
        fi
    done

    # Mount errors are fatal because a later certificate handoff must never land
    # in the bare local directory while the intended router share is absent.

    if [ "$MOUNT_OK" -ne 1 ]; then
        log "ERROR: Could not mount router certificate share after 6 attempts"
        exit 1
    fi
fi

# Recheck the actual mount table rather than assuming that a successful command
# or pre-existing mount point still represents the intended Certificates share.

if ! grep -qs '^//192\.168\.1\.1/Certificates /volume1/router-cert ' /proc/mounts; then
    log "ERROR: Router Certificates share is not available"
    exit 1
fi

# Certificates is the mounted share; Incoming is the downstream contract. It
# was created as part of the share's directory structure and is the condition
# that must hold before the router-side import job can complete successfully.

if [ ! -d /volume1/router-cert/Incoming ]; then
    log "ERROR: /volume1/router-cert/Incoming is not available"
    exit 1
fi

# At this point both reusable boot prerequisites are present or were already so.

log "NAS boot task completed successfully"
exit 0
