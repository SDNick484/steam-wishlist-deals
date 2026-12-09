"""Static checks on what ha-deploy's release mode reads from this repo (no Alpine and no deployer needed).

deploy/app.toml is the manifest, deploy/build.sh builds one release, and deploy/wishlist-deals.initd is the init
script. The real adopt, deploy, and rollback run in deploy/rehearse.sh (the CI `release` job); these tests keep the
three files in step with install/alpine.sh, which stays the way to install the app by hand.
"""
import os
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest

from tests import helpers

ROOT = helpers.ROOT


def read(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
        return f.read()


MANIFEST = tomllib.loads(read("deploy", "app.toml"))
INSTALLER = read("install", "alpine.sh")
INITD = read("deploy", "wishlist-deals.initd")
CI_YML = read(".github", "workflows", "ci.yml")
REHEARSE = read("deploy", "rehearse.sh")
WRAPPER = read("run-watcher.sh")


def installer_var(name):
    m = re.search(rf"^{name}=(\S+)$", INSTALLER, re.M)
    assert m, name
    return m.group(1)


def build(out):
    return subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, capture_output=True, text=True,
                          env={"PATH": "/usr/bin:/bin", "HOME": out, "HADEPLOY_OUT": out, "HADEPLOY_SHA": "0" * 40})


class Manifest(unittest.TestCase):
    def test_names_the_one_service_its_user_and_its_data(self):
        self.assertEqual(MANIFEST["schema"], 1)
        self.assertEqual(MANIFEST["service_user"], "wishlist-deals")
        self.assertEqual(MANIFEST["services"], ["wishlist-deals"])
        self.assertEqual(MANIFEST["init_scripts"], {"wishlist-deals": "deploy/wishlist-deals.initd"})
        self.assertEqual(MANIFEST["data_dirs"], ["/var/lib/steam-wishlist-deals"])
        self.assertEqual(MANIFEST["build"], ["sh", "deploy/build.sh"])
        # the checks run at exact times of day, which /etc/periodic cannot do: the installer keeps them in crontab
        self.assertNotIn("cron", MANIFEST)
        self.assertNotIn("migrate", MANIFEST)

    def test_the_same_user_and_directories_as_the_installer(self):
        self.assertEqual(installer_var("APP_USER"), MANIFEST["service_user"])
        self.assertEqual(installer_var("DATA_DIR"), MANIFEST["data_dirs"][0])
        self.assertEqual(installer_var("PREFIX"), "/opt/steam-wishlist-deals")

    def test_packages_are_the_ones_the_installer_installs(self):
        apk = re.search(r"^apk add --no-cache (.*?) >/dev/null", INSTALLER, re.M)
        self.assertEqual(MANIFEST["apk_packages"], apk.group(1).split())
        self.assertEqual(len(re.findall(r"^\s*apk add", INSTALLER, re.M)), 1)

    def test_ignores_only_paths_that_exist_and_that_no_release_ships(self):
        with tempfile.TemporaryDirectory() as out:
            self.assertEqual(build(out).returncode, 0)
            shipped = set(os.listdir(out))
        for path in MANIFEST["ignore_paths"]:
            self.assertTrue(os.path.exists(os.path.join(ROOT, path)), path)
            self.assertNotIn(path.split("/")[0], shipped | {"deploy"}, path)


class Build(unittest.TestCase):
    def installed_files(self):
        """The files install/alpine.sh installs into PREFIX, with their modes."""
        out = {}
        for mode, names in re.findall(r'^\s*install -m (0755|0644) ((?:"\$SRC/[^"]+" )+)"\$PREFIX/"$', INSTALLER, re.M):
            for name in re.findall(r'"\$SRC/([^"]+)"', names):
                out[name] = mode
        return out

    def test_ships_what_the_installer_installs_and_nothing_else(self):
        want = self.installed_files()
        self.assertIn("run-watcher.sh", want)
        self.assertIn("deals_server.py", want)
        with tempfile.TemporaryDirectory() as out:
            r = build(out)
            self.assertEqual(r.returncode, 0, r.stderr)
            got = {n: oct(os.stat(os.path.join(out, n)).st_mode & 0o777)[2:].rjust(4, "0") for n in os.listdir(out)}
            self.assertEqual(got, want)
            self.assertFalse([n for n in os.listdir(out) if os.path.islink(os.path.join(out, n))])
            self.assertNotIn("COMMIT", got)
            self.assertNotIn(".ha-deploy", got)

    def test_every_top_level_module_the_code_imports_ships(self):
        shipped = set(self.installed_files())
        for name in ("deals_server.py", "wishlist_deals.py", "ask.py", "deals_query.py", "access_jwt.py"):
            for mod in re.findall(r"^(?:import|from) (\w+)", read(name), re.M):
                if os.path.exists(os.path.join(ROOT, mod + ".py")):
                    self.assertIn(mod + ".py", shipped, f"{name} imports {mod}")

    def test_a_release_reports_the_commit_the_deployer_writes(self):
        sha = "0123456789abcdef0123456789abcdef01234567"
        with tempfile.TemporaryDirectory() as out:
            self.assertEqual(build(out).returncode, 0)
            with open(os.path.join(out, "COMMIT"), "w", encoding="utf-8") as f:
                f.write(f"{sha}\nSDNick484/steam-wishlist-deals\n")
            r = subprocess.run([sys.executable, "-c", "import deals_server as d; print(d.commit(), d.build_id())"],
                               cwd=out, capture_output=True, text=True)
            self.assertEqual(r.stdout.split(), [sha, sha[:7]], r.stderr)

    def test_refuses_to_run_without_an_output_directory(self):
        r = subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, capture_output=True, text=True,
                           env={"PATH": "/usr/bin:/bin", "HOME": "/nonexistent"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("HADEPLOY_OUT", r.stderr)


class InitScript(unittest.TestCase):
    def test_runs_from_current_else_the_plain_install(self):
        self.assertIn("if [ -e /opt/steam-wishlist-deals/current ]; then\n\tapp_dir=/opt/steam-wishlist-deals/current\n"
                      "else\n\tapp_dir=/opt/steam-wishlist-deals\nfi", INITD)
        self.assertIn('command="/usr/bin/python3"', INITD)
        self.assertIn('command_args="$app_dir/deals_server.py ', INITD)
        self.assertIn('directory="$app_dir"', INITD)
        self.assertIn('command_user="wishlist-deals:wishlist-deals"', INITD)

    def test_uses_the_installers_paths(self):
        for name in ("DATA_DIR", "LOG_DIR"):
            self.assertIn(installer_var(name), INITD, name)
        self.assertIn(f"--ask-env {installer_var('ETC_DIR')}/ask.env", INITD)
        self.assertIn(f"WD_CONFIG={installer_var('ETC_DIR')}/config.ini", INITD)
        self.assertIn("WD_STATE=$data_dir/state.json", INITD)
        self.assertIn("export WD_CONFIG WD_STATE", INITD)

    def test_the_watcher_wrapper_uses_the_same_config_and_state(self):
        self.assertIn(f'WD_CONFIG="${{WD_CONFIG:-{installer_var("ETC_DIR")}/config.ini}}"', WRAPPER)
        self.assertIn(f'WD_STATE="${{WD_STATE:-{installer_var("DATA_DIR")}/state.json}}"', WRAPPER)
        self.assertIn('exec /usr/bin/python3 "$HERE/wishlist_deals.py" "$@"', WRAPPER)
        self.assertTrue(os.access(os.path.join(ROOT, "run-watcher.sh"), os.X_OK))

    def test_defaults_match_the_installer(self):
        for key, default in (("PORT", "8485"), ("CHECK_TIMES", "10:40,19:40")):
            self.assertIn(f': "${{{key}:={default}}}"', INITD)
            self.assertIn(f"{key}=\"${{{key}:-${{C_{key}:-{default}}}}}\"", INSTALLER)

    def test_is_valid_sh(self):
        r = subprocess.run(["sh", "-n", os.path.join(ROOT, "deploy", "wishlist-deals.initd")], capture_output=True)
        self.assertEqual(r.returncode, 0)


class Installer(unittest.TestCase):
    def test_steps_aside_for_ha_deploy(self):
        self.assertIn('if [ -e "$PREFIX/current" ] || [ -L "$PREFIX/current" ]; then RELEASE=1; fi', INSTALLER)
        # the init script is installed, and the service restarted, only on a plain install
        block = INSTALLER.split('if [ "$RELEASE" = 1 ]; then\n  # ha-deploy owns', 1)[1]
        plain = block.split("\nelse\n", 1)[1].split("\nfi\n", 1)[0]
        self.assertIn('install -m 0755 "$SRC/deploy/wishlist-deals.initd" /etc/init.d/wishlist-deals', plain)
        self.assertIn("rc-service wishlist-deals restart", plain)
        code = [ln for ln in INSTALLER.splitlines() if not ln.lstrip().startswith("#")]
        self.assertEqual(sum("/etc/init.d/wishlist-deals" in ln for ln in code), 1)

    def test_cron_lines_follow_current(self):
        self.assertIn("cd %s/current 2>/dev/null || cd %s; ./run-watcher.sh >> %s/wishlist.log 2>&1", INSTALLER)

    def test_the_move_never_copies_files_both_apps_wrote(self):
        move = INSTALLER.split("# ---------------------------------------------------------------- the move", 1)[1]
        move = move.split("# ---------------------------------------------------------------- code", 1)[0]
        for shared in ("run_status.json", "ask_log.jsonl"):
            self.assertNotIn(f"exports/{shared}", move)
        self.assertNotIn("rm ", move)
        self.assertNotIn("mv ", move)

    def test_ask_accepts_the_mode_the_installer_gives_ask_env(self):
        import ask
        self.assertIn('chmod 0400 "$ASKF"', INSTALLER)
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "ask.env")
            with open(path, "w", encoding="utf-8") as f:
                f.write("ANTHROPIC_SEARCH_KEY=\n")
            os.chmod(path, 0o400)
            _, line = ask.load_settings(path)
            self.assertNotIn("readable by others", line)


class CI(unittest.TestCase):
    def test_has_the_release_job(self):
        job = CI_YML.split("\n  release:\n", 1)[1].split("\n  # ", 1)[0]
        self.assertIn("name: release", job)
        self.assertIn('docker run --rm -v "$PWD:/src:ro" alpine:3.24 sh /src/deploy/rehearse.sh', job)
        self.assertIn("timeout-minutes: 15", job)

    def test_the_rehearsal_pins_ha_deploy_and_checks_the_manifest(self):
        self.assertRegex(REHEARSE, r"\nHA_DEPLOY_SHA=[0-9a-f]{40}\n")
        self.assertIn("ha-deploy manifest-check", REHEARSE)
        self.assertTrue(REHEARSE.rstrip().endswith("printf '\\nALL OK\\n'"))


if __name__ == "__main__":
    unittest.main()
