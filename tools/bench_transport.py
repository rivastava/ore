#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Observe bytes, compiler-declared files, argv, elapsed wall time, and child status.
ORE's metrics owner separately validates observations and computes ledger rows."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

def fingerprint(data):
    return hashlib.sha256(data).hexdigest()

def filehash(p):
    h=hashlib.sha256()
    with Path(p).open('rb') as f:
        for b in iter(lambda:f.read(262144), b''):h.update(b)
    return h.hexdigest()

def bundle(items):
    return fingerprint(json.dumps(items,ensure_ascii=True,separators=(',',':')).encode())

def observe(mode, runner, src):
    source=Path(src).resolve(strict=True)
    if mode=='native':
        # The compiler owns include discovery. An old seed without this mode fails closed.
        data=subprocess.check_output(['./tools/ore.sh','--build-inputs',str(source)])
        lines=data.split(b'\n')
        if len(lines)<4 or lines[0]!=b'ORE-INPUTS-1' or lines[-2:]!=[b'ORE-INPUTS-END',b'']:
            raise ValueError('missing compiler input receipt')
        if not all(lines[1:-2]):raise ValueError('empty input receipt entry')
        paths={Path(os.fsdecode(x)).resolve(strict=True) for x in lines[1:-2]}
        if source not in paths:raise ValueError('compiler omitted root workload')
        flags=['tools/ore.sh','--exe','<source>','<product>']
        # Record actual selected host tools as well as in-repository inputs.
        host=[]
        for n in ('as','ld'):
            p=Path(os.fsdecode(subprocess.check_output(['xcrun','--find',n]).rstrip(b'\n'))).resolve(strict=True)
            host.append([str(p),filehash(p)])
        host.append(['sdk',os.fsdecode(subprocess.check_output(['xcrun','--show-sdk-path']).rstrip(b'\n')),os.fsdecode(subprocess.check_output(['xcrun','--show-sdk-version']).rstrip(b'\n'))])
        seed=subprocess.check_output(['sh','tools/seed_fingerprint.sh']).decode('ascii').strip()
        if len(seed)!=64 or any(c not in '0123456789abcdef' for c in seed):raise ValueError('invalid seed source digest')
        toolchain=bundle([seed,filehash('seed/obecir'),host])
    elif mode=='custom':
        # This is not an ORE workload or a transitive dependency claim.
        paths={source};flags=['/bin/sh','-c',runner]
        toolchain=bundle(['custom-shell-only',filehash('/bin/sh')])
    else:raise ValueError('mode')
    labels=sorted((os.path.relpath(p,Path.cwd()),filehash(p)) for p in paths)
    protocol=bundle(['ore-bench-v2','separate-build-run;monotonic-ms;stdout-discarded',mode,flags,filehash(__file__),filehash('tools/ore_bench.sh'),[os.environ.get(k,'') for k in ('SDKROOT','DEVELOPER_DIR','MACOSX_DEPLOYMENT_TARGET','ARCHFLAGS','PATH')]])
    print(filehash(source),bundle(labels),protocol,toolchain,sep='\n')

def measure(runs,argv):
    for _ in range(int(runs)):
        t=time.monotonic_ns()
        subprocess.run(argv,stdout=subprocess.DEVNULL,check=True)
        print((time.monotonic_ns()-t)//1000000)

if __name__=='__main__':
    try:
        if sys.argv[1]=='observe':observe(*sys.argv[2:])
        elif sys.argv[1]=='measure':measure(sys.argv[2],sys.argv[3:])
        else:sys.exit(2)
    except (OSError,ValueError,subprocess.SubprocessError) as e:
        print('ore_bench:',e,file=sys.stderr);sys.exit(1)
