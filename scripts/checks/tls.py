import struct
import sys
from collections import OrderedDict

HRR_RANDOM = bytes.fromhex("cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c")

GROUPS = {
    23: "P-256",
    24: "P-384",
    25: "P-521",
    29: "X25519",
    30: "X448",
    256: "FFDHE2048",
    257: "FFDHE3072",
    258: "FFDHE4096",
    259: "FFDHE6144",
    260: "FFDHE8192",
    4588: "X25519MLKEM768",
    4587: "P256MLKEM768",
    4589: "P384MLKEM1024",
}

VERSIONS = {0x0303: "TLS 1.2", 0x0304: "TLS 1.3"}


def group_name(g):
    return GROUPS.get(g, str(g))


def read_packets(path):
    with open(path, "rb") as f:
        data = f.read()
    magic = data[:4]
    if magic in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1"):
        endian = "<"
    else:
        endian = ">"
    linktype = struct.unpack(endian + "I", data[20:24])[0]
    pos = 24
    while pos + 16 <= len(data):
        _, _, incl, _ = struct.unpack(endian + "IIII", data[pos : pos + 16])
        pos += 16
        yield linktype, data[pos : pos + incl]
        pos += incl


def tcp_segment(linktype, frame):
    if linktype == 1:
        ethertype = struct.unpack(">H", frame[12:14])[0]
        ip = frame[14:]
    elif linktype == 113:
        ethertype = struct.unpack(">H", frame[14:16])[0]
        ip = frame[16:]
    elif linktype == 276:
        ethertype = struct.unpack(">H", frame[0:2])[0]
        ip = frame[20:]
    else:
        raise ValueError(f"link type {linktype}")
    if ethertype == 0x0800:
        ihl = (ip[0] & 0x0F) * 4
        if ip[9] != 6:
            return None
        src, dst = ip[12:16], ip[16:20]
        total = struct.unpack(">H", ip[2:4])[0]
        tcp = ip[ihl:total]
    elif ethertype == 0x86DD:
        if ip[6] != 6:
            return None
        src, dst = ip[8:24], ip[24:40]
        tcp = ip[40 : 40 + struct.unpack(">H", ip[4:6])[0]]
    else:
        return None
    sport, dport, seq = struct.unpack(">HHI", tcp[0:8])
    offset = (tcp[12] >> 4) * 4
    flags = tcp[13]
    return (src, sport, dst, dport), seq, flags, tcp[offset:]


def streams(path):
    data = OrderedDict()
    for linktype, frame in read_packets(path):
        seg = tcp_segment(linktype, frame)
        if seg is None:
            continue
        key, seq, flags, payload = seg
        s = data.setdefault(key, {"isn": None, "chunks": {}})
        if flags & 0x02:
            s["isn"] = seq + 1
        if payload and seq not in s["chunks"]:
            s["chunks"][seq] = payload
    result = OrderedDict()
    for key, s in data.items():
        if s["isn"] is None or not s["chunks"]:
            continue
        buf = b""
        expected = s["isn"]
        for seq in sorted(s["chunks"]):
            chunk = s["chunks"][seq]
            if seq < expected:
                chunk = chunk[expected - seq :]
            elif seq > expected:
                break
            buf += chunk
            expected += len(chunk)
        result[key] = buf
    return result


def extensions(body, pos):
    if pos + 2 > len(body):
        return {}
    end = pos + 2 + struct.unpack(">H", body[pos : pos + 2])[0]
    pos += 2
    exts = {}
    while pos + 4 <= end:
        t, n = struct.unpack(">HH", body[pos : pos + 4])
        exts[t] = body[pos + 4 : pos + 4 + n]
        pos += 4 + n
    return exts


def client_hello(body):
    pos = 2 + 32
    pos += 1 + body[pos]
    pos += 2 + struct.unpack(">H", body[pos : pos + 2])[0]
    pos += 1 + body[pos]
    exts = extensions(body, pos)
    shares = []
    ks = exts.get(51, b"")
    if ks:
        p = 2
        while p + 4 <= len(ks):
            g, n = struct.unpack(">HH", ks[p : p + 4])
            shares.append(group_name(g))
            p += 4 + n
    supported = []
    sg = exts.get(10, b"")
    for p in range(2, len(sg), 2):
        supported.append(group_name(struct.unpack(">H", sg[p : p + 2])[0]))
    return {"key_shares": shares, "supported_groups": supported}


def server_hello(body):
    random = body[2:34]
    pos = 34
    pos += 1 + body[pos]
    cipher = struct.unpack(">H", body[pos : pos + 2])[0]
    pos += 3
    exts = extensions(body, pos)
    ks = exts.get(51, b"")
    group = group_name(struct.unpack(">H", ks[0:2])[0]) if len(ks) >= 2 else None
    sv = exts.get(43, b"")
    version = VERSIONS.get(struct.unpack(">H", sv[0:2])[0]) if len(sv) >= 2 else "TLS 1.2"
    return {"hrr": random == HRR_RANDOM, "group": group, "version": version, "cipher": f"0x{cipher:04x}"}


def handshakes(buf):
    pos = 0
    out = []
    while pos + 5 <= len(buf):
        ctype = buf[pos]
        n = struct.unpack(">H", buf[pos + 3 : pos + 5])[0]
        record = buf[pos + 5 : pos + 5 + n]
        pos += 5 + n
        if ctype == 21:
            out.append(("alert", record))
        elif ctype == 22:
            p = 0
            while p + 4 <= len(record):
                htype = record[p]
                hn = int.from_bytes(record[p + 1 : p + 4], "big")
                out.append((htype, record[p + 4 : p + 4 + hn]))
                p += 4 + hn
        elif ctype == 23:
            break
    return out


def main():
    pcap = sys.argv[1]
    servers = {}
    for arg in sys.argv[2:]:
        port, label = arg.split("=", 1)
        servers[int(port)] = label
    data = streams(pcap)
    rows = []
    for (src, sport, dst, dport), buf in data.items():
        if dport not in servers:
            continue
        back = data.get((dst, dport, src, sport), b"")
        chs = [client_hello(b) for t, b in handshakes(buf) if t == 1]
        shs = [server_hello(b) for t, b in handshakes(back) if t == 2]
        alerts = [b.hex() for t, b in handshakes(back) if t == "alert"]
        if not chs:
            continue
        final = next((s for s in shs if not s["hrr"]), None)
        rows.append(
            {
                "server": servers[dport],
                "port": dport,
                "client_port": sport,
                "offered_key_shares": chs[0]["key_shares"],
                "supported_groups": chs[0]["supported_groups"],
                "hello_retry_request": any(s["hrr"] for s in shs),
                "group": final["group"] if final else None,
                "version": final["version"] if final else None,
                "alerts": alerts,
            }
        )
    for r in rows:
        print(
            f"{r['server']} (port {r['port']}), client port {r['client_port']}: "
            f"{r['version']}, group {r['group']}, HelloRetryRequest {'yes' if r['hello_retry_request'] else 'no'}, "
            f"client key shares {','.join(r['offered_key_shares'])}, "
            f"client groups {','.join(r['supported_groups'])}"
            + (f", alerts {' '.join(r['alerts'])}" if r["alerts"] else "")
        )
    print()
    print("Summary:")
    summary = OrderedDict()
    for r in rows:
        k = (r["server"], r["version"], r["group"], r["hello_retry_request"])
        summary[k] = summary.get(k, 0) + 1
    for (server, version, group, hrr), n in summary.items():
        print(f"  {server}: {n} connections, {version}, group {group}, HelloRetryRequest {'yes' if hrr else 'no'}")
    failed = [r for r in rows if r["hello_retry_request"] or r["group"] != "X448"]
    if not rows or failed:
        print(f"FAIL: {len(failed)} of {len(rows)} connections without X448 or with HelloRetryRequest")
        sys.exit(1)


main()
