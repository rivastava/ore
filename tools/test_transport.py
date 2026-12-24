#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Filesystem and process transport. ORE selects and sorts the test plan,
# judges captured bytes/exit status, and reconciles the complete result.
import os,sys,subprocess,tempfile
from pathlib import Path
from pkg_transport import read_at

def run(owner, runner, root, select):
    rd=os.open(root,os.O_DIRECTORY|os.O_RDONLY|os.O_NOFOLLOW)
    try:
        with tempfile.TemporaryDirectory(prefix="ore-test-") as tmp:
            tmp=Path(tmp);inventory=tmp/"names";plan=tmp/"plan";ledger=tmp/"results";obs=tmp/"bytes"
            with inventory.open("wb") as out:
                with os.scandir(rd) as entries:
                    for e in entries:
                        tag=b"F" if e.is_file(follow_symlinks=False) else b"L"
                        b=os.fsencode(e.name);b.decode("utf-8")
                        if b"\n" in b or b"\r" in b:raise ValueError("newline in inventory path")
                        out.write(tag+b+b"\n")
            with plan.open("wb") as fh:subprocess.run([owner,"plan",inventory,select],stdout=fh,check=True)
            with ledger.open("wb") as receipt:
                for b in plan.read_bytes().split(b"\n")[:-1]:
                    name=os.fsdecode(b)
                    if not name or "/" in name:raise ValueError("invalid plan path")
                    source=name+".ore";expected=name+".expected"
                    obs.write_bytes(b"")
                    try:exp=read_at(rd,expected)
                    except FileNotFoundError:rc="missing"
                    else:
                        before=read_at(rd,source)
                        child=subprocess.run([runner,"--run",os.path.join(root,source)],stdout=subprocess.PIPE)
                        if read_at(rd,source)!=before or exp!=read_at(rd,expected):raise OSError("test changed: "+name)
                        rc=str(child.returncode if child.returncode>=0 else 128-child.returncode)
                        if child.returncode==0:obs.write_text(exp.hex()+"\n"+child.stdout.hex(),encoding="ascii")
                    subprocess.run([owner,"eval",name,rc,obs],stdout=receipt,check=True)
            return subprocess.run([owner,"finish",plan,ledger]).returncode
    finally:os.close(rd)
if __name__=="__main__":
    try:sys.exit(run(*sys.argv[1:]))
    except subprocess.CalledProcessError as e:sys.exit(e.returncode or 1)
    except (ValueError,OSError) as e:print("ore_test:",e,file=sys.stderr);sys.exit(2)
