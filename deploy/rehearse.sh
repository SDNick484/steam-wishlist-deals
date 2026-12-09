#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a throwaway Alpine container
# of the deploy host's release.
#
#   docker run --rm -v "$PWD":/src:ro alpine:3.24 sh /src/deploy/rehearse.sh
#
# It installs ha-deploy (pinned below), then:
#   0. installs the app with the installer of the last commit before release mode (OLD): user steam, everything
#      under /home/steam, the checks in /etc/crontabs/steam beside steam-backlog-triage's. It seeds this app's data
#      there, and the files of the same names steam-backlog-triage writes into the same directory. Then it runs the
#      installer of the commit under test (A), as the host does before adopting: the files move over to the
#      wishlist-deals user, /etc/steam-wishlist-deals, and /var/lib/steam-wishlist-deals; /home/steam is left as
#      it was; the service runs as wishlist-deals; a marker goes into the config, the settings, and the data
#   1. adopts the running install into release mode at A: the build runs unprivileged, the service restarts from
#      /opt/steam-wishlist-deals/current and reports A, the markers survive, the page's refresh runs the release's
#      watcher with the config in /etc; then runs the installer once more, which must leave all of that alone
#   2. deploys a second commit (B) and sees /healthz report B
#   3. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   4. removes what the plain install left in /opt/steam-wishlist-deals and checks that a restart still serves B,
#      and that a cron line, run as cron runs it, runs the release; then runs the installer again and checks it
#      left the releases, the settings, and the service alone
# Prints "ALL OK" last. It tests the commit that is checked out (HEAD), not uncommitted changes.
# What it cannot show: OpenRC as PID 1, the real network (no ITAD or Steam calls: the config keeps its
# placeholder key, so the watcher stops at once and records a "config" failure), and the real settings and data.
set -eu

# The ha-deploy commit this was written against. Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=0a2ec364055f06ce3a30894a8fb5c4d8a86bd080
# The last commit of this repo before release mode: its installer is the one on the host today.
APP_REPO=https://github.com/SDNick484/steam-wishlist-deals
OLD_SHA=1b3188dd6a7ff80f88e89efb9d29d76ad9d02cb5

ID=wishlist-deals
SERVICE=wishlist-deals
SVC_USER=wishlist-deals
DEST=/opt/steam-wishlist-deals
DATA=/var/lib/steam-wishlist-deals
ETC=/etc/steam-wishlist-deals
CFG=$ETC/config.ini
CONFD=/etc/conf.d/wishlist-deals
LOGS=/var/log/steam-wishlist-deals
TAB=/etc/crontabs/wishlist-deals
OLD_HOME=/home/steam
OLD_TAB=/etc/crontabs/steam
PORT=8485
HEALTH=http://127.0.0.1:$PORT/healthz
CHECKOUT=/srv/apps/steam-wishlist-deals
ORIGIN=/srv/origin/steam-wishlist-deals.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json

step() { printf '\n==== %s\n' "$*"; }
dump() {
	# shellcheck disable=SC2012  # newest two by mtime; the deployer names these logs
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2); do
		printf '\n---- %s\n' "$f"; tail -n 60 "$f"
	done
	for f in $LOGS/deals-server.log $LOGS/wishlist.log /tmp/setup-*.log; do
		[ -f "$f" ] && { printf '\n---- %s\n' "$f"; tail -n 30 "$f"; }
	done
	[ -f "$STATE" ] && { printf '\n---- %s\n' "$STATE"; cat "$STATE"; }
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
ok() { printf 'ok: %s\n' "$*"; }
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health() { curl -s -m 5 "$HEALTH${1:-}" 2>/dev/null || true; }
json_get() {  # json_get KEY: a key of the JSON on stdin, or nothing
	python3 -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$1" 2>/dev/null || true
}
health_commit() { health | json_get commit; }
health_build() { health '?deep=1' | json_get build; }
wait_up() {
	for _ in $(seq 100); do [ "$(health | json_get status)" = ok ] && return 0; sleep 0.2; done
	return 1
}
wait_commit() {
	for _ in $(seq 100); do [ "$(health_commit)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }
# The page's server: its pid, the user it runs as, the deals_server.py it was started with, and the directory it
# runs in (current resolved to a release when it started). /proc/<pid>/cwd is read as the service user: root may
# not read another user's without CAP_SYS_PTRACE.
server_pid() {
	for d in /proc/[0-9]*; do
		if tr '\0' ' ' <"$d/cmdline" 2>/dev/null | grep -q '^[^ ]*python[^ ]* [^ ]*/deals_server.py '; then
			echo "${d#/proc/}"
			return 0
		fi
	done
	return 0
}
server_user() { pid=$(server_pid); [ -n "$pid" ] && stat -c %U "/proc/$pid" || true; }
server_file() { pid=$(server_pid); [ -n "$pid" ] && tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n 2p || true; }
server_cwd() { pid=$(server_pid); [ -n "$pid" ] && su-exec $SVC_USER readlink "/proc/$pid/cwd" 2>/dev/null || true; }
runs_from() {  # runs_from FILE CWD
	[ "$(server_user)" = $SVC_USER ] && [ "$(server_file)" = "$1" ] && [ "$(server_cwd)" = "$2" ]
}
where() { echo "user '$(server_user)', file '$(server_file)', in '$(server_cwd)'"; }
markers() {
	grep -q '^# rehearsal marker$' $CFG || fail "$1 lost the marker in $CFG"
	grep -q '^# rehearsal marker$' $CONFD || fail "$1 lost the marker in $CONFD"
	[ "$(cat $DATA/marker)" = marker ] || fail "$1 lost the marker in $DATA"
	python3 -c 'import json, sys; assert json.load(open(sys.argv[1]))["targets"]["9"] == 2.5' $DATA/targets.json ||
		fail "$1 lost the target price moved over from $OLD_HOME"
}
# The command part of the first line of the wishlist-deals crontab, run once as cron runs it: as the user, by
# /bin/sh. The placeholder ITAD key stops the watcher at once with a "config" failure in run_status.json, which
# shows which config and data directory it used; the user's own crontab shows which user.
cron_runs() {
	cmd=$(grep -v '^#' $TAB | sed -n 1p | awk '{ $1 = $2 = $3 = $4 = $5 = ""; sub(/^ +/, ""); print }')
	rm -f $DATA/run_status.json
	su -s /bin/sh $SVC_USER -c "cd /; $cmd" || true
	[ "$(python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["error_class"])' $DATA/run_status.json 2>/dev/null)" = config ]
}
releases_print() {
	readlink $DEST/current
	find $DEST/releases -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}
dest_holds() { find $DEST -mindepth 1 -maxdepth 1 | sed "s#^$DEST/##" | sort | tr '\n' ' '; }

step "What the host already has: OpenRC, BusyBox crond, git, curl"
apk add --no-cache openrc busybox-openrc git curl su-exec python3 >/dev/null
# OpenRC in a container: it needs to believe it has booted, and that the network is provided by the host
printf 'rc_sys="docker"\nrc_provide="loopback net"\n' >>/etc/rc.conf
mkdir -p /run/openrc /etc/logrotate.d && touch /run/openrc/softlevel

step "ha-deploy at ${HA_DEPLOY_SHA%"${HA_DEPLOY_SHA#???????}"}"
git clone -q "$HA_DEPLOY_REPO" /tmp/ha-deploy
git -C /tmp/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /tmp/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 || { cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }

step "The repo: A is the commit under test, B is a good change, C cannot start"
A=$(git -c safe.directory=/src -C /src rev-parse HEAD)
install -d -o deploy -g deploy /srv/origin /srv/apps
git -c safe.directory='*' clone -q --bare file:///src "$ORIGIN"
chown -R deploy:deploy "$ORIGIN"
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/deals_server.py"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/deals_server.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
git_deploy "clone -q -b main $ORIGIN $CHECKOUT"
echo "A=$A B=$B C=$C"

step "0a. the install on the host today: the installer before release mode (${OLD_SHA%"${OLD_SHA#???????}"}), user steam"
git clone -q "$APP_REPO" /tmp/old
git -C /tmp/old -c advice.detachedHead=false checkout -q "$OLD_SHA"
PORT=$PORT CHECK_TIMES=06:15,18:45 NAV=Backlog=/ sh /tmp/old/install/alpine.sh >/tmp/setup-old.log 2>&1 ||
	{ cat /tmp/setup-old.log; fail "the old installer failed"; }
[ "$(server_user)" = steam ] || fail "the old install runs as '$(server_user)', expected steam"
# This app's data, and what steam-backlog-triage keeps in the same directory and crontab
echo '{"version": 1, "targets": {"9": 2.5}}' >$OLD_HOME/exports/targets.json
echo '{"deals": []}' >$OLD_HOME/exports/deals.json
mkdir -p $OLD_HOME/.local/state/wishlist-deals
echo '{"sent": {}}' >$OLD_HOME/.local/state/wishlist-deals/state.json
echo '{"marker": "backlog"}' >$OLD_HOME/exports/steam_backlog.json
echo '{"version": 1, "last_attempt": "2026-11-30T04:15:00Z", "last_ok": null, "consecutive_failures": 2, "error_class": "hltb"}' \
	>$OLD_HOME/exports/run_status.json
chown -R steam:steam $OLD_HOME
cat >>$OLD_TAB <<'EOF'
# BEGIN steam-backlog-triage
15 4 * * 1  /opt/steam-backlog-triage/run-export.sh >> /home/steam/logs/backlog.log 2>&1
# END steam-backlog-triage
EOF
find $OLD_HOME -type f -exec cksum {} + | sort >/tmp/old-home.before
ok "the old install runs as steam, with its data and its checks under /home/steam"

step "0b. the installer of A, over it: the move to the wishlist-deals user and the new directories"
cp -R /src /tmp/app   # a copy, so the installer's git stamp reads a checkout this container owns
sh /tmp/app/install/alpine.sh >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer of A failed"; }
wait_up || fail "the page does not answer on $HEALTH after the installer of A"
runs_from $DEST/deals_server.py $DEST || fail "after the installer of A the page runs with $(where)"
[ "$(health_commit)" = "" ] || fail "a plain install has no COMMIT, but /healthz reports '$(health_commit)'"
[ "$(health_build)" = "${A%"${A#???????}"}" ] || fail "the plain install's build is '$(health_build)', expected A's short hash"
[ -f $DATA/targets.json ] && [ -f $DATA/state.json ] && [ -f $DATA/deals.json ] || fail "the data was not moved over"
[ ! -e $DATA/run_status.json ] || fail "the move copied the run_status.json steam-backlog-triage wrote"
grep -qx "deals_json = $DATA/deals.json" $CFG || fail "the moved config does not point deals_json at $DATA"
find $OLD_HOME -type f -exec cksum {} + | sort | cmp -s - /tmp/old-home.before || fail "the move changed files under $OLD_HOME"
grep -q '^# BEGIN steam-backlog-triage$' $OLD_TAB || fail "the move removed steam-backlog-triage's crontab block"
! grep -q 'steam-wishlist-deals\|wishlist_deals' $OLD_TAB || fail "the move left this app's block in $OLD_TAB"
{ grep -q '^15 6 \* \* \*  cd ' $TAB && grep -q '^45 18 \* \* \*  cd ' $TAB; } || fail "the check times did not carry over to $TAB"
cmp -s /etc/init.d/$SERVICE /src/deploy/wishlist-deals.initd || fail "/etc/init.d/$SERVICE is not deploy/wishlist-deals.initd"
# a relative link, as on the host, carries over and reaches the page
grep -qx 'NAV="Backlog=/"' $CONFD || fail "the saved NAV did not carry over to $CONFD: $(grep '^NAV=' $CONFD)"
tr '\0' ' ' </proc/"$(server_pid)"/cmdline | grep -q -- '--nav Backlog=/ *$' || fail "the page was not started with --nav Backlog=/"
curl -s -m 5 "http://127.0.0.1:$PORT/" | grep -q '"label": "Backlog", "url": "/"' || fail "the page does not carry the Backlog link"
cron_runs || fail "a cron line did not run the watcher with the config in $ETC and the data in $DATA"
echo '# rehearsal marker' >>$CFG
echo '# rehearsal marker' >>$CONFD
su-exec $SVC_USER sh -c "echo marker >$DATA/marker"
markers "the move"
ok "the page runs as $SVC_USER from $DEST; the data, the config, and the check times moved over; /home/steam is as it was"

step "1. adopt at A, over the running plain install"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Wishlist Deals" mode=release repo=SDNick484/steam-wishlist-deals src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$HEALTH
REG
/opt/ha-deploy/bin/ha-deploy-root sync-doas
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml" || fail "deploy/app.toml is not a valid manifest"
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
as_deploy "ha-deploy adopt $ID --sha $A" || fail "adopt failed"
wait_commit "$A" || fail "health reports '$(health_commit)' after adopt, expected A"
[ "$(readlink -f $DEST/current)" = "$DEST/releases/$A" ] || fail "current points at $(readlink -f $DEST/current)"
runs_from $DEST/current/deals_server.py "$DEST/releases/$A" || fail "after adopt the page runs with $(where)"
[ "$(state 's["result"]')" = adopted ] || fail "state file result is $(state 's["result"]')"
[ "$(sed -n 1p $DEST/current/COMMIT)" = "$A" ] || fail "COMMIT in the release is not A"
[ "$(health_build)" = "${A%"${A#???????}"}" ] || fail "the release's build is '$(health_build)', expected A's short hash"
markers adopt
# The page's "Check now" runs the release's watcher with the service's config and data
rm -f $DATA/run_status.json
refresh=$(curl -s -m 30 -X POST "http://127.0.0.1:$PORT/api/deals/refresh" || true)
echo "$refresh" | grep -q 'Set \[itad\] key' || fail "the page's refresh did not reach the watcher with $CFG: $refresh"
[ -f $DATA/run_status.json ] || fail "the page's refresh wrote no run_status.json in $DATA"
before=$(releases_print)
pid=$(server_pid)
sh /tmp/app/install/alpine.sh >/tmp/setup-1.log 2>&1 || { cat /tmp/setup-1.log; fail "the installer failed right after adoption"; }
grep -q 'deployed by ha-deploy' /tmp/setup-1.log || fail "the installer did not say the app is deployed by ha-deploy"
[ "$(releases_print)" = "$before" ] && [ "$(server_pid)" = "$pid" ] || fail "the installer, right after adoption, changed the releases or restarted the service"
markers "the installer, right after adoption,"
ok "adopted: the page runs releases/A as $SVC_USER, health reports A, and the markers survive"

step "2. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/dev/null || fail "deploy of B failed"
wait_commit "$B" || fail "health reports '$(health_commit)', expected B"
runs_from $DEST/current/deals_server.py "$DEST/releases/$B" || fail "after B the page runs with $(where)"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "state file after B: $(state 's')"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B"
ok "deployed B: health reports B from releases/B"

step "3. deploy C, which cannot start: the deployer must put B back"
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/dev/null; then fail "deploy of C reported success"; fi
wait_commit "$B" || fail "health reports '$(health_commit)' after the rollback, expected B"
runs_from $DEST/current/deals_server.py "$DEST/releases/$B" || fail "after the rollback the page runs with $(where)"
[ "$(state 's["result"]')" = rolled_back ] || fail "state file result is $(state 's["result"]')"
[ "$(state '"'"$C"'" in s["bad"]')" = True ] || fail "C is not on the state file's bad list"
markers "the rollback"
ok "C was rolled back: health reports B, C is marked bad, and the markers survive"

step "4. without what the plain install left in $DEST: a restart, a cron line, and then the installer again"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
[ "$(dest_holds)" = "current releases " ] || fail "$DEST holds: $(dest_holds)"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart health reports '$(health_commit)', expected B"
runs_from $DEST/current/deals_server.py "$DEST/releases/$B" || fail "after a restart the page runs with $(where)"
cron_runs || fail "with only $DEST/current, a cron line did not run the watcher"
ok "the service and the checks need only $DEST/current"

before=$(releases_print)
pid=$(server_pid)
cp $CONFD /tmp/confd.before
sh /tmp/app/install/alpine.sh >/tmp/setup-4.log 2>&1 || { cat /tmp/setup-4.log; fail "the installer failed on an adopted host"; }
grep -q 'deployed by ha-deploy' /tmp/setup-4.log || fail "the installer did not say the app is deployed by ha-deploy"
[ "$(releases_print)" = "$before" ] || fail "the installer changed $DEST/releases or $DEST/current"
[ "$(dest_holds)" = "current releases " ] || fail "the installer installed into $DEST: $(dest_holds)"
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/wishlist-deals.initd || fail "the installer replaced the init script"
[ "$(server_pid)" = "$pid" ] || fail "the installer restarted the service"
cmp -s $CONFD /tmp/confd.before || fail "the installer changed $CONFD"
wait_commit "$B" || fail "after the installer health reports '$(health_commit)', expected B"
markers "the installer"
cron_runs || fail "after the installer, a cron line did not run the watcher"
ok "the installer left the releases, the init script, the settings, and the running service alone"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
