#!/bin/sh
# tests/installer/check.sh - run install/alpine.sh over an install of the older layout (user steam, everything under
# /home/steam), again and again, then on a fresh machine and under ha-deploy's release mode, with the system
# commands stubbed, and check what each run must copy, keep, and must not duplicate.
#
# It changes /etc, /opt, /var, /usr/bin and /home, so it only runs where that is safe: inside the python:3.12-alpine
# CI container, or anywhere else when INSTALLER_TEST_OK=1 (a throwaway VM or container). On a machine that isn't
# Alpine, set FAKE_USERS=1 as well: adduser, addgroup and chown are stubbed, since there is no BusyBox adduser,
# and the checks that need a real wishlist-deals user are left out.
#
#   docker run --rm -v "$PWD":/src:ro python:3.12-alpine sh /src/tests/installer/check.sh
#
# git is stubbed too: rev-parse prints a fixed short hash (or fails when STUB_GIT_FAIL=1), so the build stamp
# can be checked on a machine with or without git, and the checkout is never touched.
#
# The installer finishes by running the watcher once as the app user (a dry run that calls the network)
# when the config has no placeholders left. su is stubbed, so that never happens here, and the stubs
# for wget and curl record every call so the test can assert nothing but the local health check ran.
set -eu

SRC=$(cd "$(dirname "$0")/../.." && pwd)
if [ "${INSTALLER_TEST_OK:-}" != 1 ] && [ ! -f /.dockerenv ] && [ ! -f /etc/alpine-release ]; then
  echo "Refusing to run: this changes /etc, /opt, /var and /home. Use a container, or set INSTALLER_TEST_OK=1." >&2
  exit 2
fi

DECOY=/etc/logrotate.d/zz-installer-check-other-app
STUBS=$(mktemp -d)
CALLS=$STUBS/calls.log
: > "$CALLS"
made_alpine_release=0
made_python=0
fail=0
REAL_SU=$(command -v su)
REAL_INSTALL=$(command -v install)

# shellcheck disable=SC2317,SC2329  # runs from the EXIT trap (SC2317 on shellcheck < 0.10, SC2329 after)
cleanup() {
  [ "$made_alpine_release" = 1 ] && rm -f /etc/alpine-release
  [ "$made_python" = 1 ] && rm -f /usr/bin/python3
  rm -f "$DECOY"
  rm -rf "$STUBS"
}
trap cleanup EXIT

ok()  { printf 'ok    %s\n' "$1"; }
bad() { printf 'FAIL  %s\n' "$1" >&2; fail=1; }
check() { # check "description" command...
  desc=$1; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}
count() { grep -c "$1" "$2" || true; }
mode() { stat -c %a "$1"; }
owner() { stat -c %U:%G "$1"; }

# ---- stubs: record the call, do nothing. curl and su are here so that a network call, or the watcher's
# dry run, cannot happen by accident; the test asserts they were never reached for anything but su's dry run.
# git: `rev-parse --short HEAD` answers with a fixed hash, or fails when STUB_GIT_FAIL=1 (no checkout).
cat > "$STUBS/git" <<EOF
#!/bin/sh
echo "git \$*" >> "$CALLS"
[ "\${STUB_GIT_FAIL:-}" = 1 ] && exit 128
case "\$*" in *rev-parse*--short*HEAD*) echo abc1234;; esac
exit 0
EOF
chmod +x "$STUBS/git"
for cmd in apk rc-service rc-update wget curl ip su; do
  cat > "$STUBS/$cmd" <<EOF
#!/bin/sh
echo "$cmd \$*" >> "$CALLS"
exit 0
EOF
  chmod +x "$STUBS/$cmd"
done
if [ "${FAKE_USERS:-}" = 1 ]; then
  for cmd in adduser addgroup chown; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 0\n' "$cmd" "$CALLS" > "$STUBS/$cmd"
    chmod +x "$STUBS/$cmd"
  done
  # install without -o and -g: there is no wishlist-deals user to give files to
  cat > "$STUBS/install" <<EOF
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o|-g) shift 2; continue;; esac
  out="\$out '\$1'"; shift
done
eval "exec $REAL_INSTALL \$out"
EOF
  chmod +x "$STUBS/install"
  # shellcheck disable=SC2016  # the stub's own $1 and $@ must stay literal
  printf '#!/bin/sh\n[ "${1:-}" = wishlist-deals ] && exit 1\nexec /usr/bin/id "$@"\n' > "$STUBS/id"
  chmod +x "$STUBS/id"
fi
PATH="$STUBS:$PATH"
export PATH

[ -f /etc/alpine-release ] || { echo "3.20.0" > /etc/alpine-release; made_alpine_release=1; }
# run-watcher.sh and the init script run /usr/bin/python3, Alpine's; the CI image has its python in /usr/local.
if [ ! -e /usr/bin/python3 ]; then ln -s "$(command -v python3)" /usr/bin/python3; made_python=1; fi

PREFIX=/opt/steam-wishlist-deals
DATA=/var/lib/steam-wishlist-deals
ETC=/etc/steam-wishlist-deals
LOGS=/var/log/steam-wishlist-deals
CFG=$ETC/config.ini
ASKF=$ETC/ask.env
CONFD=/etc/conf.d/wishlist-deals
TAB=/etc/crontabs/wishlist-deals
MIGRATED=$ETC/.migrated-from-home-steam
INIT=/etc/init.d/wishlist-deals
LOGROTATE=/etc/logrotate.d/steam-wishlist-deals
OLD_HOME=/home/steam
OLD_TAB=/etc/crontabs/steam
OLD_SAVED=/etc/steam-wishlist-deals.conf

fresh_machine() {  # nothing of this app or the old layout (matters when this is re-run in the same VM)
  rm -rf "$PREFIX" "$DATA" "$ETC" "$LOGS" "$OLD_HOME"
  rm -f "$CONFD" "$TAB" "$OLD_TAB" "$OLD_SAVED" "$INIT" "$LOGROTATE"
  mkdir -p /etc/crontabs /etc/init.d /etc/logrotate.d /etc/conf.d
}
fresh_machine
# Another app's logrotate file, and every other file already in the directory, must come through untouched.
printf '/var/log/other-app.log {\n    daily\n}\n' > "$DECOY"
(cd /etc/logrotate.d && for f in *; do [ "$f" = steam-wishlist-deals ] || cksum "$f"; done) > "$STUBS/logrotate.before"
cksum "$SRC/deals_server.py" > "$STUBS/server.before"

# ---- an install of the older layout: user steam, config, data, state, and logs under /home/steam, options in
# /etc/steam-wishlist-deals.conf, and a crontab block in /etc/crontabs/steam beside steam-backlog-triage's.
mkdir -p "$OLD_HOME/.config/wishlist-deals" "$OLD_HOME/exports" "$OLD_HOME/.local/state/wishlist-deals" "$OLD_HOME/logs"
cat > "$OLD_HOME/.config/wishlist-deals/config.ini" <<'EOF'
[steam]
profile = 7656119XXXXXXXXXX
api_key =

[itad]
key = YOUR_ITAD_API_KEY
country = US

[rules]
low_tolerance_pct = 3
low_min_discount_pct = 40

[home_assistant]
url =
service = notify.mobile_app_your_phone
deals_page_url =

[output]
deals_json = /home/steam/exports/deals.json
EOF
chmod 600 "$OLD_HOME/.config/wishlist-deals/config.ini"
printf '# ask settings\nANTHROPIC_SEARCH_KEY=test-not-a-key\n' > "$OLD_HOME/.config/wishlist-deals/ask.env"
chmod 600 "$OLD_HOME/.config/wishlist-deals/ask.env"
echo '{"deals": [], "marker": "deals"}' > "$OLD_HOME/exports/deals.json"
echo '{"version": 1, "targets": {"9": 2.5}}' > "$OLD_HOME/exports/targets.json"
echo '{"sent": {"9": "marker"}}' > "$OLD_HOME/.local/state/wishlist-deals/state.json"
# steam-backlog-triage's files in the same directory, including the two names both apps wrote
echo '{"marker": "backlog"}' > "$OLD_HOME/exports/steam_backlog.json"
echo '{"version": 1, "last_attempt": "2026-11-30T04:15:00Z", "last_ok": null, "consecutive_failures": 2, "error_class": "hltb"}' \
  > "$OLD_HOME/exports/run_status.json"
echo '{"marker": "ask log of either app"}' > "$OLD_HOME/exports/ask_log.jsonl"
echo "old log" > "$OLD_HOME/logs/wishlist.log"
find "$OLD_HOME" -type f -exec cksum {} + | sort > "$STUBS/old-home.before"
cat > "$OLD_SAVED" <<'EOF'
SAVED_PORT='8585'
SAVED_CHECK_TIMES='06:15,18:45'
SAVED_NAV='Backlog=http://backlog.example.com:8686/'
EOF
cat > "$OLD_TAB" <<'EOF'
0 3 * * * /usr/local/bin/other-job.sh
# BEGIN steam-backlog-triage
15 4 * * 1  /opt/steam-backlog-triage/run-export.sh >> /home/steam/logs/backlog.log 2>&1
# END steam-backlog-triage
# BEGIN steam-wishlist-deals
15 6 * * *  /usr/bin/python3 /opt/steam-wishlist-deals/wishlist_deals.py >> /home/steam/logs/wishlist.log 2>&1
45 18 * * *  /usr/bin/python3 /opt/steam-wishlist-deals/wishlist_deals.py >> /home/steam/logs/wishlist.log 2>&1
# END steam-wishlist-deals
30 6 * * * /usr/local/bin/another-job.sh
EOF

run() { # run label [VAR=value ...]
  label=$1; shift
  printf '\n--- %s\n' "$label"
  env "$@" sh "$SRC/install/alpine.sh" > "$STUBS/out.$label" 2>&1 || { cat "$STUBS/out.$label" >&2; bad "$label: installer exited non-zero"; return 1; }
  ok "$label: installer exited 0"
}
# The command part of a cron line (after the five time fields), run once as cron would: as the user, by /bin/sh.
cron_run() {  # cron_run LINE_NUMBER_IN_BLOCK
  cmd=$(grep -v '^#' "$TAB" | sed -n "${1}p" | awk '{ $1 = $2 = $3 = $4 = $5 = ""; sub(/^ +/, ""); print }')
  rm -f "$DATA/run_status.json"
  # shellcheck disable=SC2016  # expanded by the user's shell
  "$REAL_SU" -s /bin/sh wishlist-deals -c "cd /var/empty 2>/dev/null || cd /; $cmd" || true
}
run_status_class() {
  python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["error_class"], d["consecutive_failures"])' "$DATA/run_status.json" 2>/dev/null
}

# ================================================================== first run, over the older layout
run first

printf '\n--- the move from /home/steam\n'
check "copies deals.json" cmp -s "$OLD_HOME/exports/deals.json" "$DATA/deals.json"
check "copies targets.json" cmp -s "$OLD_HOME/exports/targets.json" "$DATA/targets.json"
check "copies the watcher's state.json into the data directory" cmp -s "$OLD_HOME/.local/state/wishlist-deals/state.json" "$DATA/state.json"
check "leaves the shared run_status.json behind" test ! -e "$DATA/run_status.json"
check "leaves the shared ask_log.jsonl behind" test ! -e "$DATA/ask_log.jsonl"
check "leaves steam-backlog-triage's files behind" test ! -e "$DATA/steam_backlog.json"
check "copies the config, pointing deals_json at the data directory" sh -c "grep -qx 'deals_json = $DATA/deals.json' '$CFG' && ! grep -q /home/steam '$CFG'"
check "the copied config is otherwise the same" sh -c "grep -v '^deals_json' '$OLD_HOME/.config/wishlist-deals/config.ini' > '$STUBS/a' && grep -v '^deals_json' '$CFG' > '$STUBS/b' && cmp -s '$STUBS/a' '$STUBS/b'"
check "copies ask.env byte for byte" cmp -s "$OLD_HOME/.config/wishlist-deals/ask.env" "$ASKF"
check "marks the move done" test -f "$MIGRATED"
check "leaves every file under /home/steam as it was" sh -c "find '$OLD_HOME' -type f -exec cksum {} + | sort | cmp -s - '$STUBS/old-home.before'"
check "takes PORT, CHECK_TIMES and NAV from the old options file" sh -c "grep -qx 'PORT=\"8585\"' '$CONFD' && grep -qx 'CHECK_TIMES=\"06:15,18:45\"' '$CONFD' && grep -qx 'NAV=\"Backlog=http://backlog.example.com:8686/\"' '$CONFD'"
check "leaves the old options file alone" grep -q "SAVED_PORT='8585'" "$OLD_SAVED"
check "removes this app's block from steam's crontab" sh -c "! grep -q 'steam-wishlist-deals' '$OLD_TAB' && ! grep -q wishlist_deals.py '$OLD_TAB'"
check "keeps steam-backlog-triage's block in steam's crontab" sh -c "grep -qx '# BEGIN steam-backlog-triage' '$OLD_TAB' && grep -q '^15 4 \* \* 1  /opt/steam-backlog-triage/run-export.sh' '$OLD_TAB' && grep -qx '# END steam-backlog-triage' '$OLD_TAB'"
check "keeps the unrelated jobs in steam's crontab" sh -c "grep -qx '0 3 \* \* \* /usr/local/bin/other-job.sh' '$OLD_TAB' && grep -qx '30 6 \* \* \* /usr/local/bin/another-job.sh' '$OLD_TAB'"

printf '\n--- the layout\n'
if [ "${FAKE_USERS:-}" = 1 ]; then
  check "creates the group and the system user (stubbed here)" sh -c "grep -q '^addgroup -S wishlist-deals' '$CALLS' && grep -q '^adduser -S -D -H -h $DATA -s /sbin/nologin -G wishlist-deals wishlist-deals' '$CALLS'"
else
  check "creates the wishlist-deals system user, home the data directory, no login shell" \
    grep -q "^wishlist-deals:.*:$DATA:/sbin/nologin\$" /etc/passwd
  check "the config is root:wishlist-deals, mode 640" test "$(owner "$CFG") $(mode "$CFG")" = "root:wishlist-deals 640"
  check "ask.env belongs to wishlist-deals, mode 400" test "$(owner "$ASKF") $(mode "$ASKF")" = "wishlist-deals:wishlist-deals 400"
  check "the config directory is root:wishlist-deals, mode 750" test "$(owner "$ETC") $(mode "$ETC")" = "root:wishlist-deals 750"
  check "the data directory and its files belong to wishlist-deals" sh -c "[ \"\$(stat -c '%U:%G %a' '$DATA')\" = 'wishlist-deals:wishlist-deals 750' ] && [ -z \"\$(find '$DATA' ! -user wishlist-deals)\" ]"
  check "the log directory belongs to wishlist-deals" test "$(owner "$LOGS")" = wishlist-deals:wishlist-deals
  check "the service user can read the config and ask.env and cannot write either" \
    "$REAL_SU" -s /bin/sh wishlist-deals -c "test -r '$CFG' && test -r '$ASKF' && ! test -w '$CFG' && ! test -w '$ASKF' && ! test -w '$ETC'"
  check "Ask accepts ask.env's mode" sh -c "cd '$SRC' && python3 -c 'import ask, sys; s, line = ask.load_settings(sys.argv[1]); assert \"readable by others\" not in line, line' '$ASKF'"
fi
check "init script is deploy/wishlist-deals.initd" cmp -s "$INIT" "$SRC/deploy/wishlist-deals.initd"
check "init script is executable" test -x "$INIT"
check "crontab of wishlist-deals has the first check time, run from the installed code" \
  grep -qx "15 6 \* \* \*  cd $PREFIX/current 2>/dev/null || cd $PREFIX; ./run-watcher.sh >> $LOGS/wishlist.log 2>&1" "$TAB"
check "crontab of wishlist-deals has the second check time" grep -q '^45 18 \* \* \*  cd ' "$TAB"
check "exactly one BEGIN" test "$(count '^# BEGIN steam-wishlist-deals$' "$TAB")" = 1
check "exactly one END" test "$(count '^# END steam-wishlist-deals$' "$TAB")" = 1
check "the crontab is root's, mode 600" test "$(owner "$TAB") $(mode "$TAB")" = "root:root 600"
check "installed the files with the right modes" sh -c "[ \"\$(stat -c %a '$PREFIX/wishlist_deals.py')\" = 755 ] && [ \"\$(stat -c %a '$PREFIX/deals_server.py')\" = 755 ] && [ \"\$(stat -c %a '$PREFIX/run-watcher.sh')\" = 755 ] && [ \"\$(stat -c %a '$PREFIX/deals.html')\" = 644 ]"
check "installed every top-level file the server and watcher need" sh -c "cd '$SRC' && for f in wishlist_deals.py deals.html run-watcher.sh; do cmp -s \"\$f\" '$PREFIX'/\$f || exit 1; done && grep -v '^BUILD = ' deals_server.py > '$STUBS/srv.a' && grep -v '^BUILD = ' '$PREFIX/deals_server.py' > '$STUBS/srv.b' && cmp -s '$STUBS/srv.a' '$STUBS/srv.b'"
check "installed the Ask modules, mode 644" sh -c "for m in ask access_jwt deals_query; do [ \"\$(stat -c %a '$PREFIX'/\$m.py)\" = 644 ] || exit 1; done"
check "the installed server imports the Ask modules" sh -c "cd '$PREFIX' && python3 -c 'import deals_server, ask, deals_query, access_jwt'"
check "the installed server and watcher compile" sh -c "cd '$PREFIX' && python3 -m py_compile deals_server.py wishlist_deals.py"
check "enabled and restarted the service" sh -c "grep -q '^rc-update add wishlist-deals' '$CALLS' && grep -q '^rc-service wishlist-deals restart' '$CALLS'"
check "enabled and restarted crond" sh -c "grep -q '^rc-update add crond' '$CALLS' && grep -q '^rc-service crond restart' '$CALLS'"
check "with placeholders left, the watcher's dry run is not run" sh -c "! grep -q '^su ' '$CALLS'"

if [ "${FAKE_USERS:-}" != 1 ]; then
  printf '\n--- a cron line, run as cron runs it\n'
  cron_run 1
  # The config still has the ITAD placeholder, so the watcher stops at once, before any network call, and records
  # the failed run: which shows the code, the config, the data directory, and the user the cron line uses.
  check "the cron line runs the installed watcher with the config in $ETC, as wishlist-deals" test "$(run_status_class)" = "config 1"
  check "and the run is in the watcher's log" grep -q 'Set \[itad\] key' "$LOGS/wishlist.log"
  check "run_status.json belongs to wishlist-deals" test "$(owner "$DATA/run_status.json")" = wishlist-deals:wishlist-deals
  rm -f "$DATA/run_status.json"
fi

# ---- the build stamp: the installed server carries the short commit, the checkout is untouched
check "stamps the short commit into the installed server" grep -qx 'BUILD = "abc1234"' "$PREFIX/deals_server.py"
check "the stamped server reports that build" sh -c "cd '$PREFIX' && python3 -c 'import deals_server as d; assert d.build_id() == \"abc1234\", d.build_id()'"
check "the checkout's server file is unchanged" sh -c "cksum '$SRC/deals_server.py' | cmp -s - '$STUBS/server.before'"
check "git was only asked for the short commit" sh -c "grep '^git ' '$CALLS' | grep -v 'rev-parse --short HEAD' | wc -l | grep -qx 0"

# ---- log rotation: one file, only this app's own logs
check "installs logrotate" grep -q 'apk add --no-cache .*logrotate' "$CALLS"
cat > "$STUBS/logrotate.want" <<EOF
$LOGS/deals-server.log $LOGS/wishlist.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
EOF
check "the logrotate file has exactly the expected content" cmp -s "$LOGROTATE" "$STUBS/logrotate.want"
check "no other logrotate file was touched or added" sh -c "cd /etc/logrotate.d && for f in *; do [ \"\$f\" = steam-wishlist-deals ] || cksum \"\$f\"; done | cmp -s - '$STUBS/logrotate.before'"
check "the cron lines write to a log the rotation covers" grep -q "$LOGS/wishlist.log 2>&1\$" "$TAB"

cp "$TAB" "$STUBS/tab.first"
cp "$OLD_TAB" "$STUBS/oldtab.first"

# ================================================================== re-run: nothing given
# The user edits the config and the settings between runs; both must survive untouched. The old home changes too:
# nothing is copied a second time.
sed -i 's/^low_tolerance_pct = 3$/low_tolerance_pct = 7/' "$CFG"
echo "# edited by the user" >> "$CFG"
cp "$CFG" "$STUBS/cfg.before"
echo "# a note of the user's" >> "$CONFD"
cp "$CONFD" "$STUBS/confd.before"
sha256sum "$ASKF" > "$STUBS/ask.sha"
echo '{"version": 1, "targets": {"9": 99}}' > "$OLD_HOME/exports/targets.json"
cp "$DATA/targets.json" "$STUBS/targets.before"
echo "# edited by hand" >> "$LOGROTATE"      # a re-run must put its own file back
: > "$CALLS"
run second

check "keeps the config byte for byte" cmp -s "$CFG" "$STUBS/cfg.before"
check "keeps the settings byte for byte" cmp -s "$CONFD" "$STUBS/confd.before"
check "keeps ask.env byte for byte" sha256sum -c "$STUBS/ask.sha"
check "copies nothing a second time" cmp -s "$DATA/targets.json" "$STUBS/targets.before"
check "re-run: the logrotate file is rewritten identically" cmp -s "$LOGROTATE" "$STUBS/logrotate.want"
check "re-run: the build stamp is still there" grep -qx 'BUILD = "abc1234"' "$PREFIX/deals_server.py"
check "crontab is identical to after the first run" cmp -s "$TAB" "$STUBS/tab.first"
check "steam's crontab is identical to after the first run" cmp -s "$OLD_TAB" "$STUBS/oldtab.first"
if [ "${FAKE_USERS:-}" != 1 ]; then
  check "re-run: the config is still root:wishlist-deals 640" test "$(owner "$CFG") $(mode "$CFG")" = "root:wishlist-deals 640"
  check "re-run: ask.env is still 400" test "$(mode "$ASKF")" = 400
fi

# ================================================================== re-run: change one option, clear another
: > "$CALLS"
run third CHECK_TIMES=08:00 NAV=

check "a given option replaces the one in the settings" sh -c "grep -qx 'CHECK_TIMES=\"08:00\"' '$CONFD' && grep -qx 'NAV=\"\"' '$CONFD'"
check "the other setting and the user's note are kept" sh -c "grep -qx 'PORT=\"8585\"' '$CONFD' && grep -qx '# a note of the user'\"'\"'s' '$CONFD'"
check "each setting is there once" sh -c "[ \"\$(grep -c '^CHECK_TIMES=' '$CONFD')\" = 1 ] && [ \"\$(grep -c '^NAV=' '$CONFD')\" = 1 ]"
check "the new check time reaches cron" sh -c "grep -q '^0 8 \* \* \*  ' '$TAB' && ! grep -q '^15 6 ' '$TAB' && ! grep -q '^45 18 ' '$TAB'"
check "still exactly one block after the third run" test "$(count '^# BEGIN steam-wishlist-deals$' "$TAB")" = 1
check "the block holds one job" test "$(grep -c 'run-watcher.sh' "$TAB")" = 1
check "the config is still untouched" cmp -s "$CFG" "$STUBS/cfg.before"
check "ask.env still untouched after the third run" sha256sum -c "$STUBS/ask.sha"

# ================================================================== re-run: no git
run fourth STUB_GIT_FAIL=1
check "without git the placeholder stays and the server reports unknown" sh -c "grep -q '^BUILD = \"[\$]Format' '$PREFIX/deals_server.py' && cd '$PREFIX' && python3 -c 'import deals_server as d; assert d.build_id() == \"unknown\", d.build_id()'"
check "without git the installed server still compiles and keeps its mode" sh -c "python3 -m py_compile '$PREFIX/deals_server.py' && [ \"\$(stat -c %a '$PREFIX/deals_server.py')\" = 755 ]"

# ================================================================== no network
printf '\n--- network\n'
check "wget was only used for the local health check" sh -c "! grep '^wget ' '$CALLS' | grep -qv '127.0.0.1'"
check "wget did check the local health endpoint" grep -q '^wget .*http://127.0.0.1:8585/healthz' "$CALLS"
check "curl was never called" sh -c "! grep -q '^curl ' '$CALLS'"
check "the only apk call is the package install" sh -c "! grep '^apk ' '$CALLS' | grep -qv 'apk add --no-cache python3 tzdata ca-certificates logrotate'"

# ================================================================== refusals
printf '\n--- refusals\n'
if env 'NAV=bad nav' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "NAV with a space is refused"; else ok "NAV with a space is refused"; fi
if env 'NAV=a|b' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "NAV with a | is refused"; else ok "NAV with a | is refused"; fi
if env 'CHECK_TIMES=25:00' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "a bad check time is refused"; else ok "a bad check time is refused"; fi
if env 'PORT=80a' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "a bad port is refused"; else ok "a bad port is refused"; fi
check "a refused run changed nothing" sh -c "cmp -s '$CFG' '$STUBS/cfg.before' && [ \"\$(grep -c '^# BEGIN' '$TAB')\" = 1 ] && grep -qx 'CHECK_TIMES=\"08:00\"' '$CONFD'"

# ================================================================== under ha-deploy's release mode
printf '\n--- release mode\n'
# What adoption leaves: the code in releases/<sha>, current pointing at it, and the plain install's files gone.
SHA=0123456789abcdef0123456789abcdef01234567
mkdir -p "$PREFIX/releases/$SHA"
HADEPLOY_OUT="$PREFIX/releases/$SHA" sh -c "cd '$SRC' && sh deploy/build.sh"
printf '%s\nSDNick484/steam-wishlist-deals\n' "$SHA" > "$PREFIX/releases/$SHA/COMMIT"
ln -s "releases/$SHA" "$PREFIX/current"
find "$PREFIX" -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
echo "# the release's init script" >> "$INIT"
cp "$INIT" "$STUBS/init.release"
find "$PREFIX" -exec stat -c '%n %F %s %Y %a %U' {} + | sort > "$STUBS/prefix.before"
sed -i 's/^key = YOUR_ITAD_API_KEY$/key = FAKEITADKEY0123456789/' "$CFG"
: > "$CALLS"
run release
check "says the app is deployed by ha-deploy" grep -q 'deployed by ha-deploy' "$STUBS/out.release"
check "leaves the releases and current alone" sh -c "find '$PREFIX' -exec stat -c '%n %F %s %Y %a %U' {} + | sort | cmp -s - '$STUBS/prefix.before'"
check "leaves the init script alone" cmp -s "$INIT" "$STUBS/init.release"
check "does not restart or enable the service" sh -c "! grep -Eq '^rc-(service|update) (add )?wishlist-deals' '$CALLS'"
check "still writes the cron block" test "$(count '^# BEGIN steam-wishlist-deals$' "$TAB")" = 1
check "the dry run uses the release" grep -q "^su -s /bin/sh wishlist-deals -c $PREFIX/current/run-watcher.sh --all --dry-run" "$CALLS"
check "the release reports its commit as the build" sh -c "cd '$PREFIX/current' && python3 -c 'import deals_server as d; assert d.build_id() == \"0123456\" and d.commit() == \"$SHA\"'"
if [ "${FAKE_USERS:-}" != 1 ]; then
  sed -i 's/^key = FAKEITADKEY0123456789$/key = YOUR_ITAD_API_KEY/' "$CFG"
  cron_run 1
  check "a cron line now runs the release, with the same config and data" test "$(run_status_class)" = "config 1"
  rm -f "$DATA/run_status.json"
fi
run release-again CHECK_TIMES=09:30
check "a changed setting under release mode asks for a restart" grep -q "rc-service wishlist-deals restart' to apply" "$STUBS/out.release-again"

# ================================================================== a fresh machine
printf '\n--- fresh install\n'
fresh_machine
: > "$CALLS"
run fresh STEAM_PROFILE=7656119XXXXXXXXXX ITAD_KEY=FAKEITADKEY0123456789 HA_URL=http://ha.example.com:8123 \
  HA_TOKEN=FAKE-NOT-A-TOKEN DEALS_PAGE_URL=https://deals.example.com/
check "writes the config from the given settings" sh -c "grep -q '^profile = 7656119XXXXXXXXXX\$' '$CFG' && grep -q '^key = FAKEITADKEY0123456789\$' '$CFG'"
check "the config points deals_json at the data directory" grep -qx "deals_json = $DATA/deals.json" "$CFG"
check "the config has the default notify service placeholder" grep -q '^service = notify.mobile_app_your_phone$' "$CFG"
check "the config is mode 640" test "$(mode "$CFG")" = 640
check "creates ask.env, mode 400" test "$(mode "$ASKF")" = 400
check "ask.env settings are all empty" sh -c "grep -qE '^[A-Z_]+=' '$ASKF' && ! grep -E '^[A-Z_]+=' '$ASKF' | grep -qvE '^[A-Z_]+=\$'"
check "ask.env lists the seven settings" sh -c "for k in ANTHROPIC_SEARCH_KEY ANTHROPIC_SEARCH_MODEL ASK_DAILY_LIMIT ASK_ACCESS_TEAM ASK_ACCESS_AUD ASK_EMAILS ASK_LAN; do grep -q \"^\$k=\" '$ASKF' || exit 1; done"
check "the default settings" sh -c "grep -qx 'PORT=\"8485\"' '$CONFD' && grep -qx 'CHECK_TIMES=\"10:40,19:40\"' '$CONFD' && grep -qx 'NAV=\"\"' '$CONFD'"
check "the default check times" sh -c "grep -q '^40 10 \* \* \*  ' '$TAB' && grep -q '^40 19 \* \* \*  ' '$TAB'"
check "nothing is moved over, and no marker is written" sh -c "[ ! -e '$MIGRATED' ] && [ ! -e '$DATA/deals.json' ]"
check "steam's crontab is not created" test ! -e "$OLD_TAB"
check "ran the watcher's dry run as the app user, through the stub" grep -q "^su -s /bin/sh wishlist-deals -c $PREFIX/run-watcher.sh --all --dry-run" "$CALLS"
check "wget checked the default port" grep -q '^wget .*http://127.0.0.1:8485/healthz' "$CALLS"

echo
if [ "$fail" = 0 ]; then echo "installer checks passed"; else echo "installer checks FAILED" >&2; fi
exit "$fail"
