#!/usr/bin/env python3
"""The agent workflow, run on the VM (tests/vm/e2e.sh): an MCP client drives mcp/serverforge-mcp the way an AI
agent does, in one session, and prints what happened as JSON lines. Argument: the config the user asked for."""
import json
import os
import subprocess
import sys

cfg = sys.argv[1]
forge = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
p = subprocess.Popen(["sudo", "env", f"SF_MCP_SETUP={forge}/setup.sh", "python3", f"{forge}/mcp/serverforge-mcp"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
n = 0


def rpc(method, params=None):
    global n
    n += 1
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params or {}}) + "\n")
    p.stdin.flush()
    while True:
        m = json.loads(p.stdout.readline())
        if m.get("id") == n:
            return m


def tool(name, **args):
    r = rpc("tools/call", {"name": name, "arguments": args})["result"]
    t = r["content"][0]["text"]
    try:
        t = json.loads(t)
    except ValueError:
        pass
    return bool(r.get("isError")), t


def say(**kw):
    print(json.dumps(kw), flush=True)


init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
_, mods = tool("list_modules")
say(step="handshake", ok=init["result"]["serverInfo"]["name"] == "serverforge" and len(mods.get("modules", [])) > 20)
err, _ = tool("apply", config=cfg, modules=["base"], approval_token="guess")
say(step="apply_without_dry_run_refused", ok=err)
_, st = tool("status")
say(step="status", ok=isinstance(st, dict) and "containers" in st and "health" in st)
_, plan = tool("dry_run", config=cfg, modules=["base"])
tok = plan.get("approval_token") if isinstance(plan, dict) else None
say(step="dry_run", ok=bool(tok) and plan.get("ok") is True and plan.get("plan") == ["base"])
err, run = tool("apply", config=cfg, modules=["base"], approval_token=tok)
say(step="apply", ok=(not err) and isinstance(run, dict) and run.get("ok") is True and run.get("dry_run") is False,
    detail=None if not err else str(run)[:300])
err, _ = tool("apply", config=cfg, modules=["base"], approval_token=tok)
say(step="token_reuse_refused", ok=err)
_, plan2 = tool("dry_run", config=cfg, modules=["base"])
with open(cfg) as f:
    text = f.read()
with open(cfg, "w") as f:          # the config changes after its dry run (by hand, or another agent)
    f.write(text + '\nDASH_TITLE="changed"\n')
err, _ = tool("apply", config=cfg, modules=["base"], approval_token=plan2.get("approval_token"))
say(step="changed_config_refused", ok=err)
with open(cfg, "w") as f:
    f.write(text)
p.stdin.close()
p.wait()
