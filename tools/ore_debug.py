#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Only executes the producer and native compiler source-span mapper. Do not change cwd:
# included paths in a span are relative to the compiler invocation.
import os, subprocess, sys, tempfile
from pathlib import Path
tools=Path(__file__).resolve().parent
def main(args):
    if len(args)<2:return 2
    mode=args[0]
    if mode=="at" and len(args)==3:paths=args[1:2];names=args[2:]
    elif (mode=="funcs" and len(args)==2) or mode=="roundtrip":paths=args[1:];names=[]
    else:return 2
    build=subprocess.run([str(tools/"make_dev_owner.sh"),"debug"],stdout=subprocess.PIPE,check=True)
    owner=os.fsdecode(build.stdout.rstrip(b"\n"))
    rc=0
    for path in paths:
        with tempfile.NamedTemporaryFile() as f:
            # CPU and memory policy remains the external supervisor's. The
            # semantic result comes solely from the two ORE executables.
            run=subprocess.run([str(tools.parent/"seed/obecir"),"--backend","reg","--noopt","--dump-spans",path],stdout=f)
            if run.returncode:return run.returncode
            f.flush()
            run=subprocess.run([owner,mode,f.name,*names])
            if run.returncode:rc=run.returncode
    if mode=="roundtrip" and not rc:print("debug: roundtrip OK ("+" ".join(paths)+"); compiler source spans only, not linked addresses")
    return rc
if __name__=="__main__":
    try:sys.exit(main(sys.argv[1:]))
    except (OSError,subprocess.CalledProcessError) as e:print("ore_debug:",e,file=sys.stderr);sys.exit(2)
