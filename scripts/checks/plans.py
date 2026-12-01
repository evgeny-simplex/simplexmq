import json
import sys

INSTALLED = [
    "array",
    "base",
    "binary",
    "bytestring",
    "containers",
    "deepseq",
    "directory",
    "exceptions",
    "file-io",
    "filepath",
    "mtl",
    "os-string",
    "parsec",
    "pretty",
    "process",
    "stm",
    "template-haskell",
    "text",
    "time",
    "transformers",
    "unix",
]

WATCHED = [
    "aeson",
    "constraints",
    "cborg",
    "crypton",
    "hashable",
    "hspec",
    "network",
    "network-transport",
    "postgresql-libpq",
    "postgresql-simple",
    "QuickCheck",
    "scientific",
    "serialise",
    "time-compat",
    "tls",
    "warp",
    "warp-tls",
]

failed = False
for path in sys.argv[1:]:
    with open(path) as f:
        plan = json.load(f)
    pkgs = {}
    for u in plan["install-plan"]:
        pkgs[u["pkg-name"]] = (u["pkg-version"], u.get("pkg-src", {}).get("type", u["type"]))
    print(f"== {path}: compiler {plan['compiler-id']}, {len(pkgs)} packages")
    for name in INSTALLED:
        if name in pkgs:
            version, src = pkgs[name]
            mark = "" if src == "pre-existing" else "  REBUILT"
            print(f"  {name} {version} ({src}){mark}")
    for name in WATCHED:
        if name in pkgs:
            print(f"  {name} {pkgs[name][0]} ({pkgs[name][1]})")
    for name in ["memory", "basement"]:
        if name in pkgs:
            print(f"  FAIL: {name} {pkgs[name][0]} is in the plan")
            failed = True

sys.exit(1 if failed else 0)
