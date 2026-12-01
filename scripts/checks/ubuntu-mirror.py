import sys

mirror = (
    "RUN for f in /etc/apt/sources.list /etc/apt/sources.list.d/ubuntu.sources; do "
    "if [ -f \"$f\" ]; then sed -i -e 's|http://archive.ubuntu.com|http://azure.archive.ubuntu.com|g' "
    "-e 's|http://security.ubuntu.com|http://azure.archive.ubuntu.com|g' \"$f\"; fi; done\n"
)

for path in sys.argv[1:]:
    lines = open(path).readlines()
    out = []
    for line in lines:
        out.append(line)
        if line.startswith("FROM ubuntu:"):
            out.append(mirror)
    open(path, "w").writelines(out)
    print(f"{path}: {sum(l.startswith('FROM ubuntu:') for l in lines)} stages use azure.archive.ubuntu.com")
