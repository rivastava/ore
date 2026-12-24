#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Compatibility entry point: no host-language documentation parser.
import os, subprocess, sys
from pathlib import Path

if __name__ == "__main__":
    if len(sys.argv)<3 or sys.argv[1] not in ("index","check"):
        print("usage: ore_doc.py (index|check) <file.ore>...",file=sys.stderr)
        sys.exit(2)
    maker=Path(__file__).resolve().parent/"make_dev_owner.sh"
    out=subprocess.run([str(maker),"doc"],stdout=subprocess.PIPE,check=True)
    owner=os.fsdecode(out.stdout.rstrip(b"\n"))
    os.execv(owner,[owner,*sys.argv[1:]])
