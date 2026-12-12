import bisect
import mmap
import struct
import sys

CLOSURE_TYPES = """INVALID_OBJECT CONSTR CONSTR_1_0 CONSTR_0_1 CONSTR_2_0 CONSTR_1_1 CONSTR_0_2 CONSTR_NOCAF
FUN FUN_1_0 FUN_0_1 FUN_2_0 FUN_1_1 FUN_0_2 FUN_STATIC THUNK THUNK_1_0 THUNK_0_1 THUNK_2_0 THUNK_1_1
THUNK_0_2 THUNK_STATIC THUNK_SELECTOR BCO AP PAP AP_STACK IND IND_STATIC RET_BCO RET_SMALL RET_BIG RET_FUN
UPDATE_FRAME CATCH_FRAME UNDERFLOW_FRAME STOP_FRAME BLOCKING_QUEUE BLACKHOLE MVAR_CLEAN MVAR_DIRTY TVAR
ARR_WORDS MUT_ARR_PTRS_CLEAN MUT_ARR_PTRS_DIRTY MUT_ARR_PTRS_FROZEN_DIRTY MUT_ARR_PTRS_FROZEN_CLEAN
MUT_VAR_CLEAN MUT_VAR_DIRTY WEAK PRIM MUT_PRIM TSO STACK TREC_CHUNK ATOMICALLY_FRAME CATCH_RETRY_FRAME
CATCH_STM_FRAME WHITEHOLE SMALL_MUT_ARR_PTRS_CLEAN SMALL_MUT_ARR_PTRS_DIRTY SMALL_MUT_ARR_PTRS_FROZEN_DIRTY
SMALL_MUT_ARR_PTRS_FROZEN_CLEAN COMPACT_NFDATA CONTINUATION""".split()


class Elf:
    def __init__(self, path):
        self.f = open(path, "rb")
        self.m = mmap.mmap(self.f.fileno(), 0, access=mmap.ACCESS_READ)
        m = self.m
        assert m[:4] == b"\x7fELF"
        (self.phoff, self.shoff) = struct.unpack_from("<QQ", m, 0x20)
        (self.phentsize, self.phnum, self.shentsize, self.shnum, self.shstrndx) = struct.unpack_from("<HHHHH", m, 0x36)
        self.loads = []
        for i in range(self.phnum):
            (ptype, flags, off, vaddr, paddr, filesz, memsz, align) = struct.unpack_from("<IIQQQQQQ", m, self.phoff + i * self.phentsize)
            if ptype == 1:
                self.loads.append((vaddr, memsz, off, filesz, flags))
        self.loads.sort()
        self.starts = [l[0] for l in self.loads]

    def read(self, addr, n):
        i = bisect.bisect_right(self.starts, addr) - 1
        if i < 0:
            return None
        (vaddr, memsz, off, filesz, _) = self.loads[i]
        if addr + n > vaddr + memsz:
            return None
        rel = addr - vaddr
        if rel + n <= filesz:
            return self.m[off + rel: off + rel + n]
        return None

    def symbols(self):
        m = self.m
        secs = []
        for i in range(self.shnum):
            secs.append(struct.unpack_from("<IIQQQQIIQQ", m, self.shoff + i * self.shentsize))
        syms = []
        for (name, stype, flags, addr, off, size, link, info, align, entsize) in secs:
            if stype != 2:
                continue
            (_, _, _, _, stroff, _, _, _, _, _) = secs[link]
            for j in range(size // entsize):
                (st_name, st_info, st_other, st_shndx, st_value, st_size) = struct.unpack_from("<IBBHQQ", m, off + j * entsize)
                if st_value == 0 or st_shndx == 0 or m[stroff + st_name] == ord("$"):
                    continue
                end = m.find(b"\0", stroff + st_name)
                syms.append((st_value, m[stroff + st_name:end].decode(errors="replace")))
        syms.sort()
        return syms


class Analyzer:
    def __init__(self, binary, core):
        self.bin = Elf(binary)
        self.core = Elf(core)
        self.syms = self.bin.symbols()
        self.symaddrs = [s[0] for s in self.syms]

    def read(self, addr, n):
        r = self.core.read(addr, n)
        if r is None:
            r = self.bin.read(addr, n)
        return r

    def word(self, addr):
        r = self.read(addr, 8)
        return None if r is None else struct.unpack("<Q", r)[0]

    def u32(self, addr):
        r = self.read(addr, 4)
        return None if r is None else struct.unpack("<I", r)[0]

    def sym(self, addr):
        i = bisect.bisect_right(self.symaddrs, addr) - 1
        if i < 0 or addr > 0x10000000:
            return ""
        (a, name) = self.syms[i]
        return name if a == addr else "%s+%d" % (name, addr - a)

    def info(self, ip):
        if ip is None or ip == 0 or ip > 0x10000000 or ip % 4 != 0:
            return None
        ptrs = self.u32(ip - 16)
        nptrs = self.u32(ip - 12)
        ty = self.u32(ip - 8)
        srt = self.u32(ip - 4)
        if ty is None or ty >= len(CLOSURE_TYPES):
            return None
        return (CLOSURE_TYPES[ty], ptrs, nptrs, srt)

    def describe(self, v):
        if v is None:
            return "<unreadable>"
        s = self.sym(v)
        if s:
            inf = self.info(v)
            if inf and inf[0] != "INVALID_OBJECT":
                return "%s [%s ptrs=%d nptrs=%d srt/tag=%d]" % (s, inf[0], inf[1], inf[2], inf[3])
            return s
        if 0x4200000000 <= v < 0x5200000000:
            p = v & ~7
            h = self.word(p)
            hs = self.sym(h) if h is not None else ""
            return "heap tag=%d -> %s" % (v & 7, hs if hs else ("%#x" % h if h is not None else "<unreadable>"))
        return ""

    def bd(self, addr):
        b = (addr & ~0xFFFFF) | (((addr & 0xFFFFF) & ~0xFFF) >> 6)
        start = self.word(b)
        free = self.word(b + 8)
        link = self.word(b + 16)
        u = self.word(b + 24)
        gen = self.word(b + 32)
        r = self.read(b + 40, 12)
        if r is None:
            return "bdescr %#x unreadable" % b
        (gen_no, dest_no, node, flags, blocks) = struct.unpack("<HHHHI", r)
        return "bdescr %#x start=%#x free=%#x link=%#x u=%#x gen=%#x gen_no=%d dest_no=%d flags=%#x blocks=%d" % (
            b, start or 0, free or 0, link or 0, u or 0, gen or 0, gen_no, dest_no, flags, blocks)

    def dump(self, addr, before, after):
        base = addr & ~7
        for k in range(-before, after + 1):
            a = base + 8 * k
            v = self.word(a)
            mark = "=>" if k == 0 else "  "
            print("%s %#x: %s  %s" % (mark, a, "%#018x" % v if v is not None else "<unreadable>", self.describe(v)))

    def find(self, value, limit=40):
        pat = struct.pack("<Q", value)
        found = []
        m = self.core.m
        for (vaddr, memsz, off, filesz, flags) in self.core.loads:
            if filesz == 0:
                continue
            pos = off
            end = off + filesz
            while len(found) < limit:
                j = m.find(pat, pos, end)
                if j < 0:
                    break
                if (j - off) % 8 == 0:
                    found.append(vaddr + (j - off))
                pos = j + 1
        return found

    def words(self, addr, n):
        return [self.word((addr & ~7) + 8 * k) for k in range(n)]

    def short(self, v):
        if v is None:
            return "<unreadable>"
        d = self.describe(v)
        return "%#x(%s)" % (v, d) if d else "%#x" % v

    def chain(self, y, steps):
        for i in range(steps):
            (yi, y1, y2) = self.words(y, 3)
            print("[%d] y %#x: %s | %s | %s" % (i, y & ~7, self.short(yi), self.short(y1), self.short(y2)))
            if y2 is None or not (0x4200000000 <= y2 < 0x5200000000):
                return
            z = y2
            (zi, z1, z2, z3) = self.words(z, 4)
            print("    z %#x: %s | %s | %s | %s" % (z & ~7, self.short(zi), self.short(z1), self.short(z2), self.short(z3)))
            if z1 is not None and 0x4200000000 <= z1 < 0x5200000000:
                (ti, t1, t2) = self.words(z1, 3)
                print("    z.ind %#x: %s | %s | %s" % (z1, self.short(ti), self.short(t1), self.short(t2)))
            if y1 is not None and 0x4200000000 <= y1 < 0x5200000000:
                (vi, v1, v2) = self.words(y1, 3)
                print("    y.ind %#x: %s | %s | %s" % (y1, self.short(vi), self.short(v1), self.short(v2)))
            if z3 is None or not (0x4200000000 <= z3 < 0x5200000000):
                return
            y = z3

    def chainq(self, y, steps):
        prev = None
        last = None
        for i in range(steps):
            (yi, y1, y2) = self.words(y, 3)
            if y2 is None or not (0x4200000000 <= y2 < 0x5200000000):
                print("[%d] end y %#x: %s | %s | %s" % (i, y & ~7, self.short(yi), self.short(y1), self.short(y2)))
                return
            (zi, z1, z2, z3) = self.words(y2, 4)
            key = y1
            if key != prev:
                if last is not None:
                    print("[%d] last y %#x ind %s" % (last[0], last[1], self.short(last[2])))
                print("[%d] y %#x: %s | %s | z %#x" % (i, y & ~7, self.short(yi), self.short(y1), y2))
                print("    z %#x: %s | %s | %s | %s" % (y2 & ~7, self.short(zi), self.short(z1), self.short(z2), self.short(z3)))
                if z1 is not None and 0x4200000000 <= z1 < 0x5200000000:
                    (ti, t1, t2) = self.words(z1, 3)
                    print("    z.ind %#x: %s | %s | %s" % (z1, self.short(ti), self.short(t1), self.short(t2)))
                prev = key
                last = None
            else:
                last = (i, y & ~7, y1)
            if z3 is None or not (0x4200000000 <= z3 < 0x5200000000):
                print("[%d] end z.x %s" % (i, self.short(z3)))
                return
            y = z3
        print("[%d] steps exhausted at y %#x" % (steps, y & ~7))

    def ioref(self, addr, steps):
        for _ in range(8):
            p = addr & ~7
            ip = self.word(p)
            inf = self.info(ip)
            print("  %#x %s" % (p, self.describe(ip)))
            if inf is None:
                return
            if inf[0].startswith("MUT_VAR"):
                var = self.word(p + 8)
                print("  MutVar %#x value %s" % (p, self.short(var)))
                self.chain(var, steps)
                return
            addr = self.word(p + 8)

    def closure(self, addr):
        p = addr & ~7
        ip = self.word(p)
        inf = self.info(ip)
        print("closure %#x (tag %d) info=%#x %s" % (p, addr & 7, ip or 0, self.describe(ip)))
        if inf:
            n = min(1 + inf[1] + inf[2] + 2, 24)
            self.dump(p, 0, n)
        print("  " + self.bd(p))


def main():
    a = Analyzer(sys.argv[1], sys.argv[2])
    names = {name: addr for (addr, name) in a.syms}
    for line in open(sys.argv[3]):
        parts = line.split()
        if not parts or parts[0].startswith("#"):
            continue
        cmd = parts[0]
        print("\n### " + line.strip())
        if cmd == "named":
            for n in parts[1:]:
                if n in names:
                    a.closure(names[n])
                else:
                    print("no symbol " + n)
            continue
        if cmd == "disas":
            import capstone
            md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
            start = names[parts[1]] if parts[1] in names else int(parts[1], 0)
            code = a.read(start, 4 * int(parts[2]))
            for ins in md.disasm(code, start):
                print("%#x %-28s %s %s" % (ins.address, a.sym(ins.address), ins.mnemonic, ins.op_str))
            continue
        if cmd == "ioref":
            if parts[1] in names:
                a.ioref(names[parts[1]], int(parts[2]))
            else:
                print("no symbol " + parts[1])
            continue
        args = [int(x, 0) for x in parts[1:]]
        if cmd == "sym":
            for x in args:
                print("%#x %s" % (x, a.describe(x)))
        elif cmd == "dump":
            a.dump(args[0], args[1], args[2])
        elif cmd == "find":
            for x in args:
                for loc in a.find(x):
                    print("%#x at %#x  %s" % (x, loc, a.bd(loc)))
                    a.dump(loc, 4, 4)
        elif cmd == "bd":
            for x in args:
                print(a.bd(x))
        elif cmd == "closure":
            for x in args:
                a.closure(x)
        elif cmd == "chain":
            a.chain(args[0], args[1])
        elif cmd == "chainq":
            a.chainq(args[0], args[1])
        sys.stdout.flush()


main()
