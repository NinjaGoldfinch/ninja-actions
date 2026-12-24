#!/bin/sh
# Exercises infra/deploy.sh against a fake service: a fake `sudo` and a fake
# `systemctl` that "restarts" by publishing the live release's version (or a
# broken answer, or none) on a local HTTP health endpoint, and that reports
# the unit's restart counter and state. Needs python3 and curl.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d)
trap 'kill "$server" 2>/dev/null || true; rm -rf "$t"' EXIT

mkdir -p "$t/etc" "$t/srv/svc/releases" "$t/srv/svc/shared" "$t/bin" "$t/www" "$t/ctl"
echo data > "$t/srv/svc/shared/state.db"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
echo 'ENV=test' > "$t/etc/env"
cat > "$t/etc/svc.conf" <<EOF
UNIT=svc
HEALTH_URL=http://127.0.0.1:$port/healthz
SHARED=state.db
KEEP=2
HEALTH_WAIT=3
EOF

# The deploy user's sudo rule: exactly `systemctl restart svc` and
# `systemctl status svc`. Anything else, `systemctl show` included, is refused.
cat > "$t/bin/sudo" <<'EOF'
#!/bin/sh
[ "$1" = -n ] && shift
case $* in
"systemctl restart svc" | "systemctl status svc")
    AS_ROOT=1
    export AS_ROOT
    exec "$@" ;;
esac
echo "sudo: a password is required" >&2
exit 1
EOF

# The unit. Without this fake, deploy.sh would ask the real systemctl about a
# unit that does not exist, read `inactive`, and give up on every wait.
# `restart` and `status` need the fake sudo; `show` must work without it.
#
# Files in a release say how it behaves once `current` points at it:
#   broken     answers with the wrong version, as if the new process never came up
#   nopage     healthy, but its /page is gone (404)
#   boot       holds N: no answer for N seconds, then healthy (a slow start)
#   crashes    holds N: no answer while the unit restarts N times, then healthy
#   dead       holds N: no answer and ActiveState=failed for N polls, then healthy
# The first `show` after a restart sees the unit as the restart left it; each
# later one sees one more restart, or one more poll, of the N. Once the release
# has come up its file is gone: it starts at once when it is restarted again.
#
# Files in $t/ctl say how the unit behaves, whatever is live:
#   restarts          NRestarts. A restart does not reset it, as systemd does
#                     not when a unit is restarted in the middle of a crash loop
#   refuse-<version>  holds N: the next N restarts of that release are refused
#   show-fails        `show` fails and prints nothing usable, in turn
#   reset             the first crash after a restart starts NRestarts again at 1
cat > "$t/bin/systemctl" <<'EOF'
#!/bin/sh
t=${0%/bin/*}
cur=$(readlink "$t/srv/svc/current")
num() { cat "$1" 2>/dev/null || echo 0; }
up() {
    if [ -e "$cur/broken" ]; then v=0.0.0; else v=${cur##*/v}; fi
    printf '{"status":"ok","version":"%s"}' "$v" > "$t/www/healthz.new"
    mv "$t/www/healthz.new" "$t/www/healthz"
    if [ -e "$cur/nopage" ]; then rm -f "$t/www/page"; else echo ok > "$t/www/page"; fi
}
case $1 in
restart | status) [ -n "${AS_ROOT:-}" ] || { echo "systemctl $1: access denied" >&2; exit 1; } ;;
esac
case $1 in
restart)
    refused=$(num "$t/ctl/refuse-${cur##*/}")
    if [ "$refused" -gt 0 ]; then
        echo $((refused - 1)) > "$t/ctl/refuse-${cur##*/}"
        echo "Job for svc.service failed." >&2
        exit 1
    fi
    echo 0 > "$t/ctl/shows"
    rm -f "$t/www/healthz"
    if [ -e "$cur/boot" ]; then
        (sleep "$(cat "$cur/boot")"; up) >/dev/null 2>&1 &
    elif [ ! -e "$cur/crashes" ] && [ ! -e "$cur/dead" ]; then
        up
    fi ;;
status) echo "svc status" ;;
show)
    [ "$*" = "show -p NRestarts -p ActiveState svc" ] || exit 1
    k=$(($(num "$t/ctl/shows") + 1))
    echo "$k" > "$t/ctl/shows"
    if [ -e "$t/ctl/show-fails" ]; then
        [ $((k % 2)) -eq 1 ] && exit 1
        echo "NRestarts=[not set]"
        echo "ActiveState="
        exit 0
    fi
    restarts=$(num "$t/ctl/restarts") state=active
    if [ -e "$cur/crashes" ] && [ "$k" -gt 1 ] && [ $((k - 1)) -le "$(cat "$cur/crashes")" ]; then
        if [ -e "$t/ctl/reset" ] && [ "$k" -eq 2 ]; then restarts=1; else restarts=$((restarts + 1)); fi
        echo "$restarts" > "$t/ctl/restarts"
        state=activating
        [ $((k - 1)) -eq "$(cat "$cur/crashes")" ] && up && rm "$cur/crashes"
    fi
    if [ -e "$cur/dead" ] && [ "$k" -gt 1 ] && [ $((k - 1)) -le "$(cat "$cur/dead")" ]; then
        state=failed
        [ $((k - 1)) -eq "$(cat "$cur/dead")" ] && up && rm "$cur/dead"
    fi
    echo "NRestarts=$restarts"
    echo "ActiveState=$state" ;;
*) exit 1 ;;
esac
EOF
chmod +x "$t/bin/sudo" "$t/bin/systemctl"
(cd "$t/www" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) &
server=$!

export PATH="$t/bin:$PATH" NINJA_DEPLOY_ETC="$t/etc" NINJA_DEPLOY_SRV="$t/srv"
run() { SSH_ORIGINAL_COMMAND="$*" sh "$here/deploy.sh" svc; }
tarball() { # <version> [broken|nopage|boot=N|crashes=N|dead=N]
    rm -rf "$t/pkg" && mkdir -p "$t/pkg/svc"
    printf '{"version":"%s","commit":"abc%s","built_at":"x"}\n' "$1" "$1" > "$t/pkg/svc/version.json"
    [ $# -gt 1 ] && echo "${2#*=}" > "$t/pkg/svc/${2%%=*}"
    tar -czf - -C "$t/pkg" svc
}
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
live() { readlink "$t/srv/svc/current" | sed 's|.*/||'; }
activate() { # <version>: activate it; $out is what it printed, $rc its status, $took the seconds
    started=$(date +%s)
    rc=0
    out=$(run activate "$1" 2>&1) || rc=$?
    took=$(($(date +%s) - started))
}

for _ in 1 2 3 4 5 6 7 8 9 10; do curl -fs "http://127.0.0.1:$port/" >/dev/null 2>&1 && break; sleep 0.2; done

tarball v1.0.0 | run upload v1.0.0 >/dev/null
run has v1.0.0 || fail "has after upload"
run has v9.9.9 && fail "has for a missing version"
run activate v1.0.0 >/dev/null || fail "first activate"
[ "$(live)" = v1.0.0 ] || fail "live is $(live)"
grep -q '"commit":"abcv1.0.0"' "$t/srv/svc/live.json" || fail "live.json: $(cat "$t/srv/svc/live.json")"
[ "$(cat "$t/srv/svc/releases/v1.0.0/state.db")" = data ] || fail "shared item not linked"
ok "upload, activate, live.json and shared links"

tarball v1.0.0 | run upload v1.0.0 | grep -q 'already on disk' || fail "re-upload not skipped"
ok "re-upload is skipped"

tarball v1.1.0 broken | run upload v1.1.0 >/dev/null
out=$(run activate v1.1.0) && fail "unhealthy activate succeeded"
[ "$(live)" = v1.0.0 ] || fail "not rolled back, live is $(live)"
echo "$out" | grep -q 'rolled back to v1.0.0' || fail "no rollback message: $out"
grep -q '"version":"v1.0.0"' "$t/srv/svc/live.json" || fail "live.json changed by a failed deploy"
ok "unhealthy release rolls back to the previous one"

tarball v1.2.0 | run upload v1.2.0 >/dev/null
run activate v1.2.0 >/dev/null || fail "activate v1.2.0"
run activate v1.0.0 >/dev/null || fail "roll back by activating an older release"
[ "$(live)" = v1.0.0 ] || fail "manual rollback, live is $(live)"
ok "rollback by activating an older release"

sleep 1 # distinct mtimes for pruning
tarball v1.3.0 | run upload v1.3.0 >/dev/null
run activate v1.3.0 >/dev/null || fail "activate v1.3.0"
[ -d "$t/srv/svc/releases/v1.0.0" ] || fail "pruned the previous release"
[ -d "$t/srv/svc/releases/v1.1.0" ] && fail "kept more than KEEP=2 old releases"
run list | grep -qx 'v1.3.0 (live)' || fail "list: $(run list)"
ok "pruning keeps KEEP releases plus the previous one; list marks live"

run activate 'v1.0.0;id' 2>/dev/null && fail "accepted a bad version"
run activate ../x 2>/dev/null && fail "accepted a path"
run rm -rf / 2>/dev/null && fail "accepted an unknown action"
tar -czf - -C "$here" deploy.sh | run upload v2.0.0 2>/dev/null && fail "accepted a release without version.json"
[ -e "$t/srv/svc/releases/v2.0.0" ] && fail "left a bad upload behind"
SSH_ORIGINAL_COMMAND=list sh "$here/deploy.sh" other 2>/dev/null && fail "accepted an unknown service"
ok "rejects bad versions, actions, services and releases"

# SMOKE_URLS: checked once healthy; a failing page rolls back like a failed health check.
echo "SMOKE_URLS='http://127.0.0.1:$port/page'" >> "$t/etc/svc.conf"
tarball v1.4.0 nopage | run upload v1.4.0 >/dev/null
out=$(run activate v1.4.0) && fail "a release whose smoke URL fails was activated"
echo "$out" | grep -q "smoke check failed: http://127.0.0.1:$port/page answered 404" || fail "no smoke failure message: $out"
[ "$(live)" = v1.3.0 ] || fail "not rolled back after a failed smoke check, live is $(live)"
grep -q '"version":"v1.3.0"' "$t/srv/svc/live.json" || fail "live.json changed by a failed smoke check"
tarball v1.5.0 | run upload v1.5.0 >/dev/null
out=$(run activate v1.5.0) || fail "activate with passing smoke URLs: $out"
echo "$out" | grep -q 'smoke checks passed' || fail "no smoke pass message: $out"
[ "$(live)" = v1.5.0 ] || fail "live is $(live) after a passing smoke check"
ok "SMOKE_URLS: a failing page rolls back, passing pages go live"

# A crash loop against a slow start. HEALTH_WAIT is long from here on, as it is
# for a service with slow boots, so giving up early cannot pass for a timeout;
# and the slow start takes longer than giving up does, so nothing here passes
# just by being quick.
wait=20 slow=8
sed -i "s/^HEALTH_WAIT=.*/HEALTH_WAIT=$wait/" "$t/etc/svc.conf"
gave_up_early() { # <case>: the last activate failed well before HEALTH_WAIT, and not by timing out
    [ "$rc" -ne 0 ] || fail "$1: activated: $out"
    echo "$out" | grep -q 'not healthy after' && fail "$1: waited the whole HEALTH_WAIT: $out"
    [ "$took" -lt "$slow" ] || fail "$1: took $took s, no quicker than a slow start: $out"
}

# The counter starts above 0, as it does when a unit has been crash-looping before.
echo 277 > "$t/ctl/restarts"
tarball v2.0.0 crashes=999 | run upload v2.0.0 >/dev/null
activate v2.0.0
gave_up_early "crash loop"
echo "$out" | grep -Eqx 'crash loop: svc restarted 5 times in [0-9]+ s, giving up' || fail "no crash loop line: $out"
echo "$out" | grep -qx 'rolled back to v1.5.0' || fail "crash loop: no rollback message: $out"
[ "$(live)" = v1.5.0 ] || fail "crash loop: live is $(live)"
[ "$(cat "$t/ctl/restarts")" = 282 ] || fail "crash loop: counter is $(cat "$t/ctl/restarts"), not 277 + 5"
ok "a crash loop rolls back after 5 restarts, counted from where the counter stood ($took s of $wait)"

tarball v2.1.0 boot=$slow | run upload v2.1.0 >/dev/null
activate v2.1.0
[ "$rc" -eq 0 ] || fail "a slow start was not activated: $out"
[ "$took" -ge "$slow" ] || fail "the slow start took only $took s"
[ "$(live)" = v2.1.0 ] || fail "slow start: live is $(live)"
ok "a slow start with a steady counter goes live ($took s)"

tarball v2.2.0 crashes=4 | run upload v2.2.0 >/dev/null
activate v2.2.0
[ "$rc" -eq 0 ] || fail "a release that came up after 4 restarts was not activated: $out"
[ "$(live)" = v2.2.0 ] || fail "4 restarts: live is $(live)"
[ "$(cat "$t/ctl/restarts")" = 286 ] || fail "4 restarts: counter is $(cat "$t/ctl/restarts"), not 282 + 4"
ok "4 restarts and then healthy goes live"

tarball v2.3.0 dead=999 | run upload v2.3.0 >/dev/null
activate v2.3.0
gave_up_early "failed unit"
echo "$out" | grep -Eqx 'not running: svc was failed on 3 checks in a row, [0-9]+ s after its restart, giving up' \
    || fail "no line for a failed unit: $out"
echo "$out" | grep -qx 'rolled back to v2.2.0' || fail "failed unit: no rollback message: $out"
[ "$(live)" = v2.2.0 ] || fail "failed unit: live is $(live)"
ok "a unit that stays failed rolls back after 3 polls ($took s of $wait)"

tarball v2.4.0 dead=2 | run upload v2.4.0 >/dev/null
activate v2.4.0
[ "$rc" -eq 0 ] || fail "a unit that was failed on 2 polls, then healthy, was not activated: $out"
[ "$(live)" = v2.4.0 ] || fail "2 failed polls: live is $(live)"
ok "failed on 2 polls and then healthy goes live"

# systemctl show failing, or printing nothing usable, changes nothing: the wait is the old one.
touch "$t/ctl/show-fails"
tarball v2.5.0 crashes=999 | run upload v2.5.0 >/dev/null
activate v2.5.0
rm "$t/ctl/show-fails"
[ "$rc" -ne 0 ] || fail "show fails: activated: $out"
echo "$out" | grep -q 'giving up' && fail "show fails: gave up early: $out"
echo "$out" | grep -q "^not healthy after $wait s" || fail "show fails: no timeout line: $out"
[ "$took" -ge "$wait" ] || fail "show fails: took only $took s of $wait"
echo "$out" | grep -qx 'rolled back to v2.4.0' || fail "show fails: no rollback message: $out"
[ "$(live)" = v2.4.0 ] || fail "show fails: live is $(live)"
ok "systemctl show failing leaves the full HEALTH_WAIT ($took s), then the rollback"

# A counter that drops below where it stood counts from the lower value.
touch "$t/ctl/reset"
tarball v2.6.0 crashes=999 | run upload v2.6.0 >/dev/null
activate v2.6.0
rm "$t/ctl/reset"
gave_up_early "counter reset"
echo "$out" | grep -Eqx 'crash loop: svc restarted 5 times in [0-9]+ s, giving up' || fail "counter reset: no crash loop line: $out"
[ "$(live)" = v2.4.0 ] || fail "counter reset: live is $(live)"
ok "a counter that was reset counts from its new value"

# Out of a crash loop, systemd can refuse the rollback's restart for a few seconds.
echo 2 > "$t/ctl/refuse-v2.4.0"
tarball v2.7.0 crashes=999 | run upload v2.7.0 >/dev/null
activate v2.7.0
[ "$rc" -ne 0 ] || fail "refused rollback restart: activated: $out"
[ "$(cat "$t/ctl/refuse-v2.4.0")" = 0 ] || fail "the rollback's restart was not tried again: $out"
echo "$out" | grep -qx 'rolled back to v2.4.0' || fail "refused rollback restart: no rollback message: $out"
[ "$(live)" = v2.4.0 ] || fail "refused rollback restart: live is $(live)"
curl -fsS "http://127.0.0.1:$port/healthz" | grep -q '"version":"2.4.0"' || fail "v2.4.0 is not serving after its restart was refused twice"
[ "$took" -lt "$wait" ] || fail "refused rollback restart: took $took s"
ok "a rollback whose first restarts are refused still brings the previous release back ($took s)"

# A new release that cannot be restarted at all is rolled back, not left as current.
echo 999 > "$t/ctl/refuse-v2.8.0"
tarball v2.8.0 | run upload v2.8.0 >/dev/null
activate v2.8.0
[ "$rc" -ne 0 ] || fail "a release that could not be restarted was activated: $out"
echo "$out" | grep -Eq '^cannot restart svc: still failing after [0-9]+ s$' || fail "no line for a restart that keeps failing: $out"
echo "$out" | grep -qx 'rolled back to v2.4.0' || fail "restart keeps failing: no rollback message: $out"
[ "$(live)" = v2.4.0 ] || fail "restart keeps failing: live is $(live)"
curl -fsS "http://127.0.0.1:$port/healthz" | grep -q '"version":"2.4.0"' || fail "v2.4.0 is not serving after v2.8.0 could not be restarted"
ok "a release that cannot be restarted rolls back ($took s)"

# The restored release crash-loops as well: no `rolled back to` line, which is
# what the deploy action reads to say that the host rolled back.
echo 999 > "$t/srv/svc/releases/v2.4.0/crashes"
tarball v2.9.0 crashes=999 | run upload v2.9.0 >/dev/null
activate v2.9.0
[ "$rc" -ne 0 ] || fail "unhealthy rollback: activated: $out"
echo "$out" | grep -qx 'ROLLBACK UNHEALTHY: v2.4.0 did not come back either' || fail "no ROLLBACK UNHEALTHY line: $out"
echo "$out" | grep -q 'rolled back to' && fail "unhealthy rollback: printed rolled back to: $out"
[ "$(live)" = v2.4.0 ] || fail "unhealthy rollback: live is $(live)"
[ "$took" -lt "$wait" ] || fail "unhealthy rollback: took $took s"
ok "a restored release that is unhealthy too prints ROLLBACK UNHEALTHY, not rolled back to ($took s)"

echo "all deploy.sh tests passed"
