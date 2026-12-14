import struct, sys, collections

path = sys.argv[1]
data = open(path, 'rb').read()

def u32(o): return struct.unpack_from('<I', data, o)[0]
def u64(o): return struct.unpack_from('<Q', data, o)[0]

assert data[:4] == b'MDMP'
nstreams = u32(8); ddir = u32(12)
streams = {}
for i in range(nstreams):
    o = ddir + i*12
    t, size, rva = u32(o), u32(o+4), u32(o+8)
    if t: streams.setdefault(t, []).append((size, rva))

# ---- modules
mods = []
size, rva = streams[4][0]
n = u32(rva)
for i in range(n):
    b = rva + 4 + i*108
    base = u64(b)
    msize = u32(b+8)
    nameRva = u32(b+4+ 4+4+4+4+4+ 8+4+4+4+4+4+ 4+4+4+4+4+ 24+4+4+4+ 4*4)
    # safer: module struct layout:
    # ULONG64 BaseOfImage(0); ULONG32 SizeOfImage(8); ULONG32 CheckSum(12); ULONG32 TimeDateStamp(16);
    # RVA ModuleNameRva(20); VS_FIXEDFILEINFO(24..76); MINIDUMP_LOCATION_DESCRIPTOR CvRecord(76..84);
    # MINIDUMP_LOCATION_DESCRIPTOR MiscRecord(84..92); ULONG64 Reserved0(92); ULONG64 Reserved1(100) => 108
    nameRva = u32(b+20)
    nlen = u32(nameRva)
    name = data[nameRva+4:nameRva+4+nlen].decode('utf-16-le', 'replace')
    mods.append((base, msize, name))

def mod_for(addr):
    for base, size, name in mods:
        if base <= addr < base + size:
            return name, addr - base
    return None, None

# ---- exception
size, rva = streams[6][0]
tid = u32(rva)
code = u32(rva+8)
flags = u32(rva+12)
addr = u64(rva+24)
npar = u32(rva+32)
params = [u64(rva+40+8*i) for i in range(min(npar,15))]
print(f"Crash thread {tid}  code 0x{code:08X}  flags 0x{flags:X}  addr 0x{addr:X}  params {[hex(p) for p in params]}")
print("Fault module:", mod_for(addr))

# ---- threads + contexts
threads = {}
size, rva = streams[3][0]
n = u32(rva)
ctx_size = 0x4d0
for i in range(n):
    b = rva + 4 + i*48
    t = u32(b)
    stack_start = u64(b+24)
    stack_size = u32(b+32)
    ctx_rva = u32(b+40)
    ctx_len = u32(b+44)
    threads[t] = dict(stack=(stack_start, stack_size), ctx=(ctx_rva, ctx_len))

# ---- memory ranges from MemoryList (stream 5)
mem = []
if 5 in streams:
    size, rva = streams[5][0]
    cnt = u32(rva)
    for i in range(cnt):
        b = rva + 4 + i*16
        start = u64(b)
        msize = u32(b+8)
        mrva = u32(b+12)
        mem.append((start, msize, mrva))
mem.sort()

def read_mem(a, ln):
    for start, msize, mrva in mem:
        if start <= a and a+ln <= start+msize:
            off = mrva + (a-start)
            return data[off:off+ln]
    return None

# crash thread stack scan
stack_start, stack_size = threads[tid]['stack']
print(f"Crash thread stack 0x{stack_start:X} size 0x{stack_size:X}")
# CONTEXT for x64: Rip at offset 0xF8, Rsp at 0x98
ctx_rva, ctx_len = threads[tid]['ctx']
if ctx_len:
    ctx = data[ctx_rva:ctx_rva+ctx_len]
    rip = struct.unpack_from('<Q', ctx, 0xF8)[0]
    rsp = struct.unpack_from('<Q', ctx, 0x98)[0]
    print(f"RIP 0x{rip:X} -> {mod_for(rip)}   RSP 0x{rsp:X}")

# Walk stack: find values that look like return addresses into modules
buf = read_mem(stack_start, stack_size)
if buf:
    hits = []
    for off in range(0, len(buf)-8, 8):
        v = struct.unpack_from('<Q', buf, off)[0]
        m, o = mod_for(v)
        if m:
            hits.append((stack_start+off, v, m, o))
    print(f"Stack qwords pointing into modules: {len(hits)}")
    seen = set()
    for a, v, m, o in hits:
        key = (m, o >> 4)
        if key in seen:
            continue
        seen.add(key)
        print(f"  0x{a:X}: {m}+0x{o:X}")
else:
    print("No memory for crash stack in dump")
