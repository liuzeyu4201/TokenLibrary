from datetime import datetime, timedelta, timezone
import json
import os
import plistlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import home_lan as lan
import ios_device as ios
import launch_agent
import manage


class BackupTargetsTests(unittest.TestCase):
    def test_only_labelled_disks_are_mounted_without_auto_creation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            settings = {"DATA_ROOT": str(root / "data"), "BACKUP_ROOT": str(root / "backup")}
            self.assertEqual(manage.backup_overlay(settings), {})
            disk, missing = root / "Backup A", root / "Backup B"
            disk.mkdir()
            marker = disk / ".tokenlibrary-target"
            marker.write_text("disk-a\n")
            settings["BACKUP_TARGETS"] = json.dumps({"disk-a": str(disk), "disk-b": str(missing)})
            with patch.object(manage, "ROOT", root / "project"):
                manage.ROOT.mkdir()
                flag, overlay = manage.backup_compose_args(settings)
                self.assertEqual(flag, "-f")
                app = json.loads(Path(overlay).read_text())["services"]["app"]
            self.assertEqual(json.loads(app["environment"]["BACKUP_TARGETS"]),
                             {"disk-a": "/replicas/disk-a", "disk-b": "/replicas/disk-b"})
            self.assertEqual(app["volumes"], [{"type": "bind", "source": str(disk), "target": "/replicas/disk-a",
                                                 "bind": {"create_host_path": False}}])
            self.assertFalse(missing.exists())
            marker.write_text("disk-b")
            with self.assertRaises(ValueError):
                manage.backup_overlay(settings)

    def test_rejects_host_overlap_and_unsafe_aliases(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            settings = {"DATA_ROOT": str(root / "data"), "BACKUP_ROOT": str(root / "backup"),
                        "POSTGRES_DATA_ROOT": str(root / "postgres")}
            (root / "link").symlink_to(root / "data")
            for targets in [{"a": str(root / name)} for name in ["Data", "link", "postgres/nested", "backup", ".."]] + [
                {"a": str(root / "a"), "b": str(root / "a" / "b")}, {"../b": str(root / "b")}, {"b": "relative"}
            ]:
                with self.assertRaises(ValueError):
                    manage.backup_overlay(dict(settings, BACKUP_TARGETS=json.dumps(targets)))
            with self.assertRaises(ValueError):
                manage.backup_overlay(dict(settings, BACKUP_TARGETS='{"a": "/disk1", "a": "/disk2"}'))


def phone(udid: str, reality="physical", pairing="paired"):
    return dict(hardwareProperties=dict(reality=reality, udid=udid, deviceType="iPhone"),
                connectionProperties=dict(pairingState=pairing, transportType="localNetwork"),
                identifier="id-" + udid, deviceProperties=dict(developerModeStatus="enabled"))


class HomeNetworkTests(unittest.TestCase):
    def test_certificate_passes_strict_checks_and_reuses_the_home_ca(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(lan, "HOME", Path(tmp)), \
                patch.object(lan, "XCCONFIG", Path(tmp) / "test.xcconfig"):
            self.assertTrue(lan.issue_certificate("shelf.local"))
            ca = (Path(tmp) / "ca.pem").read_bytes()
            self.assertIn("Authority Key Identifier", subprocess.check_output(
                [lan.SSL, "x509", "-in", "server.pem", "-noout", "-text"], cwd=tmp, text=True))
            self.assertFalse(lan.issue_certificate("shelf.local"))
            self.assertTrue(lan.issue_certificate("other.local"))
            self.assertEqual(ca, (Path(tmp) / "ca.pem").read_bytes())

    def test_reloading_waits_for_launchd_to_release_previous_label(self):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(launch_agent, "path", return_value=Path(tmp) / "agent.plist"), \
                patch.object(launch_agent, "STATE", Path(tmp)), \
                patch.object(launch_agent, "running", side_effect=[True, True, False]), \
                patch.object(launch_agent.time, "sleep") as sleep, \
                patch.object(subprocess, "run", side_effect=[subprocess.CompletedProcess([], n) for n in [0, 5, 0]]) as run:
            launch_agent.path("job").write_bytes(plistlib.dumps({"WorkingDirectory": str(launch_agent.ROOT)}))
            launch_agent.enable("job", Path(__file__), "scheduled", interval=7200)
            self.assertEqual([call.args[0][1] for call in run.call_args_list], ["bootout", "bootstrap", "bootstrap"])
            self.assertEqual(sleep.call_count, 2)

    def test_only_private_addresses_and_local_router(self):
        for addr, router in [("203.0.113.2", "203.0.113.1"), ("10.1.0.3", "10.1.1.1"),
                             ("127.0.0.2", "127.0.0.1"), ("169.254.0.3", "169.254.0.1")]:
            with self.subTest(address=addr), self.assertRaises(ValueError):
                lan.wifi_address(addr, "255.255.255.0", router)

    def test_proxy_limits_listener_clients_and_routes(self):
        link = lan.wifi_address("192.168.6.2", "255.255.255.0", "192.168.6.1")
        conf = lan.nginx_config(link, "shelf.local")
        self.assertEqual(conf.count("listen "), 2)
        self.assertIn("listen 127.0.0.1:18443 ssl;", conf)
        self.assertIn("if ($host != $expected_host)", conf)
        self.assertIn("listen 192.168.6.2:8443 ssl;", conf)
        self.assertIn("allow 192.168.6.0/24;", conf)
        self.assertIn("deny all;", conf)
        self.assertIn("proxy_pass http://127.0.0.1:8080", conf)
        self.assertIn("api/v1/(ai|", conf)
        self.assertIn("|trash|", conf)
        routes = re.compile(next(line.split()[2] for line in conf.splitlines() if "location ~ " in line))
        for route in ("sync/people", "sources", "sources/id/search", "external-downloads", "external-downloads/id/retry"):
            self.assertRegex("/api/v1/" + route, routes)
        for route in ("people", "sync-private/people", "sources-private", "external-downloads2", "imports/meta", "test/backup/run"):
            self.assertNotRegex("/api/v1/" + route, routes)
        self.assertNotIn("imports", conf)
        self.assertNotIn("test", conf)

    def test_different_wifi_with_same_subnet_is_not_accepted(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(lan, "PROFILE", Path(tmp) / "network.json"), \
                patch.object(lan, "current_wifi", return_value=(None, "other-router")), \
                patch.object(lan, "hostname", return_value="shelf.local"):
            lan.PROFILE.write_text(json.dumps(dict(host="shelf.local", network="home-router")))
            with self.assertRaises(ValueError):
                lan.require_home()
            with self.assertRaises(ValueError):
                lan.enroll()


class PhoneTests(unittest.TestCase):
    def test_ignore_simulators_unknown_and_unpaired_devices(self):
        items = [phone("sim", "simulated"), phone("unknown", ""), phone("no", pairing="unpaired"), phone("ok")]
        data = json.dumps(dict(result=dict(devices=items))).encode()
        with patch.object(subprocess, "check_output", return_value=data):
            self.assertEqual(ios.devices(), [phone("ok")])

    def test_no_fallback_to_a_different_phone(self):
        phones = [phone("one"), phone("two")]
        self.assertEqual(ios.select(phones, "two"), phone("two"))
        self.assertEqual(ios.select(phones, "id-one"), phone("one"))
        for target in ["", "other"]:
            with self.assertRaises(ValueError):
                ios.select(phones, target)
        phones[0]["deviceProperties"]["developerModeStatus"] = "disabled"
        with self.assertRaises(ValueError):
            ios.select(phones, "one")

    def test_profile_bound_to_phone_team_bundle_and_expiry(self):
        now = datetime.now(timezone.utc)
        profile = {"TeamIdentifier": ["TEAM"], "Entitlements": {"application-identifier": "TEAM." + ios.BUNDLE},
                   "ProvisionedDevices": ["one"], "ExpirationDate": now + timedelta(days=7)}
        self.assertEqual(ios.check_profile(profile, "one", "", now.timestamp())[0], "TEAM")
        for key, value in [("ExpirationDate", now), ("TeamIdentifier", ["OTHER"]), ("ProvisionedDevices", ["two"]),
                           ("Entitlements", {"application-identifier": "TEAM.another"})]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                ios.check_profile({**profile, key: value}, "one", "TEAM", now.timestamp())


class InstallTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        config = root / "home"
        config.touch()
        for module, key, value in [(ios, "DIR", root), (ios, "STATE", root / "state.json"),
                                   (lan, "PROFILE", config), (lan, "XCCONFIG", config)]:
            context = patch.object(module, key, value)
            context.start()
            self.addCleanup(context.stop)
        self.expiry = datetime.now().timestamp() + 3600
        self.state = dict(udid="mine", team="TEAM", expires=self.expiry, revision="same")
        for module, key, value in [(lan, "require_home", "shelf.local"), (ios, "devices", [phone("mine")]),
                                   (subprocess, "run", None), (ios, "fingerprint", "same"),
                                   (ios, "run_logged", None), (ios, "build", (root / "app", "TEAM", self.expiry))]:
            context = patch.object(module, key, return_value=value)
            context.start()
            self.addCleanup(context.stop)

    def test_fresh_install_skips_build(self):
        ios.install({**self.state, "expires": self.expiry + ios.RENEW}, False)
        ios.build.assert_not_called()
        ios.run_logged.assert_not_called()

    def test_first_install_pins_the_selected_physical_phone(self):
        with patch.dict(os.environ, {"IOS_DEVICE": "mine", "IOS_TEAM": "TEAM"}):
            ios.install({}, True)
        self.assertEqual(json.loads(ios.STATE.read_text()), self.state)
        ios.build.assert_called_once_with("mine", True, "TEAM")
        self.assertEqual(ios.run_logged.call_args.args[0][3:5], ["install", "app"])

    def test_network_change_during_build_aborts_install(self):
        lan.require_home.side_effect = ["shelf.local", ValueError("left home")]
        with self.assertRaisesRegex(ValueError, "left home"):
            ios.install({**self.state, "revision": "old"}, False)
        self.assertEqual(ios.run_logged.call_count, 1)
        self.assertFalse(ios.STATE.exists())

    def test_reused_profile_does_not_reinstall(self):
        ios.install(self.state, False)
        ios.build.assert_called_once()
        self.assertEqual(ios.run_logged.call_count, 1)
        self.assertFalse(ios.STATE.exists())

    def test_failed_install_does_not_record_success(self):
        ios.run_logged.side_effect = [None, ValueError("locked")]
        ios.STATE.write_text(json.dumps(self.state))
        with self.assertRaises(ValueError):
            ios.install({**self.state, "revision": "old"}, False)
        self.assertEqual(json.loads(ios.STATE.read_text()), self.state)

    def test_renewal_installs_on_the_enrolled_phone(self):
        ios.build.return_value = (Path("signed.app"), "TEAM", self.expiry + 86400)
        ios.install(self.state, False)
        self.assertEqual(json.loads(ios.STATE.read_text())["expires"], self.expiry + 86400)
        self.assertIn("id-mine", ios.run_logged.call_args.args[0])
        self.assertIn("install", ios.run_logged.call_args.args[0])
