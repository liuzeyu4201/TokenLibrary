"""Per-user, project-scoped background jobs. No root or shell environment required."""
from __future__ import annotations

import os
from pathlib import Path
import plistlib
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
STATE = ROOT / ".local"
DOMAIN = f"gui/{os.getuid()}"


def label(job: str) -> str:
    return "app.tokenlibrary." + job


def path(job: str) -> Path:
    return Path.home() / "Library" / "LaunchAgents" / (label(job) + ".plist")


def running(job: str) -> bool:
    return subprocess.run(["/bin/launchctl", "print", DOMAIN + "/" + label(job)],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def disable(job: str) -> None:
    target = path(job)
    if target.exists() and plistlib.loads(target.read_bytes()).get("WorkingDirectory") != str(ROOT):
        raise ValueError(f"{target.name} belongs to another checkout")
    if running(job):
        if not target.exists():
            raise ValueError(f"No matching plist for loaded job {label(job)}")
        subprocess.run(["/bin/launchctl", "bootout", DOMAIN + "/" + label(job)], check=True)
        # bootout returns before launchd has finished retiring the previous job.
        for _ in range(50):
            if not running(job):
                break
            time.sleep(0.2)
        else:
            raise ValueError(f"{label(job)} is still shutting down")
    target.unlink(missing_ok=True)


def enable(job: str, script: Path, action: str, interval: int = 0) -> None:
    target = path(job)
    target.parent.mkdir(parents=True, exist_ok=True)
    STATE.mkdir(mode=0o700, exist_ok=True)
    spec = {
        "Label": label(job),
        "ProgramArguments": [sys.executable, str(script.resolve()), action],
        "WorkingDirectory": str(ROOT),
        "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"},
        "RunAtLoad": True,
        "StandardOutPath": str(STATE / (job + ".log")),
        "StandardErrorPath": str(STATE / (job + ".log")),
        "Umask": 0o077,
    }
    if interval:
        spec["StartInterval"] = interval
    else:
        spec.update(KeepAlive=True, ThrottleInterval=30)
    disable(job)
    target.write_bytes(plistlib.dumps(spec))
    command = ["/bin/launchctl", "bootstrap", DOMAIN, str(target)]
    for delay in (0.25, 0.5, 1, 2):
        result = subprocess.run(command, stderr=subprocess.PIPE)
        if not result.returncode:
            return
        if result.returncode != 5:
            raise ValueError(result.stderr.decode().strip())
        time.sleep(delay)
    subprocess.run(command, check=True)
