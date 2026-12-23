#!/bin/sh
# Only cmp can pass a build. Diagnose a mismatch before release-linux.sh removes both archives.
cmp "$1" "$2" && exit 0

# The runner need not have Erlang. Read the entries in archive order without writing paths
# from the archives to disk or printing any of the files' contents.
python3 -I - "$1" "$2" >&2 <<'PY'
import difflib
import sys
import tarfile


def unpack(path):
    listing, files = [], {}
    with tarfile.open(path, 'r:gz') as archive:
        for entry in archive:
            listing.append(f'{entry.type!r} {entry.mode:04o} {entry.size} {entry.uid}:{entry.gid} '
                           f'{entry.mtime} {entry.name!r} {entry.linkname!r}')
            if entry.isfile():
                files[entry.name] = archive.extractfile(entry).read()
    return listing, files


def chunks(data):
    result = {}
    if data[:4] == b'FOR1' and data[8:12] == b'BEAM':
        pos = 12
        while pos + 8 <= len(data):
            name = data[pos:pos+4].decode('ascii', 'replace')
            size = int.from_bytes(data[pos+4:pos+8], 'big')
            pos += 8
            result[name] = data[pos:pos+size]
            pos += (size + 3) & ~3  # chunks are padded to four bytes
    return result


first, a = unpack(sys.argv[1])
second, b = unpack(sys.argv[2])
for line in difflib.unified_diff(first, second, 'first', 'second', n=0, lineterm=''):
    print(line)
for path in sorted(a.keys() & b.keys()):
    if a[path] != b[path]:
        detail = ''
        if path.endswith('.beam'):
            left, right = chunks(a[path]), chunks(b[path])
            changed = [k for k in sorted(left.keys() | right.keys()) if left.get(k) != right.get(k)]
            if changed:
                detail = f" (chunks: {', '.join(changed)})"
        print(f'contents differ: {path!r}{detail}')
if first == second and a == b:
    print('Entry listings and contents match; check tar headers, padding or gzip encoding.')
PY
exit 1
