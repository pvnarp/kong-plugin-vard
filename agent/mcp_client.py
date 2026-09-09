#!/usr/bin/env python3
"""Minimal MCP client - Streamable HTTP, protocol 2025-06-18. Stdlib only.

Used by bench/replay.py and for poking the gateway by hand. It is deliberately
dumb: it does not retry, does not reorder, and does not interpret verdicts. All
policy interpretation lives in replay.py so that the client can be trusted as a
plain transport.

  python agent/mcp_client.py --url http://localhost:8000/mcp --apikey demo-agent-key --list
  python agent/mcp_client.py --url http://localhost:8080/mcp --dump-tools tools.json
  python agent/mcp_client.py --url http://localhost:8000/mcp --apikey demo-agent-key \
      --call deploy_delete --args '{"resource_type":"environment","identifier":"prod-us-east"}'
"""
from __future__ import annotations
import argparse, json, sys, urllib.error, urllib.request

PROTOCOL = "2025-06-18"


class MCPClient:
    def __init__(self, url, headers=None, timeout=360.0, protocol=PROTOCOL):
        self.url, self.timeout, self.protocol = url, timeout, protocol
        self.headers = dict(headers or {})
        self.session_id = None
        self._id = 0

    def _post(self, payload, on_notification=None):
        """Send one JSON-RPC message. Returns (status, resp_headers, response|None, notifications)."""
        h = {"content-type": "application/json",
             "accept": "application/json, text/event-stream",
             "mcp-protocol-version": self.protocol, **self.headers}
        if self.session_id:
            h["mcp-session-id"] = self.session_id
        req = urllib.request.Request(self.url, data=json.dumps(payload).encode(), headers=h, method="POST")
        try:
            resp = urllib.request.urlopen(req, timeout=self.timeout)
        except urllib.error.HTTPError as e:
            resp = e  # HTTPError is a readable response too (Kong 401/403 land here)
        status = resp.getcode()
        rh = {k.lower(): v for k, v in resp.headers.items()}
        if rh.get("mcp-session-id"):
            self.session_id = rh["mcp-session-id"]
        want = payload.get("id")
        notifications, final = [], None
        if "text/event-stream" in rh.get("content-type", ""):
            # Hold path: progress notifications arrive first, the result last.
            buf = []
            for raw in resp:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if line.startswith("data:"):
                    buf.append(line[5:].lstrip())
                    continue
                if line:  # event:/id:/retry:/comment - ignored
                    continue
                if not buf:
                    continue
                try:
                    msg = json.loads("\n".join(buf))
                except json.JSONDecodeError:
                    buf = []
                    continue
                buf = []
                if isinstance(msg, dict) and msg.get("id") == want and want is not None:
                    final = msg
                    break
                notifications.append(msg)
                if on_notification:
                    on_notification(msg)
            resp.close()
        else:
            body = resp.read().decode("utf-8", "replace")
            try:
                final = json.loads(body) if body.strip() else None
            except json.JSONDecodeError:
                final = {"_non_json_body": body}
        return status, rh, final, notifications

    def _rpc(self, method, params=None, on_notification=None):
        self._id += 1
        msg = {"jsonrpc": "2.0", "id": self._id, "method": method}
        if params is not None:
            msg["params"] = params
        return self._post(msg, on_notification)

    def initialize(self, client_name="vard-bench", client_version="0.1.0"):
        st, rh, resp, _ = self._rpc("initialize", {
            "protocolVersion": self.protocol,
            "capabilities": {},
            "clientInfo": {"name": client_name, "version": client_version},
        })
        if st >= 400 or (resp or {}).get("error"):
            raise RuntimeError(f"initialize failed: HTTP {st} {json.dumps(resp)[:400]}")
        self._post({"jsonrpc": "2.0", "method": "notifications/initialized"})
        return (resp or {}).get("result", {})

    def tools_list(self):
        _, _, resp, _ = self._rpc("tools/list")
        return (resp or {}).get("result", {}).get("tools", [])

    def call_tool(self, name, arguments, on_notification=None):
        """Returns the full envelope so callers can classify verdicts themselves."""
        st, rh, resp, notes = self._rpc("tools/call", {"name": name, "arguments": arguments}, on_notification)
        return {"status": st, "headers": rh, "response": resp, "notifications": notes,
                "result": (resp or {}).get("result"), "error": (resp or {}).get("error")}


def main(argv=None):
    p = argparse.ArgumentParser(description="Minimal MCP Streamable HTTP client (2025-06-18)")
    p.add_argument("--url", default="http://localhost:8000/mcp")
    p.add_argument("--apikey", help="value for the Kong key-auth 'apikey' header")
    p.add_argument("--header", action="append", default=[], metavar="K: V")
    p.add_argument("--timeout", type=float, default=360.0)
    p.add_argument("--list", action="store_true", help="print tools/list")
    p.add_argument("--dump-tools", metavar="PATH", help="write tools/list to PATH as pinned JSON")
    p.add_argument("--call", metavar="TOOL")
    p.add_argument("--args", default="{}", help="JSON object of tool arguments")
    a = p.parse_args(argv)

    headers = {"apikey": a.apikey} if a.apikey else {}
    for h in a.header:
        k, _, v = h.partition(":")
        headers[k.strip().lower()] = v.strip()

    c = MCPClient(a.url, headers, timeout=a.timeout)
    info = c.initialize()
    if a.list or a.dump_tools:
        tools = c.tools_list()
        if a.dump_tools:
            doc = {"_protocol_version": info.get("protocolVersion", PROTOCOL),
                   "_server": info.get("serverInfo", {}), "tools": tools}
            with open(a.dump_tools, "w", encoding="utf-8") as f:
                json.dump(doc, f, indent=2)
                f.write("\n")
            print(f"wrote {len(tools)} tools to {a.dump_tools}")
        else:
            print(json.dumps(tools, indent=2))
    if a.call:
        out = c.call_tool(a.call, json.loads(a.args),
                          on_notification=lambda m: print(f"  <- {m.get('method')}: "
                                                          f"{json.dumps(m.get('params', {}))[:160]}", file=sys.stderr))
        print(json.dumps(out["response"], indent=2))
        return 1 if (out["result"] or {}).get("isError") or out["error"] else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
