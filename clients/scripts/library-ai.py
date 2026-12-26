#!/usr/bin/env python3
"""Call the local TokenLibrary AI API. Only connects to the server Mac's TLS listener."""
from __future__ import annotations

import argparse
import base64
import getpass
import hashlib
import http.client
import json
from pathlib import Path
import re
import ssl
import subprocess
import sys
import uuid
from urllib.parse import parse_qsl, urlencode

ROOT = Path(__file__).resolve().parents[2]
CA = ROOT / ".local/home/ca.pem"
BASE = "/api/v1/ai/"


def password(user: str, use_keychain: bool) -> str:
    if not use_keychain:
        return getpass.getpass("家庭书库密码 ")
    # Match HomeServer.localAccountService. Never request another keychain item.
    host = json.loads((ROOT / ".local/home/network.json").read_text())["host"]
    der = ssl.PEM_cert_to_DER_cert(CA.read_text())
    fp = hashlib.sha256(f"https://{host}:8443".encode() + der).hexdigest()
    result = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", "app.tokenlibrary.home." + fp, "-a", user, "-w"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=60,
    )
    if result.returncode != 0 or not result.stdout:
        raise ValueError("未能读取家庭书库的钥匙串项目，请确认系统授权或去掉 --keychain 手动输入。")
    return result.stdout.decode().rstrip("\r\n")


def target(path: str) -> str:
    route, _, query = path.lstrip("/").partition("?")
    if not re.fullmatch(r"meta|openapi\.json|imports|items(?:/[0-9a-fA-F-]{36}(?:/restore)?)?|blobs/[0-9a-fA-F-]{36}", route):
        raise ValueError("请传相对路径，例如 items 或 items/<UUID>。")
    return BASE + route + ("?" + urlencode(parse_qsl(query, keep_blank_values=True)) if query else "")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("method", choices=("GET", "POST", "PATCH", "DELETE"))
    parser.add_argument("path", help="items, items/<id>, items/<id>/restore, blobs/<id>, imports, meta")
    parser.add_argument("--user", default="token")
    parser.add_argument("--keychain", action="store_true", help="使用本机家庭图书馆钥匙串项目")
    parser.add_argument("--revision", type=int, help="If-Match")
    parser.add_argument("--key", type=uuid.UUID, help="重试同一写入使用的 UUID")
    parser.add_argument("--output", type=Path, help="下载到新文件，不覆盖已有文件")
    payload = parser.add_mutually_exclusive_group()
    payload.add_argument("--json", help="JSON 对象，传 - 从标准输入读取")
    payload.add_argument("--file", type=Path, help="上传 EPUB、PDF 或 Markdown")
    parser.add_argument("--folder", type=uuid.UUID, help="上传文件的目标文件夹")
    args = parser.parse_args()
    path = target(args.path)
    headers = {}
    body = None
    if args.revision is not None:
        headers["If-Match"] = f'"{args.revision}"'
    if args.key:
        headers["Idempotency-Key"] = str(args.key)
    if args.json is not None:
        obj = json.loads(sys.stdin.read() if args.json == "-" else args.json)
        body = json.dumps(obj, ensure_ascii=False).encode()
        headers["Content-Type"] = "application/json"
    if args.file:
        name = args.file.name
        if (args.method != "POST" or path != BASE + "imports" or any(c in name for c in '"\r\n\\')
                or args.file.suffix.lower() not in (".md", ".markdown", ".pdf", ".epub")
                or not args.file.is_file() or args.file.stat().st_size > 50_000_000):
            parser.error("请使用 POST imports --file 指定有效的 EPUB、PDF 或 Markdown 文件。")
        boundary = uuid.uuid4().hex
        headers["Content-Type"] = "multipart/form-data; boundary=" + boundary
        parts = []
        if args.folder:
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="folderId"\r\n\r\n{args.folder}\r\n'.encode())
        parts.extend([f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{name}"\r\n\r\n'.encode(),
                      args.file.read_bytes(), f'\r\n--{boundary}--\r\n'.encode()])
        body = b"".join(parts)
    if path.startswith(BASE + "blobs/") and not args.output:
        parser.error("下载原件时需要 --output")
    if args.output and args.output.exists():
        parser.error("目标文件已存在")
    context = ssl.create_default_context(cafile=str(CA))
    connection = http.client.HTTPSConnection("127.0.0.1", 18443, context=context, timeout=60)
    try:
        connection.connect()
        secret = password(args.user, args.keychain)
        headers["Authorization"] = "Basic " + base64.b64encode(f"{args.user}:{secret}".encode()).decode()
        connection.request(args.method, path, body=body, headers=headers)
        response = connection.getresponse()
        data = response.read()
        if not 200 <= response.status < 300:
            print(f"HTTP {response.status}", data.decode(errors="replace")[:2048], file=sys.stderr)
            return 1
        if args.output:
            with args.output.open("xb") as file:
                file.write(data)
        else:
            print(data.decode())
    finally:
        connection.close()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, http.client.HTTPException, subprocess.TimeoutExpired) as error:
        sys.exit(f"TokenLibrary 请求失败，{error}")
