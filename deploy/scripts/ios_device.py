#!/usr/bin/env python3
"""Build and reinstall the home app on one explicitly paired iPhone."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

import home_lan
import launch_agent

ROOT = launch_agent.ROOT
DIR = launch_agent.STATE / "ios"
STATE = DIR / "state.json"
JOB = "ios-update"
BUNDLE = "app.tokenlibrary.ios"
RENEW = 48 * 3600
INTERVAL = 2 * 3600


def devices() -> list[dict]:
    raw = subprocess.check_output(["xcrun", "devicectl", "list", "devices", "--timeout", "15",
                                   "--json-output", "-"], stderr=subprocess.DEVNULL, timeout=25)
    found = []
    for device in json.loads(raw)["result"]["devices"]:
        hardware = device["hardwareProperties"]
        connection = device["connectionProperties"]
        if (hardware.get("deviceType") == "iPhone" and hardware.get("reality") == "physical"
                and connection.get("pairingState") == "paired" and connection.get("transportType") != "sameMachine"
                and hardware.get("udid") and device.get("identifier")):
            found.append(device)
    return found


def select(phones: list[dict], target: str) -> dict:
    if target:
        phones = [d for d in phones if target in (d["hardwareProperties"]["udid"], d["identifier"])]
    if not phones:
        raise ValueError("未发现目标 iPhone。请用数据线配对、解锁并信任 Mac，或检查无线连接。")
    if len(phones) > 1:
        raise ValueError("检测到多台 iPhone。请用 IOS_DEVICE=<UDID> make ios-install 指定一台。")
    if phones[0]["deviceProperties"].get("developerModeStatus") == "disabled":
        raise ValueError("请在 iPhone 的「隐私与安全性」中开启开发者模式。")
    return phones[0]


def fingerprint() -> str:
    files = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                                     "--", "clients"], cwd=ROOT).decode().split("\0")
    digest = hashlib.sha256()
    for name in sorted(set(files)):
        if not name or name.startswith(("clients/macOS/", "clients/Tests/", "clients/LibraryCore/Tests/")):
            continue
        source = ROOT / name
        if source.is_file():
            digest.update(name.encode() + b"\0" + hashlib.sha256(source.read_bytes()).digest())
    for config in (home_lan.XCCONFIG, ROOT / "clients/Config/AppVersion.local.xcconfig"):
        digest.update(config.read_bytes())
    return digest.hexdigest()


def check_profile(profile: dict, udid: str, team: str, now: float) -> tuple[str, float]:
    issuer = profile["TeamIdentifier"][0]
    identifier = profile["Entitlements"]["application-identifier"]
    if (team and team != issuer) or identifier != issuer + "." + BUNDLE:
        raise ValueError("签名团队或应用标识与原安装不匹配。已保留原应用。")
    if udid not in profile.get("ProvisionedDevices", []):
        raise ValueError("描述文件未包含指定的 iPhone。")
    expiry = profile["ExpirationDate"].replace(tzinfo=timezone.utc).timestamp()
    if expiry <= now:
        raise ValueError("描述文件已过期，请检查 Xcode 账号并重新签名。")
    return issuer, expiry


def run_logged(command: list[str], failure: str, timeout: int) -> None:
    with (DIR / "build.log").open("ab") as log:
        try:
            result = subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise ValueError(failure + "（超时）") from None
    if result.returncode:
        raise ValueError(failure + " 详情见 .local/ios/build.log")


def build(udid: str, first: bool, team: str) -> tuple[Path, str, float]:
    derived = DIR / "DerivedData"
    args = ["xcodebuild", "-quiet", "-project", "clients/TokenLibrary.xcodeproj", "-scheme", "TokenLibrary-iOS",
            "-configuration", "Debug", "-destination", "id=" + udid, "-destination-timeout", "25",
            "-derivedDataPath", str(derived), "-allowProvisioningUpdates",
            "CODE_SIGN_STYLE=Automatic", "CODE_SIGNING_REQUIRED=YES", "CODE_SIGNING_ALLOWED=YES"]
    if first:
        args.append("-allowProvisioningDeviceRegistration")
    if team:
        args.append("DEVELOPMENT_TEAM=" + team)
    run_logged(args + ["build"], "Xcode 构建失败，请确认账号、Personal Team 和设备连接。", 1200)
    app = derived / "Build/Products/Debug-iphoneos/TokenLibrary.app"
    run_logged(["codesign", "--verify", "--strict", str(app)], "应用签名验证失败。", 30)
    info = plistlib.loads((app / "Info.plist").read_bytes())
    config = dict(line.split(" = ", 1) for line in home_lan.XCCONFIG.read_text().splitlines())
    if (info["CFBundleIdentifier"] != BUNDLE or not config["TL_HOME_CA"] or
            info["TLHomeHost"] != config["TL_HOME_HOST"] or info["TLHomeCA"] != config["TL_HOME_CA"]):
        raise ValueError("应用包与家庭网络配置不匹配，已停止安装。")
    data = subprocess.check_output(["security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")],
                                   stderr=subprocess.DEVNULL, timeout=20)
    issuer, expires = check_profile(plistlib.loads(data), udid, team, datetime.now().timestamp())
    return app, issuer, expires


def date(timestamp: float) -> str:
    return datetime.fromtimestamp(timestamp).strftime("%Y-%m-%d %H:%M")


def install(state: dict, first: bool) -> None:
    if not home_lan.XCCONFIG.is_file() or not home_lan.PROFILE.is_file():
        raise ValueError("请先在家庭 Wi-Fi 下运行 make lan-start。")
    home_lan.require_home()
    target = os.environ.get("IOS_DEVICE", "") if first else state["udid"]
    phone = select(devices(), target or state.get("udid", ""))
    udid = phone["hardwareProperties"]["udid"]
    subprocess.run(["/bin/sh", "clients/scripts/apply-app-version.sh"], cwd=ROOT, check=True)
    revision = fingerprint()
    unchanged = not first and revision == state["revision"]
    if unchanged and state["expires"] > datetime.now().timestamp() + RENEW:
        print("客户端已是当前版本，无需续签。")
        return
    (DIR / "build.log").write_bytes(b"")
    device = ["xcrun", "devicectl", "device"]
    # "info details" can return stale metadata even when a phone is offline.
    if not first:
        run_logged(device + ["info", "apps", "--bundle-id", BUNDLE, "--device", phone["identifier"],
                             "--timeout", "15", "--quiet"],
                   "iPhone 暂时不可达，请检查同一 Wi-Fi 下的无线配对。", 25)
    team = os.environ.get("IOS_TEAM", "") if first else state["team"]
    print("正在通过 Xcode 构建并验证签名…", flush=True)
    app, issuer, expires = build(udid, first, team or state.get("team", ""))
    if unchanged and expires <= state["expires"]:
        print("Xcode 仍在复用原描述文件，未重复安装。下次检查将重试。")
        return
    if revision != fingerprint():
        raise ValueError("构建时源码发生变化，已跳过安装，请稍后重试。")
    home_lan.require_home()
    run_logged(device + ["install", "app", "--device", phone["identifier"], str(app), "--timeout", "120", "--quiet"],
               "安装失败，请解锁 iPhone 并确认开发者模式已开启。", 150)
    home_lan.write(STATE, json.dumps(dict(udid=udid, team=issuer, revision=revision, expires=expires)))
    print("已安装到绑定的 iPhone，描述文件有效期至 " + date(expires))


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["status", "install", "update", "auto", "disable", "scheduled"])
    action = parser.parse_args().action
    DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    if action == "auto":
        launch_agent.enable(JOB, Path(__file__), "scheduled", interval=INTERVAL)
        print("已启用每两小时检查。首次绑定请运行 make ios-install。")
        return
    if action == "disable":
        launch_agent.disable(JOB)
        print("已停止自动更新，应用和设备绑定已保留。")
        return
    if action == "status":
        state = json.loads(STATE.read_text()) if STATE.exists() else {}
        certs = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
        print("开发签名身份数", len(re.findall(r'"(?:Apple Development|iPhone Developer):', certs)))
        print("自动检查", "每两小时" if launch_agent.running(JOB) else "未启用")
        phones = devices()
        print("已配对的实体 iPhone 数", len(phones))
        if state:
            print("绑定手机可见", any(d["hardwareProperties"]["udid"] == state["udid"] for d in phones))
            print("上次安装的描述文件有效期至", date(state["expires"]))
        else:
            print("尚未绑定，请连接并信任 iPhone 后运行 make ios-install。")
        return
    if action == "scheduled" and not STATE.exists():
        return
    with (DIR / "update.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("另一个更新任务正在运行。") from None
        state = json.loads(STATE.read_text()) if STATE.exists() else {}
        if not state and action != "install":
            raise ValueError("请先运行 make ios-install 绑定 iPhone。")
        install(state, first=action == "install")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, IndexError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        sys.exit(f"{datetime.now():%Y-%m-%d %H:%M} iOS 更新未完成，{error}")
