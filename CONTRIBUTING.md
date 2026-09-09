# Contributing

Vard is a Kong Gateway 3.15 plugin: it reads the arguments of an MCP `tools/call` and returns allow,
deny or hold. Start with [README.md](README.md) and [`rules.example.yaml`](rules.example.yaml).

Apache-2.0. By contributing you agree your work is licensed under it.

## Dev loop

```bash
make up-free     # DB-less Kong 3.15.0.5 from declarative/kong-free.yaml, plus the mock
make reload      # reload the plugin Lua after editing handler.lua, schema.lua or ui.lua
make logs        # gateway logs
make test        # busted: the policy engine, the handler, the manifest notary, the ledger
make lint        # luacheck over kong/ and spec/
```

`make test` and `make lint` run inside the Kong image, so no local Lua is needed. On a DB-less node
`make reload` restarts the container and wipes the `lua_shared_dict`: never reload with a hold in flight.

With a licence, `make up-local` adds `ai-mcp-proxy` and consumer groups. With Konnect credentials in
`.env`, `make up` runs a hybrid data plane and `make sync-vard` syncs it. See [`docs/REFERENCE.md`](docs/REFERENCE.md).

## Before you open a PR

Run `make lint` and `make test`. The suite must stay green and must keep reproducing the ledger,
`24 calls, 19 allowed, 4 denied, 1 held`, with no gateway in the path.

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs five jobs, each reproducible locally:

| Job | What it runs |
|---|---|
| `lint` | `make lint` |
| `test` | `make test` |
| `config` | `make render CONFIG_EXAMPLE=1`, then `kong config parse` on the rendered declarative files and `deck file validate` on `deck/*.yaml` |
| `scripts` | `bash -n` on every shell script and `python -m py_compile` on every Python file |
| `links` | `python scripts/check-links.py` |

## Where the ruleset lives

1. [`rules.example.yaml`](rules.example.yaml)
2. [`deck/02-vard.yaml`](deck/02-vard.yaml)
3. [`deck/03-quarantine.yaml`](deck/03-quarantine.yaml)
4. [`declarative/kong.yaml.tmpl`](declarative/kong.yaml.tmpl)
5. [`declarative/kong-free.yaml.tmpl`](declarative/kong-free.yaml.tmpl)

The `rules:` block is copied, not generated, so the five must be kept in sync by hand.

## Layout

- `kong/plugins/vard/`: the plugin, `schema.lua`, `handler.lua` and `ui.lua`
- `spec/vard/`: the busted specs, policy, transcript, handler, dashboard and manifest
- `deck/`: decK files for Konnect and a licensed gateway
- `declarative/`: DB-less profiles, rendered from the `.tmpl` files by `make render`
- `mock-deploy-mcp/`: offline stub MCP server, must answer `GET /health`
- `bench/`: the pinned transcript and `replay.py`
- `fixtures/tickets/`: the ticket bodies the live agent reads
- `scripts/`: shell and Python helpers, Python 3.11+ throughout
- `docs/`: [`REFERENCE.md`](docs/REFERENCE.md), configuration, rule syntax, bench, decK and the mock

## Constraints

- Keep to `schema.lua`, `handler.lua` and `ui.lua`. No new modules, DAOs, Admin API or migrations.
- No `init_worker` and no `ngx.timer.*`. Shared-dict TTLs do the cleanup.
- No filesystem access. Raise `client_body_buffer_size` rather than reading a body from disk.
- The body is the sole authority. Never add a header pre-filter; a `Mcp-Method` that disagrees with
  the body is denied with `METHOD_HEADER_MISMATCH`.
- Fail closed and never with a 500. Operators must not throw on nil operands, so every new branch
  needs a nil-safe path.
