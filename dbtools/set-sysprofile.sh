#!/bin/bash
# Set the Dell BIOS SysProfile adn queue the BIOS config job (applied at next reboot).
# Equivalent to:
#   racadm get BIOS.SysProfileSettings.SysProfile
#   racadm set BIOS.SysProfileSettings.SysProfile PerfOptimized
#   racadm jobqueue create BIOS.Setup.1-1 -r none -s TIME_NOW -e TIME_NA
#
# By default it runs in DRY-RUN mode and only shows the current value. Pass -r/--run to apply changes.
#
# Usage: ./set-sysprofile.sh [-r|--run] [-p|--profile PROFILE] host.dc.wmnet [host.dc.wmnet ...]
#   -r, --run              actually apply the change (default: dry-run)
#   -p, --profile PROFILE  profile to set (default: PerfOptimized)
set -u

PROFILE="PerfOptimized"
DRY_RUN=1

usage() {
    echo "Usage: $0 [-r|--run] [-p|--profile PROFILE] host.dc.wmnet ..." >&2
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--run) DRY_RUN=0; shift ;;
        -p|--profile) [ $# -ge 2 ] || usage; PROFILE="$2"; shift 2 ;;
        -h|--help) usage ;;
        --) shift; break ;;
        -*) echo "Unknown option: $1" >&2; usage ;;
        *) break ;;
    esac
done

[ $# -eq 0 ] && usage

if [ "$DRY_RUN" -eq 1 ]; then
    echo "DRY-RUN mode: no changes will be made. Use -r/--run to apply."
fi

command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

read -rsp "mgmt password: " PASS
echo
trap 'unset PASS' EXIT

BIOS="/redfish/v1/Systems/System.Embedded.1/Bios"
JOBS="/redfish/v1/Managers/iDRAC.Embedded.1/Jobs"
FAILED=()

rf() {
    # rf METHOD MGMT_HOST URI [extra curl args...]
    local method="$1" mgmt="$2" uri="$3"
    shift 3
    curl -sfk -u "root:${PASS}" -X "$method" -H 'Content-Type: application/json' "https://${mgmt}${uri}" "$@"
}

for host in "$@"; do
    short="${host%%.*}"
    domain="${host#*.}"
    if [ "$short" = "$host" ]; then
        echo "$host: please pass the FQDN (e.g. ${host}.codfw.wmnet)" >&2
        FAILED+=("$host")
        continue
    fi
    mgmt="${short}.mgmt.${domain}"

    current=$(rf GET "$mgmt" "$BIOS" | jq -r '.Attributes.SysProfile // empty')
    if [ -z "$current" ]; then
        echo "$host: unable to read SysProfile (auth/connection error or not a Dell?)"
        FAILED+=("$host")
        continue
    fi

    if [ "$current" = "$PROFILE" ]; then
        echo "$host: already $current, skipping"
        continue
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "$host: current=$current, would set $PROFILE"
        continue
    fi

    echo "$host: changing $current -> $PROFILE"
    if ! rf PATCH "$mgmt" "$BIOS/Settings" -d "{\"Attributes\":{\"SysProfile\":\"${PROFILE}\"}}" -o /dev/null; then
        echo "$host: FAILED to set SysProfile (pending BIOS job already queued?)"
        FAILED+=("$host")
        continue
    fi

    job=$(rf POST "$mgmt" "$JOBS" -d "{\"TargetSettingsURI\":\"${BIOS}/Settings\"}" -D - -o /dev/null \
          | tr -d '\r' | awk -F': ' 'tolower($1)=="location" {print $2}')
    if [ -z "$job" ]; then
        echo "$host: FAILED to create BIOS job"
        FAILED+=("$host")
        continue
    fi
    echo "$host: job queued ${job##*/}, applies at next reboot"
done

if [ ${#FAILED[@]} -gt 0 ]; then
    echo "Failed (${#FAILED[@]}/$#): ${FAILED[*]}"
    exit 1
fi
