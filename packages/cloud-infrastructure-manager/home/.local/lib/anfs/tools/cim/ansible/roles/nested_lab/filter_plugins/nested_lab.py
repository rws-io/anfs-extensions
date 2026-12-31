# The nested_lab role's filter. Plain Python, no Ansible import, so cim's tests run it on its own.
#
#   nested_lab_mount(path)
#       the path's mount unit, as systemd names it: /mnt/nas/snap-1 -> mnt-nas-snap\x2d1.mount


def nested_lab_mount(path):
    def ok(i, b):
        c = chr(b)
        return c.isascii() and (c.isalnum() or c in ":_" or (c == "." and i > 0))

    parts = "/".join(p for p in path.split("/") if p)
    return "".join("-" if b == 47 else chr(b) if ok(i, b) else "\\x%02x" % b
                   for i, b in enumerate(parts.encode())) + ".mount"


class FilterModule:
    def filters(self):
        return {"nested_lab_mount": nested_lab_mount}
