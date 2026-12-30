"""Foreground HTTPS gateway with a private, local-only management socket."""
import argparse
import asyncio
from contextlib import asynccontextmanager, suppress
import fcntl
import json
import logging
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import ssl
import stat
import subprocess
from urllib.parse import urlsplit

from aiohttp import web

from gateway import Gateway

DEFAULT_ROOT = Path.home() / "Library/Application Support/SideA"


def origin(value):
    parsed = urlsplit(value)
    domain = parsed.hostname or ""
    if (not domain or len(domain) > 253 or (not parsed.port and ":" in parsed.netloc)
            or value != "https://" + domain + (f":{parsed.port}" if parsed.port else "")
            or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part) for part in domain.split("."))):
        raise ValueError("Use a lowercase HTTPS origin with no path, e.g. https://mcp.example.com")
    return value


def tls(cert, key):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, key)
    return context


def admin_path(root):
    return root / "runtime/cloud/admin.sock"


async def administer(gateway, reader, writer):
    try:
        line = await asyncio.wait_for(reader.readline(), timeout=3)
        reply = gateway.admin(line.decode().strip())
        writer.write(json.dumps(reply).encode() + b"\n")
        await writer.drain()
    except (ValueError, OSError, TimeoutError):
        pass
    finally:
        writer.close()


@asynccontextmanager
async def management(gateway):
    path = admin_path(gateway.root)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    folder = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(folder)
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("The gateway control directory must be private to your account.")
        try:
            fcntl.flock(folder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("A gateway is already running for this Side A folder.") from None
        if path.exists() and not stat.S_ISSOCK(path.lstat().st_mode):
            raise ValueError("Cannot create the gateway's control socket.")
        path.unlink(missing_ok=True)
        server = await asyncio.start_unix_server(lambda r, w: administer(gateway, r, w), path=str(path), limit=512)
        try:
            path.chmod(0o600)
            async with server:
                yield
        finally:
            path.unlink(missing_ok=True)
    finally:
        os.close(folder)


async def command(root, action):
    try:
        reader, writer = await asyncio.open_unix_connection(str(admin_path(root)), limit=1024 * 1024)
    except (FileNotFoundError, ConnectionRefusedError):
        raise ValueError("Start scripts/sidea-cloud serve first.") from None
    try:
        writer.write(action.encode() + b"\n")
        await writer.drain()
        return json.loads(await asyncio.wait_for(reader.readline(), timeout=5))
    finally:
        writer.close()


def tailscale():
    cli = shutil.which("tailscale") or "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    def status(*args):
        return json.loads(subprocess.check_output([cli, *args, "status", "--json"], timeout=10))

    config = status("funnel")
    if any(config.get(k) for k in ("TCP", "Web", "AllowFunnel", "Foreground")):
        raise ValueError("This Mac already has Tailscale Serve or Funnel settings. Use a dedicated HTTPS origin.")
    state = status()
    if state.get("BackendState") != "Running":
        raise ValueError("Connect this Mac to Tailscale first.")
    return cli, origin("https://" + state["Self"]["DNSName"].rstrip("."))


async def serve(args):
    proxy = None
    if args.tailscale:
        if args.cert or args.key or args.bind != "127.0.0.1":
            raise ValueError("Funnel manages public HTTPS and connects only to loopback.")
        proxy, issuer = tailscale()
    else:
        issuer = origin(args.origin)
    if bool(args.cert) != bool(args.key):
        raise ValueError("Provide both --cert and --key.")
    if not args.cert and args.bind != "127.0.0.1":
        raise ValueError("Use --cert and --key when listening beyond loopback.")
    if not 0 <= args.port <= 65535:
        raise ValueError("Choose a valid port.")
    context = tls(args.cert, args.key) if args.cert else None
    with (Path(__file__).resolve().parents[1] / "scripts/Info.plist").open("rb") as source:
        version = plistlib.load(source)["CFBundleShortVersionString"]
    gateway = Gateway(issuer, args.root, version)
    runner = web.AppRunner(gateway.app(), access_log=None, shutdown_timeout=5)
    stopped = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stopped.set)
    async with management(gateway):
        await runner.setup()
        child = None
        try:
            site = web.TCPSite(runner, args.bind, args.port, ssl_context=context)
            await site.start()
            port = runner.addresses[0][1]
            print(f"Listening on {args.bind}:{port}. Connector URL {issuer}/mcp", flush=True)
            if proxy:
                child = await asyncio.create_subprocess_exec(proxy, "funnel", f"http://127.0.0.1:{port}")
                quit_task = asyncio.create_task(stopped.wait())
                await asyncio.wait([asyncio.create_task(child.wait()), quit_task], return_when=asyncio.FIRST_COMPLETED)
                if not stopped.is_set():
                    raise ValueError("Tailscale Funnel exited. Check its messages before connecting.")
            else:
                await stopped.wait()
        finally:
            if child is not None and child.returncode is None:
                with suppress(ProcessLookupError):
                    child.terminate()
                await child.wait()
            await runner.cleanup()


async def main():
    parser = argparse.ArgumentParser(description="Side A remote MCP for Claude and ChatGPT")
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    actions = parser.add_subparsers(dest="action", required=True)
    run = actions.add_parser("serve", help="Run in the foreground. Stopping forgets all connected clients.")
    where = run.add_mutually_exclusive_group(required=True)
    where.add_argument("--origin", help="Public HTTPS origin, with no trailing slash")
    where.add_argument("--tailscale", action="store_true", help="Publish only this gateway via a foreground Tailscale Funnel")
    run.add_argument("--port", type=int, default=0, help="Local port (default: automatically allocated)")
    run.add_argument("--bind", default="127.0.0.1", help="Bind address. Non-loopback requires a certificate and key.")
    run.add_argument("--cert", type=Path, help="TLS certificate chain, unless using a terminating HTTPS proxy")
    run.add_argument("--key", type=Path, help="TLS private key for that chain")
    actions.add_parser("pair", help="Generate a single-use code to paste into the connection page")
    actions.add_parser("status", help="Show the connector URL and current grants")
    actions.add_parser("activity", help="Show up to 100 recent start and message calls, without prompts")
    actions.add_parser("disconnect", help="Revoke an access grant and its refresh tokens").add_argument("id")
    args = parser.parse_args()
    if args.action == "serve":
        await serve(args)
    else:
        action = f"disconnect {args.id}" if args.action == "disconnect" else args.action
        result = await command(args.root, action)
        if args.action == "pair":
            print("Paste only into the Side A connection page within five minutes.\n" + result["code"])
        else:
            print(json.dumps(result, indent=2))


if __name__ == "__main__":
    os.umask(0o077)
    # Never include request targets, OAuth parameters or bearer headers in server logs.
    logging.getLogger("aiohttp").disabled = True
    logging.getLogger("aiohttp.server").disabled = True
    try:
        asyncio.run(main())
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        raise SystemExit(f"Side A MCP: {exc}") from None
