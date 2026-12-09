#!/bin/sh
# install/alpine.sh - install Steam Wishlist Deals on Alpine Linux (OpenRC + BusyBox crond).
#
# Run as root from a checkout of this repository:
#   git clone https://github.com/SDNick484/steam-wishlist-deals.git
#   cd steam-wishlist-deals && sh install/alpine.sh
#
# Settings used to fill in the config on first install (environment variables; anything left
# out gets a placeholder you can edit later in /etc/steam-wishlist-deals/config.ini):
#   STEAM_PROFILE    SteamID64 or profile URL
#   ITAD_KEY         IsThereAnyDeal API key (https://isthereanydeal.com/apps/my/)
#   STEAM_API_KEY    only needed if STEAM_PROFILE is a custom URL name
#   HA_URL           Home Assistant base URL, e.g. http://homeassistant.local:8123
#   HA_TOKEN         Home Assistant long-lived access token
#   HA_SERVICE       notify service, e.g. notify.mobile_app_my_phone
#   DEALS_PAGE_URL   where tapping a notification goes, e.g. https://deals.example.com/
# Install options, kept in /etc/conf.d/wishlist-deals (given here, they replace the value there):
#   CHECK_TIMES      daily check times, local time (default "10:40,19:40"; Steam sales start 10:00 PT)
#   PORT             deals page port (default 8485)
#   NAV              header link to another page, LABEL=URL with no spaces
#   TZ_NAME          set the system time zone, e.g. America/New_York (default: leave as is)
#
# Where things go:
#   /opt/steam-wishlist-deals             the code (under ha-deploy's release mode: .../current, see below)
#   /etc/steam-wishlist-deals/config.ini  the watcher's config, root-owned, readable by the service user
#   /etc/steam-wishlist-deals/ask.env     Ask (AI search) settings, created empty, so Ask stays off
#   /etc/conf.d/wishlist-deals            PORT, CHECK_TIMES, and NAV
#   /var/lib/steam-wishlist-deals         deals.json, targets.json, run_status.json, ask_log.jsonl, state.json
#   /var/log/steam-wishlist-deals         the page's and the watcher's logs, rotated weekly
#   /etc/crontabs/wishlist-deals          the checks, at CHECK_TIMES
# The service and the checks run as the unprivileged system user wishlist-deals.
#
# An install from before this layout (user steam, everything under /home/steam) is moved over once: this app's own
# files are copied, never moved, and /home/steam and the steam user are left as they were. See the README's
# "Moving from /home/steam".
#
# Under ha-deploy's release mode (deploy/app.toml) the code is /opt/steam-wishlist-deals/releases/<sha>, with
# /opt/steam-wishlist-deals/current pointing at the running one. This installer then leaves the code, the init
# script, and the running service alone, and still keeps the user, the config, the cron lines, and log rotation.
#
# Safe to re-run: code is updated, the config, ask.env, and the data are kept.
set -eu

SRC=$(cd "$(dirname "$0")/.." && pwd)
PREFIX=/opt/steam-wishlist-deals
APP_USER=wishlist-deals
DATA_DIR=/var/lib/steam-wishlist-deals
ETC_DIR=/etc/steam-wishlist-deals
CFG=$ETC_DIR/config.ini
ASKF=$ETC_DIR/ask.env
CONFD=/etc/conf.d/wishlist-deals
LOG_DIR=/var/log/steam-wishlist-deals
TAB=/etc/crontabs/$APP_USER
# The layout before this one: kept as it is, read once by the move-over.
OLD_HOME=/home/steam
OLD_SAVED=/etc/steam-wishlist-deals.conf
OLD_TAB=/etc/crontabs/steam
MIGRATED=$ETC_DIR/.migrated-from-home-steam

say() { printf '\n==> %s\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ -f /etc/alpine-release ] || { echo "This installer is for Alpine Linux. See the README for other systems."; exit 1; }

RELEASE=0
if [ -e "$PREFIX/current" ] || [ -L "$PREFIX/current" ]; then RELEASE=1; fi
if [ "$RELEASE" = 1 ]; then APP_DIR=$PREFIX/current; else APP_DIR=$PREFIX; fi

# ---------------------------------------------------------------- options
# conf_get FILE KEY: the last KEY=value in FILE, without surrounding quotes; nothing when absent.
conf_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1 | sed "s/^[\"']//; s/[\"']\$//"; }
C_PORT=""; C_CHECK_TIMES=""; C_NAV=""
if [ -f "$CONFD" ]; then
  C_PORT=$(conf_get "$CONFD" PORT); C_CHECK_TIMES=$(conf_get "$CONFD" CHECK_TIMES); C_NAV=$(conf_get "$CONFD" NAV)
elif [ -f "$OLD_SAVED" ]; then
  # The options an older install remembered, read once to start /etc/conf.d/wishlist-deals.
  C_PORT=$(conf_get "$OLD_SAVED" SAVED_PORT); C_CHECK_TIMES=$(conf_get "$OLD_SAVED" SAVED_CHECK_TIMES)
  C_NAV=$(conf_get "$OLD_SAVED" SAVED_NAV)
fi
PORT="${PORT:-${C_PORT:-8485}}"
CHECK_TIMES="${CHECK_TIMES:-${C_CHECK_TIMES:-10:40,19:40}}"
NAV="${NAV-${C_NAV:-}}"
TZ_NAME="${TZ_NAME:-}"

case "$NAV" in *[[:space:]\'\"\|\&\\]*) echo "NAV must not contain spaces, quotes, |, &, or backslashes."; exit 1;; esac
case "$PORT" in ""|*[!0-9]*) echo "PORT must be a number."; exit 1;; esac
CRON_LINES=""
for t in $(echo "$CHECK_TIMES" | tr ',' ' '); do
  h=${t%%:*}; m=${t##*:}
  case "$h:$m" in [0-9]:[0-5][0-9]|[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) echo "Bad time in CHECK_TIMES: $t"; exit 1;; esac
  # The code that is installed when cron runs: the release current points at, else the plain install.
  CRON_LINES="$CRON_LINES$(printf '%d %d * * *  cd %s/current 2>/dev/null || cd %s; ./run-watcher.sh >> %s/wishlist.log 2>&1' "${m#0}" "${h#0}" "$PREFIX" "$PREFIX" "$LOG_DIR")
"
done
[ -n "$CRON_LINES" ] || { echo "CHECK_TIMES is empty."; exit 1; }

say "Installing packages"
apk add --no-cache python3 tzdata ca-certificates logrotate >/dev/null </dev/null

if [ -n "$TZ_NAME" ]; then
  say "Setting time zone to $TZ_NAME"
  cp "/usr/share/zoneinfo/$TZ_NAME" /etc/localtime
  echo "$TZ_NAME" > /etc/timezone
fi

say "Creating the unprivileged '$APP_USER' system user"
grep -q "^$APP_USER:" /etc/group || addgroup -S "$APP_USER"
id "$APP_USER" >/dev/null 2>&1 || adduser -S -D -H -h "$DATA_DIR" -s /sbin/nologin -G "$APP_USER" "$APP_USER"
install -d -m 0755 "$PREFIX"
install -d -o root -g "$APP_USER" -m 0750 "$ETC_DIR"
install -d -o "$APP_USER" -g "$APP_USER" -m 0750 "$DATA_DIR" "$LOG_DIR"

# ---------------------------------------------------------------- the move from /home/steam, once
# Only this app's own files, copied and never over one that is already there. run_status.json and ask_log.jsonl
# are left behind: steam-backlog-triage wrote files of the same names into the same directory, so they may not be
# this app's. The watcher writes a new run_status.json at its next run; Ask's daily count starts again.
copy_once() {  # copy_once FROM TO
  if [ -f "$1" ] && [ ! -e "$2" ]; then cp -p "$1" "$2" && echo "    $1 -> $2"; fi
  return 0
}
if [ ! -e "$MIGRATED" ] && { [ -d "$OLD_HOME/.config/wishlist-deals" ] || [ -f "$OLD_HOME/exports/deals.json" ]; }; then
  say "Copying this app's files over from $OLD_HOME ($OLD_HOME is left as it is)"
  copy_once "$OLD_HOME/exports/deals.json" "$DATA_DIR/deals.json"
  copy_once "$OLD_HOME/exports/targets.json" "$DATA_DIR/targets.json"
  copy_once "$OLD_HOME/.local/state/wishlist-deals/state.json" "$DATA_DIR/state.json"
  if [ -f "$OLD_HOME/.config/wishlist-deals/config.ini" ] && [ ! -e "$CFG" ]; then
    copy_once "$OLD_HOME/.config/wishlist-deals/config.ini" "$CFG"
    # deals.json now lives in the data directory, which is also what the service serves.
    sed -i "s|^deals_json *=.*|deals_json = $DATA_DIR/deals.json|" "$CFG"
  fi
  copy_once "$OLD_HOME/.config/wishlist-deals/ask.env" "$ASKF"
  printf '# Written by install/alpine.sh after copying this app'"'"'s files from %s. Remove it to copy again\n# (a file that is already here is never replaced).\n' "$OLD_HOME" > "$MIGRATED"
fi
# The old crontab block ran the watcher as steam from the old paths; the checks now run from TAB below.
if [ -f "$OLD_TAB" ] && grep -q '^# BEGIN steam-wishlist-deals$' "$OLD_TAB"; then
  sed -i '/^# BEGIN steam-wishlist-deals$/,/^# END steam-wishlist-deals$/d' "$OLD_TAB"
  echo "Removed the steam-wishlist-deals block from $OLD_TAB"
fi

# ---------------------------------------------------------------- code
if [ "$RELEASE" = 1 ]; then
  say "$PREFIX/current exists: the app is deployed by ha-deploy, so $PREFIX and the running service are left as they are"
else
  say "Installing to $PREFIX"
  install -m 0755 "$SRC/wishlist_deals.py" "$SRC/deals_server.py" "$SRC/run-watcher.sh" "$PREFIX/"
  install -m 0644 "$SRC/deals.html" "$SRC/deals_query.py" "$SRC/access_jwt.py" "$SRC/ask.py" "$PREFIX/"
  # Stamp the build id into the INSTALLED server only (never the checkout): the short commit this checkout is at.
  # Without git, or outside a checkout, the placeholder stays and the server reports "unknown".
  BUILD_ID=$(git -c safe.directory="$SRC" -C "$SRC" rev-parse --short HEAD 2>/dev/null) || BUILD_ID=""
  case "$BUILD_ID" in
    ""|*[!0-9a-f]*) ;;
    *) if grep -q '^BUILD = "[$]Format' "$PREFIX/deals_server.py"; then
         sed -i "s|^BUILD = .*|BUILD = \"$BUILD_ID\"|" "$PREFIX/deals_server.py"
         chmod 0755 "$PREFIX/deals_server.py"
         echo "Build $BUILD_ID"
       fi;;
  esac
  chown -R root:root "$PREFIX"
fi

# ---------------------------------------------------------------- config
if [ ! -f "$CFG" ]; then
  say "Writing $CFG"
  umask 027
  cat > "$CFG" <<EOF
[steam]
# SteamID64 (17 digits), profile URL, or custom URL name.
profile = ${STEAM_PROFILE:-https://steamcommunity.com/id/yourname/}
# Only needed if profile is a custom URL name instead of a SteamID64.
api_key = ${STEAM_API_KEY:-}

[itad]
key = ${ITAD_KEY:-YOUR_ITAD_API_KEY}
country = US
# Leave both blank to consider every store ITAD tracks. Names as ITAD shows them.
only_shops =
exclude_shops =

[rules]
# Alert when the best price is within this % of the all-time low (0 = at or below it).
low_tolerance_pct = 0
# Ignore all-time lows with a smaller discount than this % (0 = off).
low_min_discount_pct = 40
# Alert on any discount at least this deep, low or not (0 = off).
big_discount_pct = 0
# Alert when a wishlist game shows up in a live bundle.
bundles = true
# Only alert for games in your top N wishlist ranks (0 = all).
top_n = 0

[targets]
# Legacy: target prices are now set on the deals page and stored in targets.json next to
# deals.json. Entries here are copied into targets.json once, the first time it's missing,
# and ignored after that. Format: steam app id = price
# 1245620 = 20.00

[home_assistant]
# Leave url blank to skip.
url = ${HA_URL:-}
token = ${HA_TOKEN:-}
service = ${HA_SERVICE:-notify.mobile_app_your_phone}
# Where tapping the notification goes. Blank = the first deal's store page.
deals_page_url = ${DEALS_PAGE_URL:-}

[output]
deals_json = $DATA_DIR/deals.json

[email]
# Leave host blank to skip. For Gmail, use an app password and port 587.
host =
port = 587
starttls = true
username =
password =
from =
to =
EOF
  umask 022
else
  say "Keeping existing $CFG"
  # Settings added in later versions: insert with defaults if missing.
  if ! grep -q '^low_min_discount_pct' "$CFG"; then
    sed -i '/^low_tolerance_pct/a low_min_discount_pct = 40' "$CFG"
    echo "Added low_min_discount_pct = 40 to [rules]"
  fi
  if ! grep -q '^deals_page_url' "$CFG"; then
    sed -i '/^service = notify/a deals_page_url =' "$CFG"
    echo "Added deals_page_url to [home_assistant]"
  fi
  if ! grep -q '^\[output\]' "$CFG"; then
    printf '\n[output]\ndeals_json = %s/deals.json\n' "$DATA_DIR" >> "$CFG"
    echo "Added [output] deals_json"
  elif ! grep -q '^deals_json' "$CFG"; then
    # Without it the watcher would write under the service user's home, not where the page reads.
    sed -i "/^\[output\]/a deals_json = $DATA_DIR/deals.json" "$CFG"
    echo "Added deals_json to [output]"
  fi
fi
# The service user reads the config (keys and tokens) and never writes it.
chown root:"$APP_USER" "$CFG"
chmod 0640 "$CFG"

# Ask settings. Created once (empty, so Ask stays off) and never rewritten. Ask refuses a file that its group or
# others can read, so it belongs to the service user, read-only: edit it as root.
if [ ! -f "$ASKF" ]; then
  umask 077
  cat > "$ASKF" <<'EOF'
# Settings for Ask (AI search), read by deals_server.py at start-up. KEY=VALUE, one per line.
# Ask is off until ANTHROPIC_SEARCH_KEY is set. Edit this file as root (vim, then :w! because it is
# read-only; it stays mode 400, owned by wishlist-deals), then run:
#   rc-service wishlist-deals restart
# See the README section "AI search (Ask)" for where to find each value.

# Anthropic API key, ideally from its own Console workspace with a spend limit.
ANTHROPIC_SEARCH_KEY=
# Model id; empty means claude-haiku-5-5.
ANTHROPIC_SEARCH_MODEL=
# Questions per day across everyone; empty means 200.
ASK_DAILY_LIMIT=
# Cloudflare Access team domain, e.g. your-team.cloudflareaccess.com
ASK_ACCESS_TEAM=
# Audience (AUD) tag of the Access application that covers this page's hostname: the dashboard's application, the same value as the Backlog app's ask.env.
ASK_ACCESS_AUD=
# Comma-separated emails allowed to ask; empty means any user Access lets in.
ASK_EMAILS=
# 1 = also allow direct requests from your LAN, opened by IP address (see the README); empty or 0 = off.
ASK_LAN=
EOF
  umask 022
  echo "Wrote $ASKF"
fi
chown "$APP_USER:$APP_USER" "$ASKF"
chmod 0400 "$ASKF"
chown -R "$APP_USER:$APP_USER" "$DATA_DIR" "$LOG_DIR"

# ---------------------------------------------------------------- service settings
# conf_set KEY VALUE: set KEY in CONFD, changing only that line (or adding it). Other lines are left as they are.
CONF_CHANGED=0
conf_set() {
  if grep -q "^$1=" "$CONFD"; then
    [ "$(conf_get "$CONFD" "$1")" = "$2" ] && return 0
    awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { if (!done) print k "=\"" v "\""; done = 1; next } { print }' \
      "$CONFD" > "$CONFD.new" && cat "$CONFD.new" > "$CONFD" && rm -f "$CONFD.new"
  else
    printf '%s="%s"\n' "$1" "$2" >> "$CONFD"
  fi
  CONF_CHANGED=1
}
mkdir -p /etc/conf.d
if [ ! -f "$CONFD" ]; then
  cat > "$CONFD" <<EOF
# Settings for the wishlist-deals service (/etc/init.d/wishlist-deals). After changing CHECK_TIMES, re-run
# install/alpine.sh too: the cron lines that run the checks are written from it. Then:
#   rc-service wishlist-deals restart
# Deals page port.
PORT="$PORT"
# Daily check times, local time, comma separated (HH:MM). Shown on the page as well.
CHECK_TIMES="$CHECK_TIMES"
# A header link to another page, LABEL=URL with no spaces. Empty: no link.
NAV="$NAV"
EOF
  CONF_CHANGED=1
else
  conf_set PORT "$PORT"
  conf_set CHECK_TIMES "$CHECK_TIMES"
  conf_set NAV "$NAV"
fi
chmod 0644 "$CONFD"

say "Scheduling checks at $CHECK_TIMES"
# Replace only this project's block, so other jobs in the same crontab survive.
mkdir -p /etc/crontabs
touch "$TAB"
sed -i '/^# BEGIN steam-wishlist-deals$/,/^# END steam-wishlist-deals$/d' "$TAB"
{ echo "# BEGIN steam-wishlist-deals"; printf '%s' "$CRON_LINES"; echo "# END steam-wishlist-deals"; } >> "$TAB"
chown root:root "$TAB"
chmod 0600 "$TAB"
touch "$LOG_DIR/wishlist.log" "$LOG_DIR/deals-server.log"
chown "$APP_USER:$APP_USER" "$LOG_DIR/wishlist.log" "$LOG_DIR/deals-server.log"
chmod 0640 "$LOG_DIR/wishlist.log" "$LOG_DIR/deals-server.log"
rc-update add crond default >/dev/null 2>&1 || true
rc-service crond restart >/dev/null 2>&1 || rc-service crond start

say "Rotating this app's logs"
# Only this app's own two logs; one file, rewritten on every run. copytruncate: the daemons keep their open files.
mkdir -p /etc/logrotate.d
cat > /etc/logrotate.d/steam-wishlist-deals <<EOF
$LOG_DIR/deals-server.log $LOG_DIR/wishlist.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    copytruncate
}
EOF
chmod 0644 /etc/logrotate.d/steam-wishlist-deals

IP=$(ip -4 -o addr show 2>/dev/null | awk '$2 != "lo" {print $4; exit}' | cut -d/ -f1)
if [ "$RELEASE" = 1 ]; then
  # ha-deploy owns the init script and the restarts; a changed setting waits for one.
  if [ "$CONF_CHANGED" = 1 ]; then
    echo "Settings in $CONFD changed: run 'rc-service wishlist-deals restart' to apply them."
  fi
else
  say "Installing the deals page service (port $PORT)"
  install -m 0755 "$SRC/deploy/wishlist-deals.initd" /etc/init.d/wishlist-deals
  rc-update add wishlist-deals default >/dev/null 2>&1 || true
  rc-service wishlist-deals restart >/dev/null 2>&1 || rc-service wishlist-deals start
  sleep 1
  if wget -q -O /dev/null "http://127.0.0.1:$PORT/healthz" 2>/dev/null; then
    echo "Deals page running: http://${IP:-<this-host>}:$PORT/"
  else
    echo "WARNING: the deals page didn't answer; check $LOG_DIR/deals-server.log"
  fi
fi

say "Checking the watcher"
if grep -q "YOUR_ITAD_API_KEY" "$CFG" || grep -q "id/yourname" "$CFG"; then
  echo "Config still has placeholders. Fill in $CFG (as root: vim $CFG), then test with:"
  echo "  su -s /bin/sh $APP_USER -c '$APP_DIR/run-watcher.sh --all --dry-run'"
else
  su -s /bin/sh "$APP_USER" -c "$APP_DIR/run-watcher.sh --all --dry-run" </dev/null || \
    echo "Dry run failed; see the message above."
fi

say "Done"
echo "Config:   $CFG"
echo "Ask:      $ASKF"
echo "Settings: $CONFD"
echo "Data:     $DATA_DIR"
echo "Logs:     $LOG_DIR/"
