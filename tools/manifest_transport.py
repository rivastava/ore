#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Snapshot the project using the same lossless data channel as ore_pkg, then
# re-read and verify the actual first result. No host path sorting or digest policy.
import os,shutil,subprocess,sys,tempfile
from pkg_transport import snapshot
def main(args):
    owner,mode,root,fp,sdk,assembler,linker,*manifest=args
    with tempfile.TemporaryDirectory(prefix="ore-manifest-") as tmp:
        rt,td=map(os.path.realpath,(root,tmp))
        if os.path.commonpath([rt,td])==rt:raise OSError("project contains scratch directory")
        snap=os.path.join(tmp,"snapshot");output=os.path.join(tmp,"manifest")
        def take():
            with open(snap,"wb") as fh:snapshot(fh,[root])
        def call(op,extra,**kw):
            subprocess.run([owner,op,snap,root,fp,sdk,assembler,linker,*extra],check=True,**kw)
        take()
        if mode=="emit":
            with open(output,"wb") as fh:call("emit",[],stdout=fh)
            take();call("check",[output])
            with open(output,"rb") as fh:shutil.copyfileobj(fh,sys.stdout.buffer)
        elif mode=="check":
            call("check",manifest);take();call("check",manifest)
            print("manifest: OK",root)
        else:return 2
    return 0
if __name__=="__main__":
    try:sys.exit(main(sys.argv[1:]))
    except subprocess.CalledProcessError as exc:sys.exit(exc.returncode or 1)
    except (OSError,ValueError) as exc:print("ore_manifest:",exc,file=sys.stderr);sys.exit(1)
