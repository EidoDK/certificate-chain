#!/bin/sh
# SPDX-License-Identifier: MIT

##############################################################################
# certificate-chain.sh - one scheduled certificate run, several consumers.
#
# Purpose:
# Force-renew the configured certificates during the planned maintenance window,
# back up the resulting ACME directories and deploy the same known material to
# Nginx Proxy Manager, Pi-hole, the router handoff and Plex.
#
# This script deliberately owns the complete chain instead of asking one target
# to become another target's certificate source. Plex therefore reads directly
# from the same ACME directory as NPM, Pi-hole and the router export.
#
# Roadmap:
#   1. Renew enabled native DSM and configured ACME certificate types.
#   2. Archive each freshly renewed certificate directory.
#   3. Deploy all targets, allowing independent targets to finish their work.
#   4. Repair NPM's stored expiry dates from the deployed certificates.
#   5. End a full run by pruning data older than the certificate lifetime.
#   6. Archive the complete ACME home as the final known-good Friday state.
#   7. Offer an isolated staging path for testing issuance without production.
#
# Operational notes:
# The forced renewal is intentional. Every downstream consumer should receive
# certificate material created by the same Friday run instead of a mixture of
# newly renewed and merely still-valid files.
#
# That schedule also exposed a DSM race. One WebStation restart takes roughly
# two minutes here, while all four forced renewals can finish in about 1:46.
# Four normal synology_dsm deployments may therefore start later certificate
# imports while an earlier restart is still in progress. The certificates may
# happen to become active, but that is favourable timing rather than design.
#
# The first three certificates use Ugly_Reload to replace the existing DSM
# certificate with restart_httpd=false. The final certificate keeps the normal
# synology_dsm hook and performs the one deliberate WebStation restart after the
# preceding certificates are already installed. The race is never created, and
# the expensive operation remains where it belongs: last in the batch.
#
# The maintenance window then owns the planned restarts for the consumers below.
#
# ECC directories are discovered by their normal *_ecc names; no ECC switch is
# needed here. NPM does not update its own expiry metadata when files are copied
# underneath it, hence the explicit SQLite update before the container restart.
#
# The staging action clones the ACME context under /tmp, removes every persisted
# deploy, install and command hook, renews against Let's Encrypt staging and
# feeds those untrusted certificates through the isolated deployment test. It
# never writes a staging certificate into a production consumer.
#
# The control flow stays close to POSIX sh. The platform-specific commands are
# not portable by definition: DSM supplies synosystemctl, and the deployment
# targets require Docker, OpenSSL, SQLite and Python 3. acme.sh itself runs
# through the same POSIX shell used to start this script.
#
# P.S. The comments are intentionally generous. Certificate deployment is not
#      where future me should have to rediscover old assumptions at 04:45. :-)
##############################################################################

set -u
umask 077

# Date parsing and command output must not change with DSM's selected language.

LC_ALL=C
export LC_ALL

# Site-specific values live outside the program. Resolve the script directory
# without readlink, realpath or Bash-only variables so a copied script naturally
# finds the configuration placed beside it on either DSM or another POSIX host.

case "$0" in
    */*)
        script_path=$0
        ;;
    *)
        script_path=$(command -v "$0" 2>/dev/null) || script_path=$0
        ;;
esac

case "$script_path" in
    */*)
        script_directory=${script_path%/*}
        [ -n "$script_directory" ] || script_directory=/
        ;;
    *)
        script_directory=.
        ;;
esac

SCRIPT_DIR=$(CDPATH= cd "$script_directory" 2>/dev/null && pwd) || {
    printf 'Could not resolve script directory: %s\n' "$script_directory" >&2
    exit 2
}

CONFIG_FILE=${CERTIFICATE_CHAIN_CONFIG:-"$SCRIPT_DIR/certificate-chain.cfg"}

# A relative override names a file in the caller's working directory. Adding
# ./ prevents POSIX dot from searching PATH when the name contains no slash.

case "$CONFIG_FILE" in
    */*) ;;
    *) CONFIG_FILE="./$CONFIG_FILE" ;;
esac

[ -r "$CONFIG_FILE" ] || {
    printf 'Configuration not readable: %s\n' "$CONFIG_FILE" >&2
    printf 'Copy certificate-chain.cfg.example to certificate-chain.cfg and edit it.\n' >&2
    exit 2
}

# The configuration is a trusted POSIX shell fragment containing assignments.
# This preserves spaces and the multiline certificate table without adding a
# parser that a small BusyBox installation would then need to provide.

. "$CONFIG_FILE" || {
    printf 'Could not load configuration: %s\n' "$CONFIG_FILE" >&2
    exit 2
}

# Keep normal output timestamped and send actual errors to stderr.

log()
{
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

error()
{
    log "ERROR: $*" >&2
}

die()
{
    error "$*"
    exit 1
}

# Fail before touching certificates if the local configuration is incomplete or
# malformed. Every required value is checked explicitly so set -u never has to
# turn a missing setting into a cryptic shell diagnostic halfway through a run.

validate_configuration()
{
    RENEW_QUICKCONNECT=${RENEW_QUICKCONNECT:-${QC:-no}}
    RENEW_SYNOLOGY_DDNS=${RENEW_SYNOLOGY_DDNS:-${SD:-no}}
    RENEW_WILDCARD=${RENEW_WILDCARD:-${WC:-yes}}
    RENEW_EXTERNAL_DDNS=${RENEW_EXTERNAL_DDNS:-${DD:-yes}}
    for flag in "$RENEW_QUICKCONNECT" "$RENEW_SYNOLOGY_DDNS" "$RENEW_WILDCARD" "$RENEW_EXTERNAL_DDNS"; do
        case "$flag" in yes|no) ;; *) die "RENEW_QUICKCONNECT, RENEW_SYNOLOGY_DDNS, RENEW_WILDCARD and RENEW_EXTERNAL_DDNS must be yes or no" ;; esac
    done
    [ -n "${ACME_HOME:-}" ] || die "ACME_HOME is missing in $CONFIG_FILE"
    [ -n "${ACME_SERVER:-}" ] || die "ACME_SERVER is missing in $CONFIG_FILE"
    [ -n "${ACME_STAGING_SERVER:-}" ] || die "ACME_STAGING_SERVER is missing in $CONFIG_FILE"
    [ -n "${BACKUP_DIR:-}" ] || die "BACKUP_DIR is missing in $CONFIG_FILE"
    [ -n "${ACME_HOME_BACKUP_DIR:-}" ] || die "ACME_HOME_BACKUP_DIR is missing in $CONFIG_FILE"
    [ -n "${NPM_SSL:-}" ] || die "NPM_SSL is missing in $CONFIG_FILE"
    [ -n "${NPM_DB:-}" ] || die "NPM_DB is missing in $CONFIG_FILE"
    [ -n "${NPM_CONTAINER:-}" ] || die "NPM_CONTAINER is missing in $CONFIG_FILE"
    [ -n "${PIHOLE_DIR:-}" ] || die "PIHOLE_DIR is missing in $CONFIG_FILE"
    [ -n "${PIHOLE_CONTAINER:-}" ] || die "PIHOLE_CONTAINER is missing in $CONFIG_FILE"
    [ -n "${ROUTER_DST:-}" ] || die "ROUTER_DST is missing in $CONFIG_FILE"
    [ -n "${PLEX_PACKAGE:-}" ] || die "PLEX_PACKAGE is missing in $CONFIG_FILE"
    [ -n "${PLEX_DIR:-}" ] || die "PLEX_DIR is missing in $CONFIG_FILE"
    [ -n "${PRIMARY_DOMAIN:-}" ] || die "PRIMARY_DOMAIN is missing in $CONFIG_FILE"
    [ -n "${CERTIFICATES:-}" ] || die "CERTIFICATES is missing in $CONFIG_FILE"

    case "${RETENTION_DAYS:-}" in
        ''|0|*[!0-9]*)
            die "RETENTION_DAYS must be a positive whole number in $CONFIG_FILE"
            ;;
    esac

    config_certificate_count=0
    config_primary_found=0

    while IFS=: read -r config_domain config_npm_id config_extra; do
        [ -n "$config_domain" ] || continue

        case "$config_domain" in
            *[[:space:]]*)
                die "Invalid certificate domain in $CONFIG_FILE: $config_domain"
                ;;
        esac

        case "$config_npm_id" in
            ''|*[!0-9]*)
                die "Invalid NPM certificate ID for $config_domain in $CONFIG_FILE"
                ;;
        esac

        [ -z "$config_extra" ] ||
            die "Too many fields for $config_domain in $CONFIG_FILE"

        [ "$config_domain" != "$PRIMARY_DOMAIN" ] || config_primary_found=1
        config_certificate_count=$((config_certificate_count + 1))
    done <<EOF
$CERTIFICATES
EOF

    [ "$config_certificate_count" -gt 0 ] ||
        die "CERTIFICATES contains no records in $CONFIG_FILE"

    [ "$config_primary_found" -eq 1 ] ||
        die "PRIMARY_DOMAIN is not present in CERTIFICATES in $CONFIG_FILE"
}

validate_configuration

# These paths are mechanical consequences of the configuration and remain code
# rather than duplicate settings. Advanced installations may still override an
# individual derived value in the cfg before this fallback is evaluated.

ACME_SH=${ACME_SH:-"$ACME_HOME/acme.sh"}
PLEX_P12=${PLEX_P12:-"$PLEX_DIR/wildcard.p12"}
PLEX_UNIT=${PLEX_UNIT:-"pkgctl-$PLEX_PACKAGE.service"}
PLEX_PREFERENCES=${PLEX_PREFERENCES:-"/var/packages/$PLEX_PACKAGE/shares/$PLEX_PACKAGE/AppData/Plex Media Server/Preferences.xml"}

# Deployment functions look at these runtime flags before restarting real
# services and before deciding whether failed test evidence may remain on disk.

TEST_MODE=0
STAGING_MODE=0

# All public actions live in one place so cron and a tired operator see the same
# interface. Multiple actions may be supplied and are processed left to right.

usage()
{
    cat <<EOF
Usage:
  $0 ACTION [ACTION ...]

Configuration:
  $CONFIG_FILE
  Override with CERTIFICATE_CHAIN_CONFIG=/path/to/certificate-chain.cfg

Actions:
  renew      Renew enabled DSM and acme.sh certificate types
  dsmrenew   Renew enabled QuickConnect and Synology DDNS certificates only
  dsmlist    Discover enabled DSM certificate targets without renewing
  backup     Back up all certificate directories
  acmebackup Back up the complete ACME home
  npm        Deploy all certificates to Nginx Proxy Manager
  pihole    Deploy the primary certificate to Pi-hole
  plex      Deploy the primary certificate to Plex
  router    Copy the primary certificate to the router Incoming directory
  deploy     Run npm, pihole, router and plex deployment
  prune      Remove script-created data older than $RETENTION_DAYS days
  all        Run renew, backup, deployment, prune and acmebackup
  test      Test all deployments without changing production files
  staging   Test renewal, backup and deployment with Let's Encrypt staging
  help      Show this help
EOF
}

# The deployment touches root-owned certificate locations, service controls and
# Docker. Refuse a half-authorized run before any action starts.

require_root()
{
    [ "$(id -u)" -eq 0 ] || die "This script must run as root"
}

# Fail with the same readable message wherever an external tool is required.

require_command()
{
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# acme.sh stores ECC certificates in directories named <main-domain>_ecc.
# The configured main domain includes a literal wildcard prefix when needed.

certificate_dir()
{
    domain=$1
    printf '%s/%s_ecc\n' "$ACME_HOME" "$domain"
}

# acme.sh keeps the renewal recipe beside each certificate, named after the
# exact configured main domain.

certificate_config()
{
    domain=$1
    src=$(certificate_dir "$domain")
    printf '%s/%s.conf\n' "$src" "$domain"
}

# Validate the complete source set before a target is allowed to copy anything.
# A missing key, leaf, chain or CA is a broken deployment source, not a partial
# success worth improvising around.

check_certificate_files()
{
    domain=$1
    src=$(certificate_dir "$domain")

    [ -d "$src" ] || { error "Certificate directory not found: $src"; return 1; }
    [ -f "$src/$domain.cer" ] || { error "Certificate file not found: $src/$domain.cer"; return 1; }
    [ -f "$src/$domain.key" ] || { error "Private key not found: $src/$domain.key"; return 1; }
    [ -f "$src/fullchain.cer" ] || { error "Full chain not found: $src/fullchain.cer"; return 1; }
    [ -f "$src/ca.cer" ] || { error "CA certificate not found: $src/ca.cer"; return 1; }

    return 0
}

# Environment checks are kept beside the targets they protect. An action only
# requires the commands and paths it actually uses; asking for help should not
# care whether Docker or OpenSSL happens to be available today.

check_renew_environment()
{
    require_command sh
    [ -f "$ACME_SH" ] || die "acme.sh not found: $ACME_SH"
}

check_backup_environment()
{
    require_command tar
    [ -d "$BACKUP_DIR" ] || die "Backup directory not found: $BACKUP_DIR"
}

check_acme_home_backup_environment()
{
    require_command tar
    [ -d "$ACME_HOME" ] || die "ACME home not found: $ACME_HOME"
    [ -d "$ACME_HOME_BACKUP_DIR" ] ||
        die "ACME home backup directory not found: $ACME_HOME_BACKUP_DIR"
}

check_npm_environment()
{
    require_command docker
    require_command openssl
    require_command python3
    require_command sqlite3

    [ -d "$NPM_SSL" ] || die "NPM SSL directory not found: $NPM_SSL"
    [ -f "$NPM_DB" ] || die "NPM database not found: $NPM_DB"
}

check_pihole_environment()
{
    require_command docker
    [ -d "$PIHOLE_DIR" ] || die "Pi-hole directory not found: $PIHOLE_DIR"
}

check_router_environment()
{
    [ -d "$ROUTER_DST" ] || die "Router destination not found: $ROUTER_DST"
}

check_plex_environment()
{
    require_command openssl
    require_command python3

    [ -d "$PLEX_DIR" ] || mkdir -p "$PLEX_DIR" ||
        die "Could not create Plex certificate directory: $PLEX_DIR"

    [ -x "/usr/syno/bin/synosystemctl" ] ||
        die "synosystemctl not found"

    [ -r "$PLEX_PREFERENCES" ] ||
        die "Plex preferences not readable: $PLEX_PREFERENCES"
}

# Plex already stores the PKCS#12 passphrase as customCertificateKey. Parse the
# XML rather than scraping it with sed so entities such as &amp; and &quot; are
# restored correctly. Only the requested value reaches stdout; Plex tokens and
# every other preference remain inside Plex's own configuration file.

read_plex_certificate_password()
{
    python3 - "$PLEX_PREFERENCES" <<'PY'
import sys
import xml.etree.ElementTree as ET

preferences = sys.argv[1]

try:
    root = ET.parse(preferences).getroot()
except (OSError, ET.ParseError) as exc:
    print("Could not parse Plex preferences: %s" % exc, file=sys.stderr)
    sys.exit(1)

password = root.attrib.get("customCertificateKey", "")

if not password:
    print("Plex customCertificateKey is empty", file=sys.stderr)
    sys.exit(1)

sys.stdout.write(password)
PY
}

# Renew exactly one configured certificate. --force is policy, not a workaround: every target
# is fed from this run's known source set. The persisted per-certificate acme.sh
# configuration decides whether this invocation uses Ugly_Reload or the final
# normal synology_dsm hook; this loop's ordering makes that distinction useful.

renew_certificate()
{
    domain=$1
    log "Renewing $domain"

    if ! sh "$ACME_SH" --renew --force -d "$domain" --home "$ACME_HOME" --server "$ACME_SERVER"; then
        error "Renewal failed for $domain"
        return 1
    fi

    log "Renewal completed for $domain"
    return 0
}

# SRM owns the WAN forwarding rule. Keep its credentials and session out of
# command arguments and logs. The API accepts a complete rule table, so read
# the current table before every change and verify it again afterwards.

# CIFS credentials are data, not a shell fragment. Read only the requested
# field, preserving spaces, equals signs and other password characters.
# Require a root-owned regular file with no group or other permissions.

srm_read_credential()
{
    python3 - "$SRM_CREDENTIALS_FILE" "$1" <<'PY_CREDENTIALS'
import os
import stat
import sys

try:
    with open(sys.argv[1], encoding='utf-8', newline='') as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o077:
            raise ValueError('insecure credentials file')
        prefix = sys.argv[2] + '='
        values = [line.rstrip('\r\n')[len(prefix):] for line in handle
                  if line.startswith(prefix)]
        if len(values) != 1 or not values[0] or '\x00' in values[0]:
            raise ValueError('missing or duplicate credential')
        sys.stdout.write(values[0])
except (OSError, ValueError):
    sys.exit(1)
PY_CREDENTIALS
}

srm_api()
{
    SRM_URL="$SRM_URL" SRM_USERNAME="$SRM_USERNAME" \
    SRM_PASSWORD="$SRM_PASSWORD" SRM_PORTFORWARD_SERVICE="$SRM_PORTFORWARD_SERVICE" \
    SRM_VERIFY_TLS="${SRM_VERIFY_TLS:-yes}" SRM_CA_FILE="${SRM_CA_FILE:-}" \
    SRM_SID="${SRM_SID:-}" python3 - "$1" <<'PY'
import json
import os
import ssl
import sys
import urllib.parse
import urllib.request

try:
    operation = sys.argv[1]
    base = os.environ['SRM_URL'].rstrip('/')
    if not base.startswith('https://'):
        raise ValueError('SRM_URL must use HTTPS')
    verify = os.environ['SRM_VERIFY_TLS']
    if verify == 'yes':
        context = ssl.create_default_context(cafile=os.environ['SRM_CA_FILE'] or None)
    elif verify == 'no':
        context = ssl._create_unverified_context()
    else:
        raise ValueError('SRM_VERIFY_TLS must be yes or no')
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                         urllib.request.HTTPSHandler(context=context))
    api = 'SYNO.Core.Network.Router.PortForward'
    entry = '_______________________________________________________entry.cgi'
    sid = os.environ['SRM_SID']

    def call(path, **params):
        request = urllib.request.Request(base + '/webapi/' + path,
            data=urllib.parse.urlencode(params).encode('utf-8'))
        with opener.open(request, timeout=30) as response:
            result = json.load(response)
        if result.get('success') is not True:
            raise ValueError('SRM API rejected {} (code {})'.format(
                params.get('method'), result.get('error', {}).get('code', '?')))
        return result.get('data', {})

    if operation == 'login':
        data = call('auth.cgi', api='SYNO.API.Auth', version=2, method='login',
                    account=os.environ['SRM_USERNAME'], passwd=os.environ['SRM_PASSWORD'],
                    session='SRM', format='sid')
        if not isinstance(data.get('sid'), str) or not data['sid']:
            raise ValueError('SRM did not return a session')
        print(data['sid'])
    elif operation == 'logout':
        call('auth.cgi', api='SYNO.API.Auth', version=2, method='logout',
             session='SRM', _sid=sid)
    elif operation in ('open', 'close'):
        def get_rules():
            rules = call(entry, api=api, version=1, method='get', _sid=sid)['rules']
            if not isinstance(rules, list) or not all(isinstance(r, dict) for r in rules):
                raise ValueError('Invalid SRM rule table')
            return rules

        rules = get_rules()
        matches = [r for r in rules if r.get('service') == os.environ['SRM_PORTFORWARD_SERVICE']]
        if len(matches) != 1:
            raise ValueError('Expected exactly one matching SRM service')
        rule = matches[0]
        if str(rule.get('sourcePort')) != '80' or not isinstance(rule.get('enabled'), bool):
            raise ValueError('Selected SRM service is not a valid port 80 rule')
        desired = operation == 'open'
        if rule['enabled'] != desired:
            rule['enabled'] = desired
            call(entry, api=api, version=1, method='set',
                 rules=json.dumps(rules, separators=(',', ':')), _sid=sid)
            actual = get_rules()
            if sorted(actual, key=lambda r: str(r['id'])) != sorted(rules, key=lambda r: str(r['id'])):
                raise ValueError('SRM rule table differs from requested state')
    else:
        raise ValueError('Unknown SRM operation')
except Exception as exc:
    # Do not print HTTP bodies, request parameters, credentials or session IDs.
    if isinstance(exc, ValueError) and not isinstance(exc, json.JSONDecodeError):
        print('SRM: ' + str(exc), file=sys.stderr)
    else:
        print('SRM request failed: ' + type(exc).__name__, file=sys.stderr)
    sys.exit(1)
PY
}

srm_login()
{
    SRM_SID=$(srm_api login) || return 1
    [ -n "$SRM_SID" ]
}

srm_logout()
{
    [ -n "${SRM_SID:-}" ] || return 0
    srm_api logout || return 1
    SRM_SID=
}

# Cleanup is armed before opening the port: a timeout after SRM applies the
# change is still a possible open port. A fresh session gets one retry if the
# original session has expired. Never report success with an unverified closure.

srm_cleanup()
{
    srm_status=$1
    trap - 0
    trap '' HUP INT TERM
    if [ "${srm_close_required:-0}" -eq 1 ]; then
        log "Closing SRM port 80 forwarding"
        if ! srm_api close; then
            error "SRM closure failed; retrying with a fresh session"
            srm_logout || :
            if ! srm_login || ! srm_api close; then
                error "SRM port 80 closure NOT verified; check router immediately"
                srm_status=1
            else
                log "SRM port 80 forwarding disabled"
            fi
        else
            log "SRM port 80 forwarding disabled"
        fi
    fi
    if ! srm_logout; then
        error "SRM logout failed"
        srm_status=1
    fi
    if [ "${srm_lock_held:-0}" -eq 1 ]; then
        rmdir "$srm_lock" || srm_status=1
    fi
    exit "$srm_status"
}

# DSM owns QuickConnect and its own DDNS certificates. Discover live IDs, not
# editable descriptions. Never request verbose output: DSM prints private keys.
# Restrict DDNS to Synology's domain suffixes and the native wildcard SAN.
dsm_targets()
(
    [ "$RENEW_QUICKCONNECT" = yes ] || [ "$RENEW_SYNOLOGY_DDNS" = yes ] || return 0
    require_command jq
    api_output=$(/usr/syno/bin/synowebapi --exec-fastwebapi api="SYNO.Core.Certificate.CRT" method="list" version="1") || return 1
    printf '%s\n' "$api_output" | sed -n '/^{/,$p' | jq -r --arg qc "$RENEW_QUICKCONNECT" --arg sd "$RENEW_SYNOLOGY_DDNS" '
        if .success != true or (.data.certificates | type) != "array" then
            error("DSM certificate listing failed")
        else
            [.data.certificates[]
             | select(.renewable == true and .is_broken == false)
             | . as $c | (.subject.common_name | ascii_downcase) as $cn
             | select((.subject.sub_alt_name | map(ascii_downcase) | index("*." + $cn)) != null)
             | if $qc == "yes" and .user_deletable == false and ($cn | endswith(".quickconnect.to")) then
                   ["QC", .id, $cn]
               elif $sd == "yes" and .user_deletable == true and ($cn | test("\\.(synology\\.me|diskstation\\.me|i234\\.me|myds\\.me|dscloud\\.(biz|me|mobi)|dsmynas\\.(com|net|org)|familyds\\.(com|net|org))$")) then
                   ["SD", .id, $cn]
               else empty end]
            | if any(.[]; (.[1] | type) != "string" or (.[1] | test("^[A-Za-z0-9]+$") | not)) then error("Invalid DSM certificate ID") else .[] | @tsv end
        end'
)

renew_dsm()
(
    [ "$RENEW_QUICKCONNECT" = yes ] || [ "$RENEW_SYNOLOGY_DDNS" = yes ] || return 0
    targets=$(dsm_targets) || { error "DSM certificate discovery failed"; return 1; }
    failed=0
    for category in QC SD; do
        case "$category:$RENEW_QUICKCONNECT:$RENEW_SYNOLOGY_DDNS" in QC:yes:*|SD:*:yes) ;; *) continue ;; esac
        if ! printf '%s\n' "$targets" | grep -q "^$category[[:space:]]"; then
            error "No eligible DSM certificate found for $category"
            failed=1
        fi
    done
    while IFS="$(printf '\t')" read -r category cert_id cert_name; do
        [ -n "$cert_id" ] || continue
        log "Renewing DSM $category certificate: $cert_name ($cert_id)"
        if result=$(/usr/syno/sbin/syno-letsencrypt renew -c "$cert_id" 2>/dev/null) &&
            printf '%s\n' "$result" | jq -e --arg id "$cert_id" '.error == 0 and .id == $id' >/dev/null; then
            log "DSM certificate renewal completed for $cert_name"
        else
            # Only emit the structured error fields, never raw client output.
            detail=$(printf '%s\n' "$result" | jq -c '{error, msg}' 2>/dev/null) || detail="Invalid client response"
            error "DSM certificate renewal failed for $cert_name: $detail"
            failed=1
        fi
    done <<EOF
$targets
EOF
    return "$failed"
)

# RENEW_WILDCARD and RENEW_EXTERNAL_DDNS select renewal only; backup and consumers still use the complete
# configured ACME source set. Staging never calls the native DSM client.
selected_acme_targets()
{
    while IFS=: read -r selected_domain selected_npm_id; do
        [ -n "$selected_domain" ] || continue
        case "$selected_domain" in
            \*.*) [ "$RENEW_WILDCARD" = yes ] || continue ;;
            *) [ "$RENEW_EXTERNAL_DDNS" = yes ] || continue ;;
        esac
        printf '%s:%s\n' "$selected_domain" "$selected_npm_id"
    done <<EOF
$CERTIFICATES
EOF
}

# Try every configured domain before reporting the combined result. One failed
# certificate should not prevent independent renewals from getting their chance.

renew_all()
(
    failed=0
    selected=$(selected_acme_targets)
    if [ -z "$selected" ]; then
        log "No ACME certificate types enabled"
        return 0
    fi
    check_renew_environment
    # The normal primary hook owns the final restart. Refuse a partial batch
    # that would leave no-restart imports pending in production.
    if [ "$STAGING_MODE" -eq 0 ] && ! printf '%s\n' "$selected" | cut -d: -f1 | grep -Fxq "$PRIMARY_DOMAIN"; then
        error "Selected ACME renewals exclude PRIMARY_DOMAIN; final DSM restart cannot be guaranteed"
        return 1
    fi

    case "${SRM_ENABLED:-no}" in
        no) ;;
        yes)
            [ "$RENEW_EXTERNAL_DDNS" = yes ] && printf '%s\n' "$selected" | grep -q '^[^*]' || { log "No HTTP-01 targets selected; SRM forwarding unchanged"; }
            if [ "$RENEW_EXTERNAL_DDNS" = yes ] && printf '%s\n' "$selected" | grep -q '^[^*]'; then
            require_command python3
            [ -n "${SRM_CREDENTIALS_FILE:-}" ] ||
                die "SRM_CREDENTIALS_FILE is missing"
            SRM_USERNAME=$(srm_read_credential username) ||
                die "SRM username missing or credentials file invalid or insecure"
            SRM_PASSWORD=$(srm_read_credential password) ||
                die "SRM password missing or credentials file invalid or insecure"
            [ -n "${SRM_URL:-}" ] && [ -n "${SRM_USERNAME:-}" ] &&
            [ -n "${SRM_PASSWORD:-}" ] && [ -n "${SRM_PORTFORWARD_SERVICE:-}" ] ||
                die "SRM forwarding enabled but configuration is incomplete"
            SRM_SID=
            srm_close_required=0
            srm_lock_held=0
            srm_lock=/tmp/certificate-chain-srm.lock
            trap 'srm_cleanup "$?"' 0
            trap 'exit 1' HUP INT TERM
            mkdir "$srm_lock" 2>/dev/null || die "SRM renewal lock exists: $srm_lock"
            srm_lock_held=1
            srm_login || die "SRM login failed"
            srm_close_required=1
            log "Opening SRM port 80 forwarding"
            srm_api open || die "SRM port 80 opening failed"
            log "SRM port 80 forwarding enabled"
            fi
            ;;
        *) die "SRM_ENABLED must be yes or no" ;;
    esac

    log "Starting certificate renewal"

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        renew_certificate "$domain" || failed=1
    done <<EOF
$selected
EOF

    [ "$failed" -eq 0 ] || { error "One or more certificate renewals failed"; return 1; }
    log "All certificate renewals completed"
    return 0
)

# Build the archive under a process-specific temporary name, then rename it into
# place. An interrupted tar command must never leave a plausible final archive.

backup_certificate()
{
    domain=$1
    src=$(certificate_dir "$domain")
    short_name=${domain#\*.}
    short_name=${short_name%%.*}
    archive="$BACKUP_DIR/$(date '+%y%m%d')_${short_name}.tar.gz"
    temporary="${archive}.tmp.$$"

    check_certificate_files "$domain" || return 1
    log "Creating backup: $archive"
    rm -f "$temporary"

    if ! tar -czf "$temporary" -C "$src" .; then
        rm -f "$temporary"
        error "Backup failed for $domain"
        return 1
    fi

    mv "$temporary" "$archive" || {
        rm -f "$temporary"
        error "Could not install backup archive: $archive"
        return 1
    }

    log "Backup created: $archive"
    return 0
}

# The same certificate table drives backup naming. The domain's first label is
# only a readable archive name; the archive itself contains the full directory.

backup_all()
{
    failed=0
    check_backup_environment
    log "Starting certificate backup"

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        backup_certificate "$domain" || failed=1
    done <<EOF
$CERTIFICATES
EOF

    [ "$failed" -eq 0 ] || { error "One or more certificate backups failed"; return 1; }
    log "All certificate backups completed"
    return 0
}

# The per-certificate archives above are deployment history. This archive has a
# different job: preserve the complete acme.sh working context after the Friday
# maintenance run so account state, renewal recipes and hooks can be restored
# together on a clean DSM installation.
#
# The destination is installation policy and therefore comes from the cfg rather
# than being derived in code. Write through a process-specific temporary name so
# an interrupted tar can never masquerade as a complete recovery archive.

backup_acme_home()
{
    check_acme_home_backup_environment

    acme_parent=${ACME_HOME%/*}
    acme_name=${ACME_HOME##*/}

    [ -n "$acme_parent" ] || acme_parent=/
    [ -n "$acme_name" ] || {
        error "Refusing to archive invalid ACME home path: $ACME_HOME"
        return 1
    }

    archive="$ACME_HOME_BACKUP_DIR/acme-home-$(date '+%Y%m%d-%H%M%S').tar"
    temporary="${archive}.tmp.$$"

    log "Creating complete ACME home backup: $archive"
    rm -f "$temporary"

    if ! tar -cpf "$temporary" -C "$acme_parent" "$acme_name"; then
        rm -f "$temporary"
        error "Complete ACME home backup failed"
        return 1
    fi

    mv "$temporary" "$archive" || {
        rm -f "$temporary"
        error "Could not install complete ACME home backup: $archive"
        return 1
    }

    log "Complete ACME home backup created: $archive"
    return 0
}

# NPM watches fixed certificate-ID directories. Copy through temporary files so
# it sees either the previous complete pair or the new complete pair, never a
# private key halfway through being written.

copy_npm_certificate()
{
    domain=$1
    npm_id=$2
    src=$(certificate_dir "$domain")
    dst="$NPM_SSL/npm-$npm_id"
    fullchain_tmp="$dst/fullchain.pem.tmp.$$"
    privkey_tmp="$dst/privkey.pem.tmp.$$"

    check_certificate_files "$domain" || return 1
    [ -d "$dst" ] || { error "NPM certificate directory not found: $dst"; return 1; }

    log "Copying $domain to NPM certificate ID $npm_id"
    rm -f "$fullchain_tmp" "$privkey_tmp"

    cp "$src/fullchain.cer" "$fullchain_tmp" || {
        rm -f "$fullchain_tmp" "$privkey_tmp"
        error "Could not copy full chain for $domain"
        return 1
    }

    cp "$src/$domain.key" "$privkey_tmp" || {
        rm -f "$fullchain_tmp" "$privkey_tmp"
        error "Could not copy private key for $domain"
        return 1
    }

    chmod 600 "$privkey_tmp" || {
        rm -f "$fullchain_tmp" "$privkey_tmp"
        error "Could not set private-key permissions for $domain"
        return 1
    }

    mv "$fullchain_tmp" "$dst/fullchain.pem" || {
        rm -f "$fullchain_tmp" "$privkey_tmp"
        error "Could not install NPM full chain for $domain"
        return 1
    }

    mv "$privkey_tmp" "$dst/privkey.pem" || {
        rm -f "$privkey_tmp"
        error "Could not install NPM private key for $domain"
        return 1
    }

    return 0
}

# OpenSSL prints a human date, while NPM stores a sortable SQLite timestamp.
# Python is used only for this deliberately boring and locale-fixed conversion.

certificate_expiry()
{
    cert=$1
    openssl x509 -in "$cert" -noout -enddate |
        cut -d= -f2 |
        python3 -c '
import datetime, sys
value = sys.stdin.read().strip()
try:
    expiry = datetime.datetime.strptime(value, "%b %d %H:%M:%S %Y %Z")
except ValueError as exc:
    print(exc, file=sys.stderr)
    sys.exit(1)
print(expiry.strftime("%Y-%m-%d %H:%M:%S"))
'
}

# Updating the certificate files behind NPM's back also leaves expires_on behind.
# Demand exactly one changed row; a successful SQL command that changed nothing
# is still the wrong certificate deployment.

update_npm_expiry()
{
    domain=$1
    npm_id=$2
    cert="$NPM_SSL/npm-$npm_id/fullchain.pem"

    [ -f "$cert" ] || { error "NPM certificate file not found: $cert"; return 1; }

    expiry=$(certificate_expiry "$cert") || {
        error "Could not determine expiry for $domain"
        return 1
    }

    [ -n "$expiry" ] || { error "Empty expiry value for $domain"; return 1; }

    log "Updating NPM certificate ID $npm_id to $expiry"

    updated=$(sqlite3 "$NPM_DB" "
        UPDATE certificate
        SET expires_on = '$expiry',
            modified_on = datetime('now')
        WHERE id = $npm_id;

        SELECT changes();
    ") || {
        error "NPM database update failed for certificate ID $npm_id"
        return 1
    }

    [ "$updated" = "1" ] || {
        error "NPM certificate ID $npm_id was not updated"
        return 1
    }

    return 0
}

# Keep a timestamped database copy beside NPM before modifying expiry metadata.
# Housekeeping later applies the same 90-day policy to these copies.

backup_npm_database()
{
    backup="$NPM_DB.bak.$(date '+%Y%m%d-%H%M%S')"
    log "Creating NPM database backup: $backup"
    cp "$NPM_DB" "$backup" || {
        error "Could not back up NPM database"
        return 1
    }
    return 0
}

# Print every configured record after updating it. Deriving the query IDs from
# CERTIFICATES prevents the diagnostic view from silently drifting away from
# the deployment table when a public user changes the example configuration.

show_npm_certificates()
{
    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue

        sqlite3 "$NPM_DB" "
            SELECT id, nice_name, domain_names, expires_on, provider
            FROM certificate
            WHERE id = $npm_id;
        " || return 1
    done <<EOF
$CERTIFICATES
EOF

    return 0
}

# NPM deployment is a small transaction in spirit:
# copy every certificate pair, back up the database, update every expiry row,
# show the resulting records and only then restart the container.

deploy_npm()
{
    failed=0
    check_npm_environment
    log "Starting NPM deployment"

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        copy_npm_certificate "$domain" "$npm_id" || failed=1
    done <<EOF
$CERTIFICATES
EOF

    [ "$failed" -eq 0 ] || { error "NPM certificate copying failed"; return 1; }

    backup_npm_database || return 1

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        update_npm_expiry "$domain" "$npm_id" || failed=1
    done <<EOF
$CERTIFICATES
EOF

    [ "$failed" -eq 0 ] || { error "One or more NPM expiry updates failed"; return 1; }

    log "Current NPM certificate records"
    show_npm_certificates || return 1

    if [ "$TEST_MODE" -eq 1 ]; then
        log "Test mode: NPM restart skipped"
    else
        log "Restarting NPM container: $NPM_CONTAINER"
        docker restart "$NPM_CONTAINER" >/dev/null || {
            error "Could not restart NPM container: $NPM_CONTAINER"
            return 1
        }
    fi

    log "NPM deployment completed"
    return 0
}

# Pi-hole wants the full chain and private key concatenated into one PEM file.
# Build it separately, protect it, rename it into place and restart only outside
# the isolated test environment.

deploy_pihole()
{
    domain="$PRIMARY_DOMAIN"
    src=$(certificate_dir "$domain")
    target="$PIHOLE_DIR/tls.pem"
    temporary="$PIHOLE_DIR/tls.pem.tmp.$$"

    check_pihole_environment
    check_certificate_files "$domain" || return 1
    log "Creating Pi-hole TLS file"
    rm -f "$temporary"

    cat "$src/fullchain.cer" "$src/$domain.key" >"$temporary" || {
        rm -f "$temporary"
        error "Could not create Pi-hole TLS file"
        return 1
    }

    chmod 600 "$temporary" || {
        rm -f "$temporary"
        error "Could not set Pi-hole TLS file permissions"
        return 1
    }

    mv "$temporary" "$target" || {
        rm -f "$temporary"
        error "Could not install Pi-hole TLS file"
        return 1
    }

    if [ "$TEST_MODE" -eq 1 ]; then
        log "Test mode: Pi-hole restart skipped"
    else
        log "Restarting Pi-hole container: $PIHOLE_CONTAINER"
        docker restart "$PIHOLE_CONTAINER" >/dev/null || {
            error "Could not restart Pi-hole container"
            return 1
        }
    fi

    log "Pi-hole deployment completed"
    return 0
}

# Plex wants PKCS#12 rather than loose PEM files. Preserve the current bundle in
# old/ before creating the replacement directly from the primary ACME material.
# NPM is another consumer, not a certificate authority in this family tree.

deploy_plex()
{
    domain="$PRIMARY_DOMAIN"
    src=$(certificate_dir "$domain")
    old_dir="$PLEX_DIR/old"
    timestamp=$(date '+%y%m%d%H%M')
    backup="$old_dir/${timestamp}.wildcard.pk12"
    temporary="$PLEX_P12.tmp.$$"

    check_plex_environment
    check_certificate_files "$domain" || return 1

    plex_password=$(read_plex_certificate_password) || {
        error "Could not read Plex PKCS#12 password"
        return 1
    }

    log "Starting Plex certificate deployment"

    mkdir -p "$old_dir" || {
        error "Could not create Plex certificate backup directory"
        return 1
    }

    if [ -f "$PLEX_P12" ]; then
        log "Backing up current Plex certificate: $backup"
        cp -p "$PLEX_P12" "$backup" || {
            error "Could not back up current Plex certificate"
            return 1
        }
    fi

    rm -f "$temporary"
    log "Creating Plex PKCS#12 certificate"

    # A numbered descriptor keeps the passphrase out of both the script and the
    # process argument list. OpenSSL consumes the first line and never sees the
    # rest of Plex's configuration.

    if openssl pkcs12 -export \
        -out "$temporary" \
        -inkey "$src/$domain.key" \
        -in "$src/fullchain.cer" \
        -name "$domain" \
        -certpbe AES-256-CBC \
        -keypbe AES-256-CBC \
        -macalg SHA256 \
        -passout fd:3 3<<EOF
$plex_password
EOF
    then
        unset plex_password
    else
        unset plex_password
        rm -f "$temporary"
        error "Could not create Plex PKCS#12 certificate"
        return 1
    fi

    mv "$temporary" "$PLEX_P12" || {
        rm -f "$temporary"
        error "Could not install Plex PKCS#12 certificate"
        return 1
    }

    if [ "$TEST_MODE" -eq 1 ]; then
        log "Test mode: Plex restart skipped"
    else
        log "Restarting Plex: $PLEX_UNIT"
        /usr/syno/bin/synosystemctl restart "$PLEX_UNIT" || {
            error "Could not restart Plex"
            return 1
        }
    fi

    log "Plex certificate deployment completed"
    return 0
}

# The router has its own import schedule. This function only stages the leaf,
# key and CA under stable Incoming names, again using temporary files first.
# The router decides what happens at 06:00; this script is done before then.

deploy_router()
{
    domain="$PRIMARY_DOMAIN"
    src=$(certificate_dir "$domain")
    cert_tmp="$ROUTER_DST/cert.pem.tmp.$$"
    key_tmp="$ROUTER_DST/privkey.pem.tmp.$$"
    chain_tmp="$ROUTER_DST/chain.pem.tmp.$$"

    check_router_environment
    check_certificate_files "$domain" || return 1
    log "Copying router certificate files to Incoming"
    rm -f "$cert_tmp" "$key_tmp" "$chain_tmp"

    cp "$src/$domain.cer" "$cert_tmp" || { rm -f "$cert_tmp" "$key_tmp" "$chain_tmp"; error "Could not copy router certificate"; return 1; }
    cp "$src/$domain.key" "$key_tmp" || { rm -f "$cert_tmp" "$key_tmp" "$chain_tmp"; error "Could not copy router private key"; return 1; }
    cp "$src/ca.cer" "$chain_tmp" || { rm -f "$cert_tmp" "$key_tmp" "$chain_tmp"; error "Could not copy router chain"; return 1; }

    chmod 600 "$key_tmp" || { rm -f "$cert_tmp" "$key_tmp" "$chain_tmp"; error "Could not set router private-key permissions"; return 1; }

    rm -f "$ROUTER_DST/cert.pem" "$ROUTER_DST/privkey.pem" "$ROUTER_DST/chain.pem"

    mv "$cert_tmp" "$ROUTER_DST/cert.pem" || return 1
    mv "$key_tmp" "$ROUTER_DST/privkey.pem" || return 1
    mv "$chain_tmp" "$ROUTER_DST/chain.pem" || return 1

    log "Router certificate files copied to Incoming"
    return 0
}

# Staging starts from the real renewal recipes because ACME challenge settings
# belong to those recipes. The copy must not retain anything that can install a
# certificate or execute a command after issuance. Clearing both deployment and
# install-certificate state makes the cloned ACME home an issuance sandbox.

sanitize_staging_config()
{
    staging_config=$1
    staging_temporary="$staging_config.tmp.$$"

    sed \
        -e "s|^Le_DeployHook=.*|Le_DeployHook=''|" \
        -e "s|^Le_ReloadCmd=.*|Le_ReloadCmd=''|" \
        -e "s|^Le_PreHook=.*|Le_PreHook=''|" \
        -e "s|^Le_PostHook=.*|Le_PostHook=''|" \
        -e "s|^Le_RenewHook=.*|Le_RenewHook=''|" \
        -e "s|^Le_RealCertPath=.*|Le_RealCertPath=''|" \
        -e "s|^Le_RealCACertPath=.*|Le_RealCACertPath=''|" \
        -e "s|^Le_RealKeyPath=.*|Le_RealKeyPath=''|" \
        -e "s|^Le_RealFullChainPath=.*|Le_RealFullChainPath=''|" \
        "$staging_config" >"$staging_temporary" || {
            rm -f "$staging_temporary"
            error "Could not sanitize staging configuration: $staging_config"
            return 1
        }

    chmod 600 "$staging_temporary" || {
        rm -f "$staging_temporary"
        error "Could not protect staging configuration: $staging_config"
        return 1
    }

    mv "$staging_temporary" "$staging_config" || {
        rm -f "$staging_temporary"
        error "Could not install staging configuration: $staging_config"
        return 1
    }

    return 0
}

# Every configured certificate must have a cloned recipe. A missing recipe would
# otherwise make a partial staging run look more complete than it really was.

sanitize_staging_home()
{
    failed=0

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        staging_config=$(certificate_config "$domain")

        [ -f "$staging_config" ] || {
            error "Staging certificate configuration not found: $staging_config"
            failed=1
            continue
        }

        sanitize_staging_config "$staging_config" || failed=1
    done <<EOF
$CERTIFICATES
EOF

    [ "$failed" -eq 0 ] || return 1
    return 0
}

# Removing a directory tree deserves the same fixed-prefix and numeric-suffix
# checks used by deployment-test cleanup. The staging ACME copy contains account
# and DNS context, so it is always removed rather than retained as test evidence.

remove_staging_directory()
{
    staging_directory=$1
    staging_number=${staging_directory##*.}

    case "$staging_directory" in
        /tmp/certificate-chain-staging.*)
            ;;
        *)
            error "Refusing to remove unexpected staging directory: $staging_directory"
            return 1
            ;;
    esac

    case "$staging_number" in
        ''|*[!0-9]*)
            error "Refusing staging directory with invalid suffix: $staging_directory"
            return 1
            ;;
    esac

    [ -d "$staging_directory" ] || return 0
    rm -rf "$staging_directory"
}

# Exercise issuance without using production CA capacity. The real ACME home is
# copied so the validation recipes and credentials remain identical, then sanitized
# before acme.sh is allowed to run. Backups and deployments stay inside the same
# temporary root. The production database is read only to seed run_test's copy.

run_staging()
(
    STAGING_MODE=1
    TEST_MODE=1
    source_acme_home=$ACME_HOME
    staging_root="/tmp/certificate-chain-staging.$$"
    staging_acme_home="$staging_root/acme.sh"
    staging_backup_dir="$staging_root/backup"

    trap 'remove_staging_directory "$staging_root"' 0
    trap 'exit 1' HUP INT TERM

    require_command cp
    require_command sed

    [ -d "$source_acme_home" ] || die "ACME home not found: $source_acme_home"
    [ -f "$ACME_SH" ] || die "acme.sh not found: $ACME_SH"

    mkdir -p "$staging_acme_home" "$staging_backup_dir" ||
        die "Could not create isolated staging directory: $staging_root"

    log "Creating isolated ACME staging context in: $staging_root"

    cp -R "$source_acme_home"/. "$staging_acme_home" ||
        die "Could not copy ACME context for staging"

    ACME_HOME=$staging_acme_home
    ACME_SH="$ACME_HOME/acme.sh"
    ACME_SERVER=$ACME_STAGING_SERVER
    BACKUP_DIR=$staging_backup_dir

    sanitize_staging_home || return 1

    log "Staging hooks and production install paths disabled"
    renew_all || return 1
    backup_all || return 1
    run_test || return 1
    log "Complete staging certificate chain passed"
    return 0
)

# Test cleanup has one job and one acceptable namespace. Even a future typo must
# not turn a convenient rm -rf into an educational filesystem event.

remove_test_directory()
{
    test_dir=$1

    case "$test_dir" in
        "$BACKUP_DIR"/certificate-chain-test.[0-9]*)
            rm -rf "$test_dir" || {
                error "Could not remove test directory: $test_dir"
                return 1
            }
            ;;
        *)
            error "Refusing to remove unexpected test directory: $test_dir"
            return 1
            ;;
    esac

    return 0
}

# Exercise the real deployment functions against an isolated directory tree and
# a copied NPM database. Service restarts are suppressed by TEST_MODE, but file
# creation, PKCS#12 generation and SQL updates are the real operations.
#
# Success removes the test tree. Failure retains it on purpose so the evidence
# survives long enough to answer why the test failed.

run_test()
(
    TEST_MODE=1
    test_status=0
    source_npm_db=$NPM_DB
    test_dir="$BACKUP_DIR/certificate-chain-test.$$"

    [ -d "$BACKUP_DIR" ] || die "Backup directory not found: $BACKUP_DIR"
    [ -f "$source_npm_db" ] || die "NPM database not found: $source_npm_db"

    mkdir "$test_dir" || die "Could not create test directory: $test_dir"
    log "Creating isolated deployment test in: $test_dir"

    NPM_SSL="$test_dir/npm"
    NPM_DB="$test_dir/database.sqlite"
    PIHOLE_DIR="$test_dir/pihole"
    ROUTER_DST="$test_dir/router"
    PLEX_DIR="$test_dir/plex"
    PLEX_P12="$PLEX_DIR/wildcard.p12"

    mkdir -p "$NPM_SSL" "$PIHOLE_DIR" "$ROUTER_DST" "$PLEX_DIR" ||
        die "Could not create test deployment directories"

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        mkdir -p "$NPM_SSL/npm-$npm_id" ||
            die "Could not create test NPM directory for certificate ID $npm_id"
    done <<EOF
$CERTIFICATES
EOF

    cp "$source_npm_db" "$NPM_DB" ||
        die "Could not copy NPM database for testing"

    deploy_npm || test_status=1
    deploy_pihole || test_status=1
    deploy_router || test_status=1
    deploy_plex || test_status=1

    if [ "$test_status" -ne 0 ]; then
        error "Certificate deployment test failed"

        if [ "$STAGING_MODE" -eq 1 ]; then
            error "Staging test files will be removed with the isolated ACME context"
        else
            error "Test files retained in: $test_dir"
        fi

        return 1
    fi

    remove_test_directory "$test_dir" || return 1
    log "All certificate deployment tests passed"
    return 0
)

# Age-check one known file without descending anywhere. The caller supplies only
# paths generated from the exact naming schemes used elsewhere in this script.

prune_old_file()
{
    old_file=$1

    [ -f "$old_file" ] || return 0

    old_match=$(find "$old_file" -prune -mtime +"$RETENTION_DAYS" -print) || {
        error "Could not inspect file age: $old_file"
        return 1
    }

    [ -n "$old_match" ] || return 0

    log "Removing stale file: $old_file"
    rm -f "$old_file" || {
        error "Could not remove stale file: $old_file"
        return 1
    }

    return 0
}

# Failed tests may leave a useful directory behind. After 90 days it is no
# longer useful, but directory deletion deserves an extra seat belt: both the
# fixed prefix and the numeric process-ID suffix must match before rm -rf runs.

prune_old_test_directory()
{
    old_directory=$1
    test_number=${old_directory##*.}

    case "$old_directory" in
        "$BACKUP_DIR"/certificate-chain-test.*)
            ;;
        *)
            error "Refusing to prune unexpected directory: $old_directory"
            return 1
            ;;
    esac

    case "$test_number" in
        ''|*[!0-9]*)
            return 0
            ;;
    esac

    [ -d "$old_directory" ] || return 0

    old_match=$(find "$old_directory" -prune -mtime +"$RETENTION_DAYS" -print) || {
        error "Could not inspect directory age: $old_directory"
        return 1
    }

    [ -n "$old_match" ] || return 0

    log "Removing stale test directory: $old_directory"
    rm -rf "$old_directory" || {
        error "Could not remove stale test directory: $old_directory"
        return 1
    }

    return 0
}

# Housekeeping deliberately knows only five kinds of script-created debris:
# dated certificate archives, complete ACME-home archives, NPM database copies,
# Plex PKCS#12 copies and old isolated test directories. Anything with a
# surprising name gets to live.
#
# find -mtime is used for age, while shell patterns restrict the candidates to
# direct children with the exact formats produced above. The goal is boring
# bounded cleanup, not a tiny homemade general-purpose deletion framework.

prune_old_data()
{
    failed=0

    require_command find
    log "Starting housekeeping for data older than $RETENTION_DAYS days"

    while IFS=: read -r domain npm_id; do
        [ -n "$domain" ] || continue
        short_name=${domain#\*.}
        short_name=${short_name%%.*}

        for old_file in "$BACKUP_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9]_"$short_name".tar.gz; do
            prune_old_file "$old_file" || failed=1
        done
    done <<EOF
$CERTIFICATES
EOF

    for old_file in "$ACME_HOME_BACKUP_DIR"/acme-home-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar; do
        prune_old_file "$old_file" || failed=1
    done

    for old_file in "$NPM_DB".bak.[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do
        prune_old_file "$old_file" || failed=1
    done

    for old_file in "$PLEX_DIR/old"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].wildcard.pk12; do
        prune_old_file "$old_file" || failed=1
    done

    for old_directory in "$BACKUP_DIR"/certificate-chain-test.*; do
        prune_old_test_directory "$old_directory" || failed=1
    done

    [ "$failed" -eq 0 ] || {
        error "One or more stale items could not be removed"
        return 1
    }

    log "Housekeeping completed"
    return 0
}

# Give every independent deployment target a chance, then return one combined
# failure. NPM being unhappy should be visible, but it need not deny Pi-hole,
# the router or Plex their own fresh files.

deploy_all()
{
    failed=0

    deploy_npm || failed=1
    deploy_pihole || failed=1
    deploy_router || failed=1
    deploy_plex || failed=1

    [ "$failed" -eq 0 ] || {
        error "One or more deployments failed"
        return 1
    }

    return 0
}

# "all" is the scheduled production story in one place. Renewal and per-certificate
# backup are prerequisites; deployments then run as a group; housekeeping follows
# the certificate work, and the complete ACME-home archive is deliberately last so
# it represents the known-good state left behind by the Friday maintenance run.

run_all()
{
    log "Full certificate chain started"
    native_failed=0
    renew_dsm || native_failed=1
    renew_all || return 1
    backup_all || return 1
    deploy_all || return 1
    prune_old_data || return 1
    backup_acme_home || return 1
    [ "$native_failed" -eq 0 ] || { error "ACME chain completed; DSM renewal failed"; return 1; }
    log "Full certificate chain completed successfully"
    return 0
}

# Translate public action names into functions. Keeping dispatch data-free and
# explicit makes an accidental new command impossible to invoke by name alone.

run_action()
{
    action=$1

    case "$action" in
        renew)
            native_failed=0
            renew_dsm || native_failed=1
            renew_all || return 1
            return "$native_failed"
            ;;
        dsmrenew) renew_dsm ;;
        dsmlist) dsm_targets ;;
        backup) backup_all ;;
        acmebackup) backup_acme_home ;;
        npm) deploy_npm ;;
        pihole) deploy_pihole ;;
        router) deploy_router ;;
        plex) deploy_plex ;;
        deploy) deploy_all ;;
        prune) prune_old_data ;;
        all) run_all ;;
        test) run_test ;;
        staging) run_staging ;;
        help|-h|--help) usage ;;
        *)
            error "Unknown action: $action"
            usage >&2
            return 2
            ;;
    esac
}

# Validate privilege once, then process requested actions left to right. A failed
# action is logged and remembered, but later explicitly requested actions still
# run. The final status tells cron or the operator that something went wrong.

main()
{
    overall_status=0
    require_root

    if [ "$#" -eq 0 ]; then
        usage >&2
        return 2
    fi

    for action in "$@"; do
        log "Action started: $action"

        if run_action "$action"; then
            log "Action completed: $action"
        else
            status=$?
            error "Action failed: $action (exit $status)"
            overall_status=$status
        fi
    done

    return "$overall_status"
}

# Keep the function body testable and make its final status the script status.

main "$@"
exit $?
