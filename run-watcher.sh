#!/bin/sh
# run-watcher.sh - run the watcher (wishlist_deals.py) with the paths install/alpine.sh sets up.
#
# The cron lines in /etc/crontabs/wishlist-deals run this, as the wishlist-deals user, from the code that is
# installed: /opt/steam-wishlist-deals/current under ha-deploy's release mode, /opt/steam-wishlist-deals before.
# Any arguments go to the watcher, for example a dry run by hand:
#   su -s /bin/sh wishlist-deals -c '/opt/steam-wishlist-deals/current/run-watcher.sh --all --dry-run'
#
# The config (with the ITAD key and the Home Assistant token) is in /etc/steam-wishlist-deals, readable but not
# writable by the service user; the watcher's own state sits beside deals.json in the data directory. Both can be
# overridden through the environment, as the watcher itself allows.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
WD_CONFIG="${WD_CONFIG:-/etc/steam-wishlist-deals/config.ini}"
WD_STATE="${WD_STATE:-/var/lib/steam-wishlist-deals/state.json}"
export WD_CONFIG WD_STATE
exec /usr/bin/python3 "$HERE/wishlist_deals.py" "$@"
