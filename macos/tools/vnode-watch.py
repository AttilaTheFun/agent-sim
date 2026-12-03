import os, select, errno, sys
def t(label, flags, fflags, evflags=select.KQ_EV_ADD|select.KQ_EV_CLEAR):
    fd = os.open("/private/var/db/kqfile", flags)
    kq = select.kqueue()
    try:
        r = kq.control([select.kevent(fd, select.KQ_FILTER_VNODE, evflags, fflags)], 0, 0)
        print(label, "added", r)
    except OSError as e:
        print(label, "errno", e.errno, e.strerror)
    kq.close(); os.close(fd)
open("/private/var/db/kqfile", "w").close()
t("rdonly attrib", os.O_RDONLY, 8)
t("evtonly attrib", 0x8000, 8)
t("evtonly write|delete", 0x8000, 3)
t("rdonly all", os.O_RDONLY, 0x7f)
t("evtonly attrib dispatch", 0x8000, 8, 0x1|0x4|0x20|0x80)
