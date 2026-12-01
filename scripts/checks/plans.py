import json
import sys

WATCHED = [
    "base",
    "bytestring",
    "containers",
    "text",
    "directory",
    "unix",
    "filepath",
    "process",
    "time",
    "template-haskell",
    "deepseq",
    "aeson",
    "crypton",
    "ram",
    "tls",
    "crypton-x509",
    "crypton-x509-validation",
    "cborg",
    "serialise",
    "warp",
    "warp-tls",
    "hashable",
    "constraints",
    "network-transport",
    "scientific",
]

report = sys.argv[1] == "--report"
failed = False
for path in sys.argv[2:] if report else sys.argv[1:]:
    with open(path) as f:
        plan = json.load(f)
    units = plan["install-plan"]
    pkgs = {}
    for u in units:
        src = u.get("pkg-src", {}).get("type", u["type"])
        pkgs[u["pkg-name"]] = (u["pkg-version"], src)
    print(f"== {path}: compiler {plan['compiler-id']}, {len(pkgs)} packages")
    for name in WATCHED:
        if name in pkgs:
            print(f"  {name} {pkgs[name][0]} ({pkgs[name][1]})")
    for name in ["memory", "basement"]:
        if name in pkgs:
            print(f"  FAIL: {name} {pkgs[name][0]} is in the plan")
            failed = True
    for name in ["cborg", "serialise"]:
        if name in pkgs and pkgs[name][1] != "source-repo":
            print(f"  FAIL: {name} is from {pkgs[name][1]}, not from git")
            failed = True
    if plan["compiler-id"] == "ghc-9.6.3":
        for name in ["directory", "unix", "filepath", "process"]:
            if name in pkgs and pkgs[name][1] != "pre-existing":
                print(f"  FAIL: {name} {pkgs[name][0]} is from {pkgs[name][1]}, not installed with GHC")
                failed = True

sys.exit(1 if failed and not report else 0)
