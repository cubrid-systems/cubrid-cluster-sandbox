#!/usr/bin/env python3
"""Read CUBRID data pages straight from a volume file, for the torn-write arms.

A page is 16 KiB. It opens with FILEIO_PAGE_RESERVED and ends with
FILEIO_PAGE_WATERMARK, a second copy of the header's LSA (file_io.h:165-192).
The engine calls a page sane when the two LSAs are equal, and that is the only
check the DWB makes before it decides whether to restore a page
(file_io.h:231-236, double_write_buffer.cpp:3149).

  pageinfo.py page <volume> <pageid>...       header, watermark, type, sane
  pageinfo.py diff <before> <after>           pages that differ, in file order
  pageinfo.py dwb <dwb-volume> <volid> <pageid>   that page's copies in the DWB
  pageinfo.py same <file-a> <pageid-a> <file-b> <slot-b>
                                              which 4 KiB quarters of two pages differ
  pageinfo.py tear <volume> <dwb-volume> <quarters|none> <outdir>
                                              tear one heap page by hand (below)
  pageinfo.py cmp <volume> <pageid> <outdir>  that page now, quarter by quarter
                                              against the two versions tear saved

tear: after a power loss that came just after the DWB was fsynced and before any
home write, the DWB holds the new version of every page in the block and the
volume still holds the old one. A home write writes the same bytes the DWB got:
a slot's page lies in its block's write buffer (double_write_buffer.cpp:1084),
and the home write passes that page (2086). So copying some quarters of the
DWB's copy onto the volume is the state a power loss in the middle of that home
write leaves.
The page is a heap page whose DWB copy is newer than the volume's and differs
from it in quarters 2 and 3, so that a tear keeping only the ends loses rows; of
those, the newest. Its old and new versions are saved to <outdir> first.
"""
import struct
import sys

PAGE = 16384
TYPES = ["unknown", "ftab", "heap", "volheader", "volbitmap", "qresult", "ehash",
         "overflow", "area", "catalog", "btree", "log", "dropped_files", "vacuum_data"]


def lsa(raw):
    """LOG_LSA is {int64 pageid:48; int64 offset:16} (log_lsa.hpp:35-38)."""
    v = struct.unpack("<q", raw)[0]
    pageid = v & ((1 << 48) - 1)
    if pageid >= 1 << 47:
        pageid -= 1 << 48
    return "(%d,%d)" % (pageid, v >> 48)


def describe(buf):
    pageid, volid, ptype, pflag = struct.unpack("<ihBB", buf[8:16])
    head, mark = lsa(buf[0:8]), lsa(buf[PAGE - 8:PAGE])
    kind = TYPES[ptype] if ptype < len(TYPES) else str(ptype)
    return "vpid=(%d,%d) type=%s head=%s mark=%s %s" % (
        volid, pageid, kind, head, mark, "sane" if buf[0:8] == buf[PAGE - 8:PAGE] else "TORN")


def read(path, n):
    with open(path, "rb") as f:
        f.seek(n * PAGE)
        return f.read(PAGE)


def lsa_key(buf):
    v = struct.unpack("<q", buf[0:8])[0]
    pageid = v & ((1 << 48) - 1)
    if pageid >= 1 << 47:
        pageid -= 1 << 48
    return (pageid, v >> 48)


def quarters(a, b):
    q = PAGE // 4
    return [a[i * q:(i + 1) * q] != b[i * q:(i + 1) * q] for i in range(4)]


def tear(volume, dwb, which, outdir):
    data = open(dwb, "rb").read()
    newest = {}
    for slot in range(len(data) // PAGE):
        buf = data[slot * PAGE:(slot + 1) * PAGE]
        pageid, volid, ptype = struct.unpack("<ihB", buf[8:15])
        if volid != 0 or ptype != 2 or buf[0:8] != buf[PAGE - 8:PAGE]:
            continue
        if pageid not in newest or lsa_key(buf) > lsa_key(newest[pageid][1]):
            newest[pageid] = (slot, buf)
    best = None
    for pageid, (slot, buf) in newest.items():
        old = read(volume, pageid)
        if lsa_key(buf) <= lsa_key(old):
            continue
        diff = quarters(old, buf)
        if diff[1] and diff[2] and (best is None or lsa_key(buf) > lsa_key(best[2])):
            best = (pageid, slot, buf, old, diff)
    if best is None:
        print("no heap page in the DWB is newer than the volume in quarters 2 and 3")
        sys.exit(3)
    pageid, slot, new, old, diff = best
    open("%s/torn-page" % outdir, "w").write("%d\n" % pageid)
    open("%s/torn-old.page" % outdir, "wb").write(old)
    open("%s/torn-new.page" % outdir, "wb").write(new)
    print("page %d (DWB slot %d), quarters that differ: %s" % (
        pageid, slot, ",".join(str(i + 1) for i in range(4) if diff[i])))
    print("  on the volume: %s" % describe(old))
    print("  in the DWB:    %s" % describe(new))
    if which != "none":
        q = PAGE // 4
        with open(volume, "r+b") as f:
            for i in (int(x) for x in which.split(",")):
                f.seek(pageid * PAGE + (i - 1) * q)
                f.write(new[(i - 1) * q:i * q])
        print("  torn, quarters %s new: %s" % (which, describe(read(volume, pageid))))


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "page":
        for n in argv[3:]:
            print("page %s: %s" % (n, describe(read(argv[2], int(n)))))
    elif cmd == "diff":
        a, b = open(argv[2], "rb").read(), open(argv[3], "rb").read()
        for n in range(min(len(a), len(b)) // PAGE):
            pa, pb = a[n * PAGE:(n + 1) * PAGE], b[n * PAGE:(n + 1) * PAGE]
            if pa != pb:
                print("page %d: %s" % (n, describe(pb)))
    elif cmd == "dwb":
        volid, pageid = int(argv[3]), int(argv[4])
        data = open(argv[2], "rb").read()
        for slot in range(len(data) // PAGE):
            buf = data[slot * PAGE:(slot + 1) * PAGE]
            if struct.unpack("<ih", buf[8:14]) == (pageid, volid):
                print("slot %d: %s" % (slot, describe(buf)))
    elif cmd == "same":
        pa = read(argv[2], int(argv[3]))
        pb = read(argv[4], int(argv[5]))
        q = PAGE // 4
        print(" ".join("q%d=%s" % (i + 1, "same" if pa[i * q:(i + 1) * q] == pb[i * q:(i + 1) * q] else "differs")
                       for i in range(4)))
    elif cmd == "tear":
        tear(argv[2], argv[3], argv[4], argv[5])
    elif cmd == "cmp":
        now = read(argv[2], int(argv[3]))
        new = open("%s/torn-new.page" % argv[4], "rb").read()
        old = open("%s/torn-old.page" % argv[4], "rb").read()
        mark = lambda d: "".join("D" if x else "S" for x in d)
        print("%s vs-new=%s vs-old=%s" % ("sane" if now[0:8] == now[PAGE - 8:PAGE] else "TORN",
                                          mark(quarters(now, new)), mark(quarters(now, old))))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
