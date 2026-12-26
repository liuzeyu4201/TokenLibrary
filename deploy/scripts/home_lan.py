#!/usr/bin/env python3
"""Expose the loopback API to the enrolled Wi-Fi over HTTPS, without public DNS or a system CA."""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

import launch_agent
import manage

ROOT = manage.ROOT
HOME = ROOT / ".local/home"
PROFILE = HOME / "network.json"
XCCONFIG = ROOT / "clients/Config/HomeLAN.local.xcconfig"
PORT = 8443
LOOPBACK_PORT = 18443
JOB = "home-lan"
PRIVATE = [ipaddress.IPv4Network(block) for block in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
SSL = shutil.which("openssl") or "/usr/bin/openssl"


def output(*args: str) -> str:
    return subprocess.check_output(args, timeout=6, text=True, stderr=subprocess.DEVNULL).strip()


def wifi_address(address: str, mask: str, gateway: str) -> ipaddress.IPv4Interface:
    link = ipaddress.IPv4Interface(f"{address}/{mask}")
    if not any(link.network.subnet_of(block) for block in PRIVATE) or ipaddress.IPv4Address(gateway) not in link.network:
        raise ValueError("Wi-Fi needs a private IPv4 address and a local router")
    return link


def current_wifi():
    hardware = output("/usr/sbin/networksetup", "-listallhardwareports")
    match = re.search(r"Hardware Port: Wi-Fi\s+Device: (en\d+)", hardware)
    if not match:
        raise ValueError("No Wi-Fi adapter found")
    interface = match[1]
    router = output("/usr/sbin/ipconfig", "getoption", interface, "router")
    link = wifi_address(output("/usr/sbin/ipconfig", "getifaddr", interface),
                        output("/usr/sbin/ipconfig", "getoption", interface, "subnet_mask"), router)
    # Use macOS's DHCP network signature. It includes the router identity,
    # survives address changes, and does not require SSID/location permission.
    def query(request):
        return subprocess.check_output(["/usr/sbin/scutil"], input=request + "\n", text=True, timeout=5)

    keys = re.findall(r"State:/Network/Service/[^/\s]+/IPv4", query("list State:/Network/Service/.*/IPv4"))
    state = query("\n".join("show " + key for key in keys))
    signature = None
    for service in re.split(r"(?m)^<dictionary>", state):
        if f"InterfaceName : {interface}\n" in service and f"Router : {router}\n" in service:
            signature = re.search(r"NetworkSignature : (.+)", service)
            if signature and "RouterHardwareAddress=" in signature[1]:
                break
    else:
        raise ValueError("Wi-Fi router identity unavailable. Check the connection and retry.")
    network = hashlib.sha256(f"{interface}/{link.network}/{signature[1]}".encode()).hexdigest()
    return link, network


def hostname() -> str:
    name = output("/usr/sbin/scutil", "--get", "LocalHostName").lower()
    if not re.fullmatch("[a-z0-9][a-z0-9-]{0,62}", name):
        raise ValueError("Set a DNS-compatible Mac local hostname")
    return name + ".local"


def write(path: Path, data: str) -> None:
    if path.exists() and path.read_text() == data:
        return
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(data)
    tmp.replace(path)


def issue_certificate(host: str) -> bool:
    def openssl(*args: str) -> None:
        subprocess.run([SSL, *args], cwd=HOME, check=True, stdout=subprocess.DEVNULL)

    if not (HOME / "ca.pem").exists():
        if XCCONFIG.exists() or (HOME / "ca.key").exists():
            raise ValueError("Missing home CA file. Restore .local/home before continuing.")
        write(HOME / "ca.cnf", """[req]
prompt = no
distinguished_name = dn
x509_extensions = ca
[dn]
CN = TokenLibrary Private Home CA
[ca]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
""")
        openssl("req", "-new", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                "-sha256", "-days", "3650", "-keyout", "ca.key", "-out", "ca.pem", "-config", "ca.cnf")
    # Rotate legacy leaves that lack the loopback SAN or authority key
    # identifier required by strict TLS clients. Keep the household CA.
    if (HOME / "server.pem").exists() and (HOME / "server.key").exists() and all(
        subprocess.run([SSL, "verify", "-x509_strict", "-CAfile", "ca.pem", "-attime", str(int(time.time()) + 30 * 86400),
                        option, name, "server.pem"], cwd=HOME, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL).returncode == 0
        for option, name in (("-verify_hostname", host), ("-verify_ip", "127.0.0.1"))
    ):
        return False
    write(HOME / "leaf.cnf", f"""basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
authorityKeyIdentifier=keyid:always
subjectKeyIdentifier=hash
subjectAltName=DNS:{host},IP:127.0.0.1
""")
    openssl("req", "-new", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-keyout", "server.key.new", "-out", "server.csr", "-subj", "/CN=" + host)
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
            "-days", "365", "-sha256", "-extfile", "leaf.cnf", "-out", "server.pem.new")
    for name in ("server.key", "server.pem"):
        (HOME / (name + ".new")).replace(HOME / name)
    return True


def require_home() -> tuple[str, ipaddress.IPv4Interface]:
    profile = json.loads(PROFILE.read_text())
    link, network = current_wifi()
    if profile["network"] != network or profile["host"] != hostname():
        raise ValueError("当前 Wi-Fi 或 Mac 主机名与登记的家庭网络不符。")
    return profile["host"], link


def enroll() -> None:
    link, network = current_wifi()
    host = hostname()
    profile = {"host": host, "network": network}
    if PROFILE.exists() and json.loads(PROFILE.read_text()) != profile:
        raise ValueError("This is not the enrolled Wi-Fi or the Mac hostname changed. No new network was enabled.")
    if not shutil.which("nginx"):
        raise ValueError("nginx is required on the Mac")
    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    issue_certificate(host)
    # Only the public certificate is embedded. Hex avoids // comments in Xcode build settings.
    public = subprocess.check_output([SSL, "x509", "-in", str(HOME / "ca.pem"), "-outform", "DER"]).hex()
    write(XCCONFIG, f"TL_HOME_HOST = {host}\nTL_HOME_CA = {public}\n")
    write(PROFILE, json.dumps(profile))
    print(f"Home library https://{host}:{PORT} on Wi-Fi {link.network}", flush=True)


def nginx_config(link: ipaddress.IPv4Interface, host: str) -> str:
    return f"""worker_processes 1;
pid home.pid;
error_log stderr warn;
events {{ worker_connections 256; }}
http {{
    access_log off;
    client_body_temp_path client-temp;
    proxy_temp_path proxy-temp;
    fastcgi_temp_path fcgi-temp;
    uwsgi_temp_path uwsgi-temp;
    scgi_temp_path scgi-temp;
    map $http_upgrade $connection_upgrade {{ default upgrade; '' ''; }}
    map $server_addr $expected_host {{ 127.0.0.1 127.0.0.1; default {host}; }}
    server {{
        listen {link.ip}:{PORT} ssl;
        listen 127.0.0.1:{LOOPBACK_PORT} ssl;
        server_name {host};
        if ($host != $expected_host) {{ return 421; }}
        allow 127.0.0.1;
        allow {link.network};
        deny all;
        ssl_certificate server.pem;
        ssl_certificate_key server.key;
        ssl_protocols TLSv1.2 TLSv1.3;
        client_max_body_size 52m;
        location ~ ^/(health/(live|ready)$|api/v1/(ai|auth|meta|sync|objects|conflicts|uploads|blobs|trash|sources|external-downloads|ws)(/|$)) {{
            proxy_pass http://127.0.0.1:8080;
            proxy_http_version 1.1;
            proxy_set_header Host {host};
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_read_timeout 300s;
            proxy_buffering off;
        }}
        location / {{ return 404; }}
    }}
}}
"""


def serve() -> None:
    """Rebind on DHCP changes. Stop serving when the Mac leaves its home network."""
    profile = json.loads(PROFILE.read_text())
    child = bound = None
    refresh_at = 0
    stopping = False

    def shutdown(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, shutdown)
    try:
        while not stopping:
            try:
                link, network = current_wifi()
                desired = link if profile["network"] == network and hostname() == profile["host"] else None
            except (ValueError, OSError, subprocess.SubprocessError):
                desired = None
            if child and (child.poll() is not None or desired != bound):
                child.terminate()
                child.wait(timeout=10)
                child = None
            if desired and not child:
                issue_certificate(profile["host"])
                write(HOME / "nginx.conf", nginx_config(desired, profile["host"]))
                child = subprocess.Popen(["nginx", "-e", "stderr", "-p", str(HOME) + "/", "-c", "nginx.conf",
                                          "-g", "daemon off;"], cwd=HOME)
                bound = desired
                refresh_at = time.monotonic() + 86400
            elif child and time.monotonic() >= refresh_at:
                if issue_certificate(profile["host"]):
                    child.send_signal(signal.SIGHUP)
                refresh_at = time.monotonic() + 86400
            for _ in range(10):
                if stopping:
                    break
                time.sleep(1)
    finally:
        if child and child.poll() is None:
            child.terminate()
            child.wait(timeout=10)


def docker_start(build: bool) -> None:
    settings = manage.read_settings(ROOT / ".env")
    data, backup, deployment = manage.validate(settings)
    if deployment != "local":
        raise ValueError("Home mode only accepts DEPLOYMENT=local")
    if not output("docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}").startswith("unix://") or os.environ.get("DOCKER_HOST"):
        raise ValueError("Use a local Docker socket")
    if output("docker", "ps", "--filter", "label=com.docker.compose.project=tokenlibrary",
              "--filter", "label=com.docker.compose.service=caddy", "--quiet"):
        raise ValueError("A public Caddy service is active. Resolve the deployment conflict before starting LAN mode.")
    manage.prepare_directories(data, backup, settings, False)
    cmd = ["docker", "compose", "-p", "tokenlibrary", "--env-file", str(ROOT / ".env"),
           "-f", str(ROOT / "deploy/compose.yaml"), "-f", str(ROOT / "deploy/compose.lan.yaml")]
    cmd.extend(manage.backup_compose_args(settings))
    subprocess.run(cmd + ["config", "--quiet"], check=True)
    subprocess.run(cmd + ["up", "-d", "--build" if build else "--no-build", "--wait", "--wait-timeout", "150",
                          "postgres", "app"], check=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("start", "serve", "status", "stop", "configure"))
    parser.add_argument("--no-build", action="store_true")
    args = parser.parse_args()
    if args.action == "stop":
        launch_agent.disable(JOB)
        print("LAN listener disabled. Local containers and data have been retained.")
    elif args.action == "serve":
        serve()
    elif args.action == "status":
        if not PROFILE.exists():
            print("Home network not configured")
            return
        host, link = require_home()
        print(f"https://{host}:{PORT}   LaunchAgent loaded: {launch_agent.running(JOB)}", flush=True)
        curl = ["/usr/bin/curl", "--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "6",
                "--cacert", str(HOME / "ca.pem")]
        for label, args in [
            ("LAN", ["--resolve", f"{host}:{PORT}:{link.ip}", f"https://{host}:{PORT}/health/ready"]),
            ("Mac", [f"https://127.0.0.1:{LOOPBACK_PORT}/health/ready"]),
        ]:
            print(label, subprocess.check_output(curl + args, text=True).strip())
    else:
        enroll()
        if args.action == "start":
            docker_start(not args.no_build)
            launch_agent.enable(JOB, Path(__file__), "serve")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Home LAN: {error}")
