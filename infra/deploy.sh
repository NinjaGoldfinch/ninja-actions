#!/bin/sh
# ninja-deploy: the only command a CI deploy key can run on a deploy host
# (the production or staging host). Install as /usr/local/sbin/ninja-deploy and
# force it from the deploy user's authorized_keys, one key per service:
#
#   command="/usr/local/sbin/ninja-deploy ninja-monitor",restrict ssh-ed25519 AAAA... ci-ninja-monitor
#
# The client's command arrives in SSH_ORIGINAL_COMMAND:
#
#   has <version>       exit 0 if releases/<version> is already on disk
#   upload <version>    a .tar.gz on stdin (one top-level directory) -> releases/<version>
#   activate <version>  point current at it, restart, health-check; on failure
#                       point current back, restart, and exit 1. The health
#                       check waits up to HEALTH_WAIT seconds for a slow start,
#                       but gives up early on a unit that keeps exiting (see
#                       CRASH_RESTARTS and DEAD_POLLS below)
#   list                releases on disk, newest first, the live one marked
#
# Layout, per service:
#   /srv/<service>/releases/<version>/   unpacked release, with version.json
#   /srv/<service>/current -> releases/<version>
#   /srv/<service>/shared/               config and data that outlive a release
#   /srv/<service>/live.json             what is live, written after a healthy deploy
#
# Settings, all root-owned:
#   /etc/ninja-deploy/env              ENV=prod (or staging)
#   /etc/ninja-deploy/<service>.conf   UNIT=, HEALTH_URL=, optional SHARED=, KEEP=5, HEALTH_WAIT=30,
#                                      SMOKE_URLS= (loopback URLs that must answer 2xx once healthy)
#
# The deploy user needs sudo for exactly `systemctl restart <unit>` and
# `systemctl status <unit>`, nothing else. `systemctl show`, which the health
# check reads the unit with, needs no privilege and runs without sudo.
set -eu
set -f
umask 022

# When the health check stops waiting for a unit that will not come up, however
# long HEALTH_WAIT is. Constants, not settings:
#   CRASH_RESTARTS  systemd has restarted the unit this many times since the wait
#                   began (a crash loop). Fewer, and then healthy, still passes.
#   DEAD_POLLS      the unit was `failed` or `inactive` on this many polls in a
#                   row (systemd has stopped trying). One poll is not enough:
#                   newer systemd versions pass through these states between
#                   restarts.
# A slow start keeps one process running, so neither matches it and it gets the
# whole HEALTH_WAIT.
readonly CRASH_RESTARTS=5 DEAD_POLLS=3

die() { echo "ninja-deploy: $*" >&2; exit 1; }

service=${1:-}
case $service in '' | *[!a-z0-9-]*) die "bad service name" ;; esac

# Overridable for infra/deploy.test.sh only; sshd passes no client environment
# through a `restrict`ed forced command.
etc=${NINJA_DEPLOY_ETC:-/etc/ninja-deploy}
srv=${NINJA_DEPLOY_SRV:-/srv}

[ -r "$etc/env" ] || die "no $etc/env"
[ -r "$etc/$service.conf" ] || die "unknown service $service"
ENV='' UNIT='' HEALTH_URL='' SHARED='' KEEP=5 HEALTH_WAIT=30 SMOKE_URLS=''
# shellcheck disable=SC1090,SC1091 # root-owned settings files
. "$etc/env"
# shellcheck disable=SC1090
. "$etc/$service.conf"
if [ -z "$ENV" ] || [ -z "$UNIT" ] || [ -z "$HEALTH_URL" ]; then
    die "incomplete settings for $service"
fi

root=$srv/$service
releases=$root/releases
[ -d "$releases" ] || die "$releases does not exist"

# shellcheck disable=SC2086 # split the client's command into words; globbing is off
set -- ${SSH_ORIGINAL_COMMAND:-}
action=${1:-}
version=${2:-}

need_version() {
    printf '%s' "$version" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' \
        || die "bad version '$version' (want a tag such as v1.2.3)"
}

# Value of a top-level "key": "string" in a one-line JSON document.
json_field() { printf '%s' "$2" | sed -n "s/.*\"$1\" *: *\"\\([^\"]*\\)\".*/\\1/p"; }

# The unit's restart counter and state into $restarts and $state, read without
# sudo. Either is left empty when systemctl fails or prints nothing usable, and
# healthy() then waits as if it had not asked.
unit_state() {
    restarts='' state=''
    props=$(systemctl show -p NRestarts -p ActiveState "$UNIT" 2>/dev/null) || return 0
    restarts=$(printf '%s\n' "$props" | sed -n -e 's/^NRestarts=\([1-9][0-9]\{0,8\}\)$/\1/p' -e 's/^NRestarts=0$/0/p' | head -n 1)
    state=$(printf '%s\n' "$props" | sed -n 's/^ActiveState=\([a-z][a-z]*\)$/\1/p' | head -n 1)
}

# Poll the health endpoint for up to HEALTH_WAIT seconds. If it reports a version, it must
# be the one we expect, so the old process still answering does not count.
#
# After each failed poll, look at the unit as well, and give up early on a crash
# loop or a unit systemd has stopped restarting (CRASH_RESTARTS and DEAD_POLLS,
# at the top). The health check comes first, so a service that answers correctly
# is healthy whatever its counter says. Restarts are counted from what the
# counter read when this wait began, never from 0: systemd keeps the old count
# when a unit is restarted by hand in the middle of a crash loop, as the
# rollback does. A counter that drops has been reset, and counts from there.
healthy() {
    want=${1#v}
    i=0 body='' dead=0
    began=$(date +%s)
    unit_state
    base=$restarts
    while [ "$i" -lt "$HEALTH_WAIT" ]; do
        if body=$(curl -fsS --max-time 2 "$HEALTH_URL" 2>/dev/null); then
            got=$(json_field version "$body")
            if [ -z "$got" ] || [ "${got#v}" = "$want" ]; then
                echo "healthy: $body"
                return 0
            fi
        fi
        unit_state
        if [ -n "$restarts" ]; then
            if [ -z "$base" ] || [ "$restarts" -lt "$base" ]; then base=$restarts; fi
            if [ "$((restarts - base))" -ge "$CRASH_RESTARTS" ]; then
                echo "crash loop: $UNIT restarted $((restarts - base)) times in $(($(date +%s) - began)) s, giving up"
                return 1
            fi
        fi
        case $state in
        failed | inactive) dead=$((dead + 1)) ;;
        *) dead=0 ;;
        esac
        if [ "$dead" -ge "$DEAD_POLLS" ]; then
            echo "not running: $UNIT was $state on $dead checks in a row, $(($(date +%s) - began)) s after its restart, giving up"
            return 1
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "not healthy after $HEALTH_WAIT s; last response: ${body:-none}"
    return 1
}

# After the health check: each of SMOKE_URLS must answer 2xx, with three tries a
# second apart, so a release whose health check passes but whose pages fail
# still rolls back. Only pages that depend on nothing else belong here: one
# that needs another service would roll back a good release during its outage.
smoke() {
    for url in $SMOKE_URLS; do
        n=0
        while :; do
            code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$url" 2>/dev/null) || true
            case $code in 2??) break ;; esac
            n=$((n + 1))
            if [ "$n" -ge 3 ]; then
                echo "smoke check failed: $url answered ${code:-nothing}"
                return 1
            fi
            sleep 1
        done
    done
    [ -z "$SMOKE_URLS" ] || echo "smoke checks passed: $SMOKE_URLS"
}

point_current_at() {
    ln -sfn "$1" "$root/current.new"
    mv -T "$root/current.new" "$root/current"
}

# Restart the unit; a failed restart is tried again every 2 s for about 20 s.
# By default systemd refuses a start when a unit has started 5 times within
# 10 s, so the restart that rolls back out of a crash loop can be refused, and
# 20 s outlasts that window. (reset-failed would clear it at once, but the sudo
# rule covers restart and status only.) Returns 1 if the unit still cannot be
# restarted; the callers decide what that means, so it must not end the script.
restart() {
    asked=$(date +%s)
    until sudo -n systemctl restart "$UNIT"; do
        waited=$(($(date +%s) - asked))
        if [ "$waited" -ge 20 ]; then
            echo "cannot restart $UNIT: still failing after $waited s"
            return 1
        fi
        echo "restart of $UNIT failed, trying again in 2 s"
        sleep 2
    done
}

case $action in
has)
    need_version
    [ -d "$releases/$version" ]
    ;;

upload)
    need_version
    if [ -e "$releases/$version" ]; then
        cat >/dev/null
        echo "$version is already on disk"
        exit 0
    fi
    tmp=$(mktemp -d "$releases/.upload.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    tar -xzf - -C "$tmp" --strip-components=1 --no-same-owner
    [ -f "$tmp/version.json" ] || die "the release has no version.json"
    chmod 0755 "$tmp"
    mv -T "$tmp" "$releases/$version"
    trap - EXIT
    echo "uploaded $version"
    ;;

activate)
    need_version
    exec 9>"$root/.deploy.lock"
    flock -n 9 || die "another deploy of $service is running"
    target=$releases/$version
    [ -d "$target" ] || die "$version is not on disk; upload it first"
    previous=$(readlink "$root/current" 2>/dev/null || true)

    for item in $SHARED; do
        ln -sfn "$root/shared/$item" "$target/$item"
    done

    echo "activating $service $version on $ENV (was ${previous##*/})"
    point_current_at "$target"
    # A release that cannot be restarted is unhealthy, and rolled back like one.
    if restart && healthy "$version" && smoke; then
        commit=$(json_field commit "$(cat "$target/version.json")")
        now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        printf '{"service":"%s","env":"%s","version":"%s","commit":"%s","deployed_at":"%s"}\n' \
            "$service" "$ENV" "$version" "$commit" "$now" > "$root/live.json"
        echo "live: $(cat "$root/live.json")"

        # Keep the newest $KEEP releases, never the live one or the one before it.
        # shellcheck disable=SC2012 # release names are validated tags
        ls -1t "$releases" | tail -n +"$((KEEP + 1))" | while read -r old; do
            [ "$releases/$old" = "$target" ] || [ "$releases/$old" = "$previous" ] && continue
            rm -rf "${releases:?}/$old"
            echo "removed old release $old"
        done
        exit 0
    fi

    sudo -n systemctl status "$UNIT" || true
    if [ -n "$previous" ] && [ "$previous" != "$target" ] && [ -d "$previous" ]; then
        echo "rolling back: $version -> ${previous##*/}"
        point_current_at "$previous"
        # If this restart fails too, the health check still says how things stand.
        restart || true
        if healthy "${previous##*/}"; then
            echo "rolled back to ${previous##*/}"
        else
            echo "ROLLBACK UNHEALTHY: ${previous##*/} did not come back either"
        fi
    else
        echo "no previous release to roll back to"
    fi
    exit 1
    ;;

list)
    live=$(readlink "$root/current" 2>/dev/null || true)
    # shellcheck disable=SC2012 # release names are validated tags
    ls -1t "$releases" | while read -r r; do
        if [ "$releases/$r" = "$live" ]; then echo "$r (live)"; else echo "$r"; fi
    done
    ;;

*)
    die "usage: has|upload|activate <version>, or list"
    ;;
esac
