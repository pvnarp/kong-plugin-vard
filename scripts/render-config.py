#!/usr/bin/env python
# declarative/*.yaml, rendered from declarative/*.yaml.tmpl by `make render`.

# Kong's DB-less loader reads a literal file: it understands no substitution of its own,
# and decK's env interpolation never reaches Kong. So the two declarative configs used to
# carry a published API key, a published approver password and a published HMAC secret in
# git. They are templates now. This renders them, and the rendered files are gitignored.

#   make render                    values from .env               -> declarative/*.yaml
#   make render CONFIG_EXAMPLE=1   values from .env.example       -> declarative/*.yaml
#   python scripts/render-config.py --example --print-vars

# Precedence for every placeholder: the process environment, then the env file, then a
# derived value, then the built-in default below. A value that is present but empty counts
# as absent, because Kong rejects an empty auth.header_value and an empty credential.
import argparse
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMPL_DIR = os.path.join(ROOT, "declarative")

# Placeholder -> the value used when neither the environment nor the env file supplies one.
# These are all non-secret stand-ins: they let `kong config parse` and `make up-free` work
# on a fresh clone, and every one of them is meant to be replaced by `make env`.
DEFAULTS = {
    "DECK_DEMO_AGENT_KEY":     "demo-agent-key",
    "VARD_APPROVAL_USER":      "approver",
    "VARD_APPROVAL_PASS":      "change-me-before-you-demo",
    "DECK_VARD_STATE_SECRET":  "local-dev-only-not-a-secret",
    "DECK_ANTHROPIC_API_KEY":  "unset-anthropic-api-key",
    "DECK_GEMINI_API_KEY":     "unset-gemini-api-key",
    "DECK_OPENAI_API_KEY":     "unset-openai-api-key",
    "DECK_CLAUDE_MODEL":       "claude-sonnet-5",
    "DECK_GEMINI_MODEL":       "gemini-3.5-flash",
    "DECK_OPENAI_MODEL":       "gpt-5.4-mini",
}

# Never echoed to the terminal by --print-vars.
SECRETS = ("KEY", "PASS", "SECRET", "TOKEN")

PLACEHOLDER = re.compile(r"\$\{([A-Z][A-Z0-9_]*)\}")


def read_env_file(path):
    """KEY=VALUE pairs from a dotenv file. No shell, so nothing in it can execute."""
    values = {}
    if not os.path.isfile(path):
        return values
    with io.open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip().lstrip("\ufeff")
            if not line or line.startswith("#") or "=" not in line:
                continue
            name, _, value = line.partition("=")
            name = name.strip()
            if name.startswith("export "):
                name = name[len("export "):].strip()
            if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", name):
                continue
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            values[name] = value
    return values


def resolve(env_file_values, name):
    """Return (value, source). Empty counts as absent at every level."""
    for source, table in (("environment", os.environ), ("env file", env_file_values)):
        value = (table.get(name) or "").strip()
        if value:
            return value, source
    return DEFAULTS.get(name, ""), "default"


def build_values(env_path):
    env_file_values = read_env_file(env_path)
    values, sources = {}, {}

    for name in DEFAULTS:
        values[name], sources[name] = resolve(env_file_values, name)

    # The approval link is what a human's browser opens, so it has to carry the port the
    # proxy is actually published on. An explicit setting wins; otherwise it is derived.
    port, port_source = resolve(env_file_values, "KONG_PROXY_PORT")
    port = port or "8000"
    for name in ("VARD_APPROVAL_BASE_URL", "DECK_VARD_APPROVAL_BASE_URL"):
        value, source = resolve(env_file_values, name)
        if value:
            values["VARD_APPROVAL_BASE_URL"], sources["VARD_APPROVAL_BASE_URL"] = value, source
            break
    else:
        values["VARD_APPROVAL_BASE_URL"] = "http://localhost:%s/approvals" % port
        sources["VARD_APPROVAL_BASE_URL"] = "derived from KONG_PROXY_PORT=%s (%s)" % (port, port_source)
    return values, sources


def render(tmpl_path, out_path, values):
    with io.open(tmpl_path, encoding="utf-8") as f:
        text = f.read()

    unknown = sorted(set(PLACEHOLDER.findall(text)) - set(values))
    if unknown:
        sys.exit("render-config: %s uses placeholders nobody defines: %s"
                 % (os.path.basename(tmpl_path), ", ".join(unknown)))

    rendered = PLACEHOLDER.sub(lambda m: values[m.group(1)], text)
    banner = (
        "# GENERATED FILE. Rendered from %s by scripts/render-config.py (make render).\n"
        "# Do not edit: the next `make up-free` overwrites it. Edit the template instead.\n"
        "# This file is gitignored because it carries the credentials from your .env.\n"
        % os.path.basename(tmpl_path))
    with io.open(out_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(banner + rendered)
    return out_path


def main(argv=None):
    p = argparse.ArgumentParser(description="Render declarative/*.yaml from the templates.")
    p.add_argument("--example", action="store_true",
                   help="read .env.example instead of .env (what CI renders before kong config parse)")
    p.add_argument("--env-file", default=None, help="read this env file instead")
    p.add_argument("--print-vars", action="store_true",
                   help="list every placeholder and where its value came from; secrets stay redacted")
    p.add_argument("--quiet", action="store_true", help="print nothing on success")
    a = p.parse_args(argv)

    env_path = a.env_file or os.path.join(ROOT, ".env.example" if a.example else ".env")
    if not a.example and not a.env_file and not os.path.isfile(env_path):
        print("render-config: no .env yet, falling back to the built-in example values."
              "  Run `make env` first for real credentials.", file=sys.stderr)

    values, sources = build_values(env_path)

    templates = sorted(f for f in os.listdir(TMPL_DIR) if f.endswith(".yaml.tmpl"))
    if not templates:
        sys.exit("render-config: no *.yaml.tmpl under declarative/")

    written = []
    for name in templates:
        written.append(render(os.path.join(TMPL_DIR, name),
                              os.path.join(TMPL_DIR, name[:-len(".tmpl")]),
                              values))

    if a.print_vars:
        for name in sorted(values):
            shown = values[name]
            if any(word in name for word in SECRETS) and sources[name] != "default":
                shown = "<redacted, %d chars>" % len(shown)
            print("  %-28s %-24s %s" % (name, sources[name], shown))

    if not a.quiet:
        weak = [n for n in sorted(DEFAULTS) if sources[n] == "default"]
        print("rendered %s from %s"
              % (", ".join("declarative/" + os.path.basename(w) for w in written),
                 os.path.relpath(env_path, ROOT).replace("\\", "/")))
        if weak:
            print("  still on the built-in example values: %s" % ", ".join(weak))
    return 0


if __name__ == "__main__":
    sys.exit(main())
