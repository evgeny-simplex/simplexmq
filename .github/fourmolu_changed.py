import re
import subprocess
import sys
import tempfile

base, head, fourmolu = sys.argv[1], sys.argv[2], sys.argv[3]


def run(args, data=None):
    return subprocess.run(args, input=data, capture_output=True)


def hunks(a, b):
    with tempfile.NamedTemporaryFile() as fa, tempfile.NamedTemporaryFile() as fb:
        fa.write(a)
        fa.flush()
        fb.write(b)
        fb.flush()
        out = run(["diff", "-U0", fa.name, fb.name]).stdout.decode("utf-8", "replace")
    res = []
    cur = None
    for line in out.splitlines():
        m = re.match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", line)
        if m:
            start, n = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
            cur = (start, n, [])
            res.append(cur)
        elif cur is not None and not line.startswith(("---", "+++")):
            cur[2].append(line)
    return res


def formatted(f, src):
    r = run([fourmolu, "--mode", "stdout", "--stdin-input-file", f], src)
    return r.returncode, r.stdout, r.stderr.decode("utf-8", "replace")


files = run(["git", "diff", "--name-only", base, head, "--", "*.hs"]).stdout.decode().split()
for f in files:
    diff = run(["git", "diff", "-U0", base, head, "--", f]).stdout.decode("utf-8", "replace")
    changed = set()
    for m in re.finditer(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", diff, re.M):
        start, n = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
        changed.update(range(max(1, start - 1), start + max(n, 1) + 1))
    new = run(["git", "show", f"{head}:{f}"]).stdout
    old = run(["git", "show", f"{base}:{f}"]).stdout
    code, out, err = formatted(f, new)
    if code != 0:
        ocode, _, _ = formatted(f, old)
        print(f"FAIL {f} (base {'fails too' if ocode != 0 else 'formats'}): {err.strip()[:300]}")
        continue
    hs = hunks(new, out)
    near = [h for h in hs if any(l in changed for l in range(h[0], h[0] + max(h[1], 1)))]
    ocode, oout, _ = formatted(f, old)
    base_hunks = len(hunks(old, oout)) if ocode == 0 else -1
    print(f"{'CHANGED' if near else 'ok'} {f}: hunks on changed lines {len(near)}, other hunks {len(hs) - len(near)}, base hunks {base_hunks}")
    for h in near:
        print(f"  @@ {h[0]},{h[1]}")
        for l in h[2]:
            print("   ", l[:220])
