"""Authenticated, stateless MCP POSTs. The Mac app still enforces its own per-computer permissions."""
import asyncio
from collections.abc import Callable
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path


def _bridge():
    # Load exactly the bridge from this checkout, without extending sys.path in the HTTP server.
    path = Path(__file__).resolve().parents[1] / "bridge" / "sidea_mcp.py"
    spec = spec_from_file_location("sidea_mcp", path)
    if not spec or not spec.loader:
        raise ImportError("Missing Side A MCP bridge")
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


mcp = _bridge()
PROTOCOLS = mcp.PROTOCOLS
MAX_INPUT = mcp.MAX_INPUT


def _catalog(control):
    tools = {}
    for tool in mcp.TOOLS:
        read = tool["annotations"]["readOnlyHint"]
        if read or control:
            scopes = ["sidea.read"] if read else ["sidea.read", "sidea.control"]
            schemes = [{"type": "oauth2", "scopes": scopes}]
            tools[tool["name"]] = {**tool, "securitySchemes": schemes, "_meta": {"securitySchemes": schemes}}
    return tools


def _visible(result, computers):
    # Rebuild both representations. Forwarding the original text block would expose the full list.
    rows = []
    for row in result.get("structuredContent", {}).get("computers", []):
        computer = row["computer"]
        access = row["access"]
        if computer in computers and access in ("read", "control"):
            rows.append({"computer": computer, "name": row["name"], "access": access if computers[computer] else "read"})
    data = {"computers": rows}
    return {"content": [{"type": "text", "text": mcp.encode(data).decode()}], "structuredContent": data}


def _call(root, tools, params, active):
    # A request may have waited in the executor queue while the owner revoked access.
    if active():
        return mcp.call(root, tools, params)
    return None


async def dispatch(body: bytes, root: Path, computers: dict[str, bool], version: str, active: Callable[[], bool],
                   record: Callable[[str, str, str], None]) -> tuple[int, dict | None]:
    if len(body) > MAX_INPUT:
        return 413, None
    if not active():
        return 401, None
    try:
        request = mcp.decode(body)
        mcp.encode(request)  # Reject non-finite numbers and unpaired surrogates before any side effect.
    except (ValueError, RecursionError):
        return 400, mcp.failure(-32700, "Parse error")
    if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
        return 400, mcp.failure(-32600, "Invalid Request")
    if "id" not in request:
        return 202, None
    identifier = request["id"]
    if type(identifier) not in (str, int):
        return 400, mcp.failure(-32600, "Invalid Request")
    tools = _catalog(any(computers.values()))
    if request["method"] != "tools/call":
        return 200, mcp.handle(body, root, tools, version)

    params = request.get("params")
    name = params.get("name") if isinstance(params, dict) else None
    if not isinstance(name, str) or name not in tools:
        return 200, mcp.failure(-32602, "Unknown or disabled Side A tool.", identifier)
    write = not tools[name]["annotations"]["readOnlyHint"]
    args = params.get("arguments", {})
    computer = args.get("computer") if isinstance(args, dict) else None
    if name != "sidea_computers" and (not isinstance(computer, str) or computer not in computers or (write and not computers[computer])):
        return 200, mcp.failure(-32602, "Choose a computer with permission for this action.", identifier)

    try:
        result = await asyncio.to_thread(_call, root, tools, params, active)
    except (ValueError, RecursionError) as error:
        return 200, mcp.failure(-32602, str(error), identifier)
    except asyncio.CancelledError:
        if write:
            record(name, computer, "unknown")
        raise
    if result is None:
        return 401, None
    if write:
        record(name, computer, "failed" if result.get("isError") else "accepted")
    if not active():
        return 401, None
    if name == "sidea_computers" and not result.get("isError"):
        result = _visible(result, computers)
    return 200, {"jsonrpc": "2.0", "id": identifier, "result": result}
