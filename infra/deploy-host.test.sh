#!/bin/sh
# End-to-end test of deploy-host-setup.sh, deploy-host-add.sh and ninja-deploy
# over real SSH, sudo and systemd. It creates users, units, sudo rules and
# /srv directories, so it runs only as root on a throwaway machine (CI=true),
# with sshd running. Needs python3, curl and ssh-keygen.
#
# A fake service stands in for a real one: a shell script serving
# {"version": ...} from the version.json next to it (0.0.1 when there is none,
# 0.0.0 when the release holds a file named `broken`). Started with the
# argument `broken`, or from a release that holds a file named `crash`, it
# exits at once.
set -eu

if [ "$(id -u)" -ne 0 ] || [ "${CI:-}" != true ]; then
    echo "deploy-host.test.sh: only as root on a throwaway CI machine (CI=true)" >&2
    exit 1
fi

here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d)
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

cat > /usr/local/bin/fakesvc <<'EOF'
#!/bin/sh
[ "${1:-}" = broken ] && exit 1
d=$(dirname "$(readlink -f "$0")")
[ -e "$d/crash" ] && exit 1
v=$(sed -n 's/.*"version" *: *"v\{0,1\}\([^"]*\)".*/\1/p' "$d/version.json" 2>/dev/null || true)
[ -n "$v" ] || v=0.0.1
[ -e "$d/broken" ] && v=0.0.0
printf '{"status":"ok","version":"%s"}' "$v" > "$RUNTIME_DIRECTORY/healthz"
exec python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$RUNTIME_DIRECTORY"
EOF
chmod 0755 /usr/local/bin/fakesvc
for svc in fakesvc:18080 badsvc:18081; do
    cat > "/etc/systemd/system/${svc%%:*}.service" <<EOF
[Service]
DynamicUser=yes
RuntimeDirectory=${svc%%:*}
Environment=PORT=${svc##*:}
ExecStart=/usr/local/bin/fakesvc
EOF
done
systemctl daemon-reload
systemctl start fakesvc badsvc

version_on() { # <port>: the version the service reports, after up to 10 s
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        v=$(curl -fsS "http://127.0.0.1:$1/healthz" 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p') && [ -n "$v" ] && break
        sleep 1
    done
    echo "${v:-none}"
}
[ "$(version_on 18080)" = 0.0.1 ] || fail "fake service did not start"

# Host setup, twice: it must be safe to run again.
sh "$here/deploy-host-setup.sh" --env staging >/dev/null
sh "$here/deploy-host-setup.sh" --env staging >/dev/null
[ -x /usr/local/sbin/ninja-deploy ] || fail "ninja-deploy not installed"
grep -qx 'ENV=staging' /etc/ninja-deploy/env || fail "env file"
[ "$(getent shadow deploy | cut -d: -f2)" = '*' ] || fail "deploy user password is not *"
ok "host setup, run twice"

ssh-keygen -q -t ed25519 -N '' -C ci-fakesvc -f "$t/key"
ssh-keygen -q -t ed25519 -N '' -C ci-fakesvc-new -f "$t/key2"
ssh-keygen -q -t ed25519 -N '' -C ci-badsvc -f "$t/key3"
ssh-keyscan -t ed25519 127.0.0.1 2>/dev/null > "$t/known_hosts"
remote() { # <key> <command...>
    k=$1; shift
    ssh -i "$k" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR \
        -o UserKnownHostsFile="$t/known_hosts" -o StrictHostKeyChecking=yes deploy@127.0.0.1 "$@"
}
add() { sh "$here/deploy-host-add.sh" "$@"; }

# Adopt the running service into /srv.
cp /usr/local/bin/fakesvc /usr/local/bin/fakesvc-orig
add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key.pub")" --keep 2 \
    --adopt /usr/local/bin/fakesvc v0.0.1 --exec-args '' --link >/dev/null
[ "$(readlink /srv/fakesvc/current)" = /srv/fakesvc/releases/v0.0.1 ] || fail "current after adopt"
systemctl show -p ExecStart --value fakesvc | grep -q 'path=/srv/fakesvc/current/fakesvc' \
    || fail "unit not pointed at current: $(systemctl show -p ExecStart --value fakesvc)"
[ "$(version_on 18080)" = 0.0.1 ] || fail "service unhealthy after adopt"
grep -q '"version":"v0.0.1"' /srv/fakesvc/live.json || fail "live.json after adopt"
[ "$(readlink /usr/local/bin/fakesvc)" = /srv/fakesvc/current/fakesvc ] || fail "--link: no symlink to current"
cmp -s /usr/local/bin/fakesvc.pre-deploy /usr/local/bin/fakesvc-orig || fail "--link: original not kept"
ok "adopt moves a running service into /srv; --link points the old path at current"

# A failed adoption (here, new ExecStart arguments that make it exit) puts the
# old setup back.
if add badsvc --unit badsvc --health-url http://127.0.0.1:18081/healthz \
    --key "$(cat "$t/key3.pub")" --adopt /usr/local/bin/fakesvc v0.0.1 --exec-args broken >/dev/null 2>&1; then
    fail "an adoption whose service does not start succeeded"
fi
[ ! -e /etc/systemd/system/badsvc.service.d/ninja-deploy.conf ] || fail "drop-in left behind"
if [ -e /srv/badsvc/current ] || [ -e /srv/badsvc/releases/v0.0.1 ]; then fail "adoption leftovers"; fi
[ "$(version_on 18081)" = 0.0.1 ] || fail "service not restored after a failed adopt"
ok "failed adoption restores the old setup"

# A service that runs from a directory, as the site runs `node build` in its
# checkout: `/bin/sh app/run` in /opt/fakeweb, reporting ./version.json.
mkdir -p /opt/fakeweb/app
cat > /opt/fakeweb/app/run <<'EOF'
#!/bin/sh
v=$(sed -n 's/.*"version" *: *"v\{0,1\}\([^"]*\)".*/\1/p' version.json 2>/dev/null || true)
[ -n "$v" ] || v=0.0.1
[ -e broken ] && v=0.0.0
printf '{"ok":true,"version":"%s"}' "$v" > "$RUNTIME_DIRECTORY/healthz"
exec python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$RUNTIME_DIRECTORY"
EOF
for svc in fakeweb:18082 badweb:18083; do
    cat > "/etc/systemd/system/${svc%%:*}.service" <<EOF
[Service]
DynamicUser=yes
RuntimeDirectory=${svc%%:*}
Environment=PORT=${svc##*:}
WorkingDirectory=/opt/fakeweb
ExecStart=/bin/sh app/run
EOF
done
systemctl daemon-reload
systemctl start fakeweb badweb
[ "$(version_on 18082)" = 0.0.1 ] || fail "fake web service did not start"

webpkg() { # <version> [broken]: a release tarball, as a release workflow builds it
    rm -rf "$t/web" && mkdir -p "$t/web/fakeweb/app"
    cp /opt/fakeweb/app/run "$t/web/fakeweb/app/"
    printf '{"version":"%s","commit":"c%s","built_at":"x"}\n' "$1" "$1" > "$t/web/fakeweb/version.json"
    [ $# -gt 1 ] && touch "$t/web/fakeweb/broken"
    tar -czf "$t/web-$1.tgz" -C "$t/web" fakeweb
}
ssh-keygen -q -t ed25519 -N '' -C ci-fakeweb -f "$t/key4"
ssh-keygen -q -t ed25519 -N '' -C ci-badweb -f "$t/key5"
webadd() { add fakeweb --unit fakeweb --health-url http://127.0.0.1:18082/healthz --key "$(cat "$t/key4.pub")" "$@"; }

# Refused before anything changes: a tarball of another version, a relative program.
webpkg v0.1.0
webadd --adopt-release "$t/web-v0.1.0.tgz" v0.2.0 --exec-start '/bin/sh app/run' >/dev/null 2>&1 \
    && fail "a tarball of another version adopted"
webadd --adopt-release "$t/web-v0.1.0.tgz" v0.1.0 --exec-start 'sh app/run' >/dev/null 2>&1 \
    && fail "a relative --exec-start accepted"
webadd --adopt-release "$t/web-v0.1.0.tgz" v0.1.0 --exec-args 'app/run' >/dev/null 2>&1 \
    && fail "--adopt-release without --exec-start accepted"
[ ! -e /etc/ninja-deploy/fakeweb.conf ] || fail "a refused adoption left settings behind"
ok "--adopt-release refuses a mismatched tarball or command before changing anything"

webadd --keep 2 --adopt-release "$t/web-v0.1.0.tgz" v0.1.0 --exec-start '/bin/sh app/run' >/dev/null
[ "$(readlink /srv/fakeweb/current)" = /srv/fakeweb/releases/v0.1.0 ] || fail "current after release adopt"
[ "$(systemctl show -p WorkingDirectory --value fakeweb)" = /srv/fakeweb/current ] \
    || fail "WorkingDirectory not current: $(systemctl show -p WorkingDirectory --value fakeweb)"
[ "$(version_on 18082)" = 0.1.0 ] || fail "not serving the adopted release"
grep -q '"version":"v0.1.0","commit":"cv0.1.0"' /srv/fakeweb/live.json || fail "live.json after release adopt: $(cat /srv/fakeweb/live.json)"
[ "$(stat -c %U /srv/fakeweb/releases/v0.1.0/app/run)" = deploy ] || fail "release not owned by deploy"
ok "--adopt-release moves a directory service onto a release in /srv"

webpkg v0.1.1
remote "$t/key4" upload v0.1.1 < "$t/web-v0.1.1.tgz" >/dev/null || fail "upload after release adopt"
remote "$t/key4" activate v0.1.1 >/dev/null || fail "activate after release adopt"
[ "$(version_on 18082)" = 0.1.1 ] || fail "restart did not follow current to v0.1.1"
ok "a deploy after --adopt-release runs the new release's directory"

webpkg v0.1.0 broken
if add badweb --unit badweb --health-url http://127.0.0.1:18083/healthz --key "$(cat "$t/key5.pub")" \
    --health-wait 5 --adopt-release "$t/web-v0.1.0.tgz" v0.1.0 --exec-start '/bin/sh app/run' >/dev/null 2>&1; then
    fail "an unhealthy release adopted"
fi
[ ! -e /etc/systemd/system/badweb.service.d/ninja-deploy.conf ] || fail "drop-in left behind (release)"
if [ -e /srv/badweb/current ] || [ -e /srv/badweb/releases/v0.1.0 ]; then fail "release adoption leftovers"; fi
[ "$(systemctl show -p WorkingDirectory --value badweb)" = /opt/fakeweb ] || fail "WorkingDirectory not restored"
[ "$(version_on 18083)" = 0.0.1 ] || fail "service not restored after a failed release adopt"
ok "failed --adopt-release restores the old directory and command"

package() { # <version> [broken|crash]
    rm -rf "$t/pkg" && mkdir -p "$t/pkg/fakesvc"
    cp /usr/local/bin/fakesvc "$t/pkg/fakesvc/"
    printf '{"version":"%s","commit":"c%s","built_at":"x"}\n' "$1" "$1" > "$t/pkg/fakesvc/version.json"
    [ $# -gt 1 ] && touch "$t/pkg/fakesvc/$2"
    tar -czf "$t/release.tgz" -C "$t/pkg" fakesvc
}

# Deploy over SSH, exactly as the deploy action does.
remote "$t/key" has v0.0.2 && fail "has for a version not on disk"
package v0.0.2
remote "$t/key" upload v0.0.2 < "$t/release.tgz" >/dev/null || fail "upload"
remote "$t/key" activate v0.0.2 >/dev/null || fail "activate"
[ "$(version_on 18080)" = 0.0.2 ] || fail "not serving v0.0.2"
grep -q '"version":"v0.0.2"' /srv/fakesvc/live.json || fail "live.json after deploy"
ok "deploy over SSH: upload, activate, restart through sudo"

package v0.0.3 broken
remote "$t/key" upload v0.0.3 < "$t/release.tgz" >/dev/null
remote "$t/key" activate v0.0.3 >/dev/null 2>&1 && fail "unhealthy release activated"
[ "$(readlink /srv/fakesvc/current)" = /srv/fakesvc/releases/v0.0.2 ] || fail "not rolled back"
[ "$(version_on 18080)" = 0.0.2 ] || fail "not serving v0.0.2 after rollback"
ok "unhealthy release rolls back"

# The key runs ninja-deploy and nothing else; the user may restart its unit only.
out=$(remote "$t/key" id 2>&1) && fail "a shell command ran: $out"
echo "$out" | grep -q 'usage' || fail "unexpected answer to a shell command: $out"
remote "$t/key" list | grep -qx 'v0.0.2 (live)' || fail "list"
runuser -u deploy -- sudo -n systemctl restart ssh 2>/dev/null && fail "deploy may restart another unit"
runuser -u deploy -- sudo -n systemctl status fakesvc.service >/dev/null || fail "deploy may not check its unit"
ok "forced command and sudo rule hold"

# A key already used for one service is refused for another.
if add other --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key.pub")" >/dev/null 2>&1; then
    fail "one key accepted for two services"
fi
[ ! -e /etc/ninja-deploy/other.conf ] || fail "a refused key still left settings behind"
ok "a key cannot serve two services"

# Running add again rotates the key and keeps what is deployed.
add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key2.pub")" --keep 2 >/dev/null
[ "$(grep -c 'ninja-deploy fakesvc"' ~deploy/.ssh/authorized_keys)" = 1 ] || fail "duplicate keys"
remote "$t/key" list >/dev/null 2>&1 && fail "the old key still works"
remote "$t/key2" list | grep -qx 'v0.0.2 (live)' || fail "new key, or the live release changed"
ok "re-running add rotates the key and keeps the live release"
[ "$(readlink /usr/local/bin/fakesvc)" = /srv/fakesvc/current/fakesvc ] || fail "--link changed by a later run"

# --health-wait reaches ninja-deploy's settings; nonsense is refused before anything changes.
add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key2.pub")" --keep 2 --health-wait 120 >/dev/null
grep -qx 'HEALTH_WAIT=120' /etc/ninja-deploy/fakesvc.conf || fail "HEALTH_WAIT not written"
if add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key2.pub")" --health-wait soon >/dev/null 2>&1; then
    fail "--health-wait soon accepted"
fi
grep -qx 'HEALTH_WAIT=120' /etc/ninja-deploy/fakesvc.conf || fail "a refused run changed the settings"
ok "--health-wait is written for ninja-deploy, and checked"

# --smoke-urls reaches ninja-deploy's settings too; a non-loopback URL is refused first.
add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key2.pub")" --keep 2 --health-wait 120 \
    --smoke-urls ' http://127.0.0.1:18080/healthz   http://127.0.0.1:18080/healthz?x=1 ' >/dev/null
grep -qx "SMOKE_URLS='http://127.0.0.1:18080/healthz http://127.0.0.1:18080/healthz?x=1'" /etc/ninja-deploy/fakesvc.conf \
    || fail "SMOKE_URLS not written: $(grep SMOKE /etc/ninja-deploy/fakesvc.conf)"
remote "$t/key2" activate v0.0.2 | grep -q 'smoke checks passed' || fail "activate did not run the smoke checks"
if add fakesvc --unit fakesvc --health-url http://127.0.0.1:18080/healthz \
    --key "$(cat "$t/key2.pub")" --smoke-urls 'https://example.com/' >/dev/null 2>&1; then
    fail "a non-loopback smoke URL accepted"
fi
grep -q "SMOKE_URLS='http://127.0.0.1:18080/healthz " /etc/ninja-deploy/fakesvc.conf || fail "a refused run changed SMOKE_URLS"
ok "--smoke-urls is written for ninja-deploy, checked, and run on activate"

# A release that exits at every start, under Restart=always, with the health
# wait at 120 s. ninja-deploy must see that it is not a slow start and put
# v0.0.2 back long before the wait is over: first when systemd restarts it for
# ever, then when systemd gives up after its default 5 starts in 10 s, which
# can also make it refuse the first restarts of the rollback. Reading the unit
# with `systemctl show` as the deploy user, over SSH, is part of what this proves.
grep -qx 'HEALTH_WAIT=120' /etc/ninja-deploy/fakesvc.conf || fail "the crash tests need the long health wait"
package v0.0.4 crash
remote "$t/key2" upload v0.0.4 < "$t/release.tgz" >/dev/null || fail "upload of the crashing release"
crash_dropin=/etc/systemd/system/fakesvc.service.d/crash-test.conf
crash_deploy() { # <case>: activate v0.0.4; it must fail and leave v0.0.2 live and healthy. Sets $out and $took.
    systemctl daemon-reload
    started=$(date +%s)
    out=$(remote "$t/key2" activate v0.0.4 2>&1) && fail "$1: a release that exits at every start was activated: $out"
    took=$(($(date +%s) - started))
    echo "$out" | sed "s/^/    $1: /"
    echo "$out" | grep -q 'giving up$' || fail "$1: no line saying why it gave up"
    echo "$out" | grep -q '^not healthy after' && fail "$1: a health wait ran out"
    [ "$(echo "$out" | tail -n 1)" = 'rolled back to v0.0.2' ] || fail "$1: the last line is not the rollback"
    [ "$(readlink /srv/fakesvc/current)" = /srv/fakesvc/releases/v0.0.2 ] || fail "$1: current is $(readlink /srv/fakesvc/current)"
    [ "$(version_on 18080)" = 0.0.2 ] || fail "$1: not serving v0.0.2 after the rollback"
    [ "$took" -lt 60 ] || fail "$1: took $took s, not well under the 120 s health wait"
}

printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nRestart=always\nRestartSec=2\n' > "$crash_dropin"
crash_deploy "crash loop"
echo "$out" | grep -Eqx 'crash loop: fakesvc.service restarted 5 times in [0-9]+ s, giving up' || fail "crash loop: no crash loop line"
ok "a crash loop rolls back in $took s of a 120 s health wait"

printf '[Service]\nRestart=always\nRestartSec=100ms\n' > "$crash_dropin"
crash_deploy "start limit"
ok "a unit systemd stopped restarting rolls back in $took s of a 120 s health wait"

# The steps after this script in ci.yml use this host: the unit as it was.
rm -f "$crash_dropin"
systemctl daemon-reload
systemctl reset-failed fakesvc.service 2>/dev/null || true
systemctl show -p Restart --value fakesvc | grep -qx no || fail "the unit's Restart= was not put back"
[ "$(version_on 18080)" = 0.0.2 ] || fail "not serving v0.0.2 with the unit's own settings back"

echo "all deploy-host tests passed"
