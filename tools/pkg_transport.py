# SPDX-License-Identifier: Apache-2.0
"""Snapshot/commit transport only; no package identity, include or verify policy."""
import os
import stat
import subprocess
import sys
import tempfile

def field(f, data):
    f.write(str(len(data)).encode("ascii") + b":" + data)

def record(f, tag, name, data):
    f.write(tag); field(f, name); field(f, data); f.write(b"\n")

def read_at(dfd, name):
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
    fd = os.open(name, flags, dir_fd=dfd)
    with os.fdopen(fd, "rb") as src:
        a = os.fstat(fd)
        if not stat.S_ISREG(a.st_mode): raise OSError("package entry changed type")
        data = src.read()
        b = os.fstat(fd)
        if (a.st_dev, a.st_ino, a.st_size, a.st_mtime_ns, a.st_ctime_ns) != (
                b.st_dev, b.st_ino, b.st_size, b.st_mtime_ns, b.st_ctime_ns) or len(data) != a.st_size:
            raise OSError("package file changed during read")
        return data

def fail_walk(exc):
    raise exc

def snapshot(f, roots):
    f.write(b"OREPKG1\n")
    for root in roots:
        root_key = os.fsencode(root)
        root_key.decode("utf-8")
        record(f, b"R", root_key, b"")
        # Open root without following a symlink. fwalk uses descriptor-relative
        # traversal, rejects failed reads and never follows a symlink in a file slot.
        rd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            for base, dirs, files, dfd in os.fwalk(".", topdown=True,
                    onerror=fail_walk, follow_symlinks=False, dir_fd=rd):
                for name in dirs + files:
                    rel = os.fsencode(os.path.relpath(os.path.join(base, name), "."))
                    rel.decode("utf-8")
                    st = os.stat(name, dir_fd=dfd, follow_symlinks=False)
                    if stat.S_ISDIR(st.st_mode): continue
                    if not stat.S_ISREG(st.st_mode):
                        record(f, b"X", rel, b""); continue
                    data = read_at(dfd, name)
                    # Both encodings round-trip; classification of source, package
                    # records, files and includes is left to the ORE owner.
                    try: data.decode("utf-8"); text_ok = b"\0" not in data
                    except UnicodeError: text_ok = False
                    record(f, b"T" if text_ok else b"B", rel,
                           data if text_ok else data.hex().encode("ascii"))
        finally:
            os.close(rd)
    record(f, b"Z", b"", b"")

def app(argv):
    # External owner is an executable resolved by the shell materializer;
    # its exit code and stdout are authoritative. No fallback or hashing here.
    if len(argv)<4:
        print("usage: ore_pkg.sh (id|record|verify|graph) <root>...",file=sys.stderr)
        return 2
    owner, cmd, roots = argv[1], argv[2], argv[3:]
    with tempfile.TemporaryDirectory(prefix="ore-pkg-") as tmp:
        # Do not let our own capsule become part of an input directory.
        scratch=os.path.realpath(tmp)
        for r in roots:
            rp=os.path.realpath(r)
            if os.path.commonpath([scratch,rp])==rp:
                raise OSError("package includes its own snapshot scratch; choose TMPDIR outside the root")
        path=os.path.join(tmp,"snapshot")
        with open(path,"wb") as f: snapshot(f,roots)
        args=[owner,cmd,path,*roots]
        if cmd!="record":
            return subprocess.run(args).returncode
        # No marker is installed when the owner rejects the request.
        output=subprocess.run(args,stdout=subprocess.PIPE)
        if output.returncode!=0:return output.returncode
        # Use one revision-consistent descriptor for record creation.
        root=roots[0]; rd=os.open(root,os.O_DIRECTORY|os.O_RDONLY|os.O_NOFOLLOW)
        try:
            # Compare before publishing so obvious changes during evaluation do
            # not generate a stale successful receipt. Stored bytes are ORE's.
            second=os.path.join(tmp,"after")
            with open(second,"wb") as f:snapshot(f,roots)
            # Directory order is explicitly non-semantic; ask the ORE owner for
            # the second record too. Do not implement a second identity here.
            check=subprocess.run([owner,cmd,second,*roots],stdout=subprocess.PIPE)
            if check.returncode:return check.returncode
            if check.stdout!=output.stdout:
                print("ore_pkg: package changed during capture; no record written",file=sys.stderr);return 2
            a=os.fstat(rd); b=os.stat(root,follow_symlinks=False)
            if (a.st_dev,a.st_ino)!=(b.st_dev,b.st_ino):raise OSError("package root changed")
            # Atomic replacement writes within the held root; never truncate
            # an existing marker or follow a symlink or hardlink on write.
            import secrets
            name=".orepkg-write-"+secrets.token_hex(12)
            fd=os.open(name,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600,dir_fd=rd)
            try:
                with os.fdopen(fd,"wb") as f:
                    f.write(output.stdout);f.flush();os.fsync(f.fileno())
                os.replace(name,".orepkg_id",src_dir_fd=rd,dst_dir_fd=rd)
            finally:
                try:os.unlink(name,dir_fd=rd)
                except FileNotFoundError:pass
        finally:os.close(rd)
        sys.stdout.buffer.write(output.stdout);return 0
if __name__=="__main__":
    try:sys.exit(app(sys.argv))
    except (OSError, UnicodeError, ValueError) as e:
        print("ore_pkg: snapshot/record transport: "+str(e),file=sys.stderr);sys.exit(2)
