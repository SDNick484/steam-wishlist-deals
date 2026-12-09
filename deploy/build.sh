#!/bin/sh
# Build one release for ha-deploy's release mode (deploy/app.toml names this as `build`).
#
# ha-deploy runs it as the unprivileged deploy-build user, in a read-only export of the commit, with only PATH,
# HOME, HADEPLOY_OUT, and HADEPLOY_SHA set. Everything the app needs to run goes into $HADEPLOY_OUT, which
# ha-deploy then installs as /opt/steam-wishlist-deals/releases/<sha> and stamps with COMMIT (what /healthz
# reports). This script must not write COMMIT itself.
#
# There is no venv: the server and the watcher are standard library only and run on Alpine's python3. A release is
# the same files install/alpine.sh installs, and nothing else (tests/test_release.py compares the two lists).
# Every file finds its siblings through its own path, so the tree runs from wherever it is installed.
set -eu
: "${HADEPLOY_OUT:?run by ha-deploy, or set HADEPLOY_OUT to an empty directory}"
install -m 0755 wishlist_deals.py deals_server.py run-watcher.sh "$HADEPLOY_OUT/"
install -m 0644 deals.html deals_query.py access_jwt.py ask.py "$HADEPLOY_OUT/"
