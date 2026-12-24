# SPDX-License-Identifier: Apache-2.0
"""Portable compiler-driver transport tests; substitutes Darwin tools, NOT native closure."""
from pathlib import Path
from tempfile import TemporaryDirectory
from subprocess import run,Popen,PIPE
from hashlib import sha256
import os,time,shutil,sys
ROOT=Path(__file__).resolve().parent
def put(p,s):
    p.write_text(s);p.chmod(0o755)
def digest(p):return sha256(p.read_bytes()).hexdigest()
def main():
    with TemporaryDirectory(prefix="ore driver spaces ") as td:
        t=Path(td);root=t/'checkout';cwd=t/'caller';sdk=t/'sdk';scratch=t/'tmp spaces'
        for p in (root/'tools',root/'seed',root/'stdlib',cwd,sdk,scratch,t/'bin'):p.mkdir(parents=True)
        tools=root/'tools';seed=root/'seed';driver=tools/'ore.sh';shutil.copy(ROOT/'ore.sh',driver);driver.chmod(0o755)
        put(t/'bin'/'xcrun','#!/bin/sh\necho "$FIXSDK"\n')
        put(t/'bin'/'as','#!/bin/sh\n[ "$1" = -arch ] && [ "$3" = -o ] && [ -f "$5" ] && case "$5" in *free_raw_host.s|*vfs_host.s|*clock_host.s|*dev_stdout_host.s) exit 1;; *) cp "$5" "$4";; esac\n')
        for n in ['free_raw','vfs','clock']:(tools/(n+'_host.s')).write_text(n)
        put(tools/'seed_fingerprint.sh',"#!/bin/sh\nprintf stable\\\\n\n")
        put(tools/'obj_ore.sh','#!/bin/sh\ncp "$1" "$2"\n')
        put(tools/'make_host_heap.sh','#!/bin/sh\nprintf free_raw > "$1"\n')
        put(tools/'make_host_vfs.sh','#!/bin/sh\nprintf vfs > "$1"\n')
        put(tools/'ore_link.sh','''#!/bin/sh
[ "$1" = -e ] && [ "$3" = -o ] || exit 33
dst=$4;shift 4
for name in free_raw vfs clock;do
  [ "$1" = -s ] && [ "$(cat "$2")" = "$name" ] || exit 34
  shift 2
done
[ "$#" = 1 ] && [ -s "$1" ] || exit 35
printf '#!/bin/sh\\nexit 0\\n' > "$dst"; chmod +x "$dst"
''')
        env=dict(os.environ,PATH=str(t/'bin')+':'+os.environ['PATH'],TMPDIR=str(scratch),FIXSDK=str(sdk))
        compiler=seed/'obecir'
        put(compiler,'''#!/bin/sh
for x do input=$x;done
if grep -q INVALID "$input";then echo partial;exit 1;fi
printf 'compiled\\n'
''')
        (seed/'.srcfp').write_text('source=stable\nseed='+digest(compiler)+'\n')
        f=cwd/'hello.ore';f.write_text('OK\n');out=cwd/'new.s'
        def invoke(args):return run([str(driver),*args],cwd=cwd,env=env,capture_output=True)
        r=invoke(['hello.ore','new.s']);assert r.returncode==0,r.stderr
        assert out.read_text()=='compiled\n' and not (root/'new.s').exists()
        f.write_text('INVALID');assert invoke(['hello.ore','new.s']).returncode and out.read_text()=='compiled\n'
        f.write_text('OK');(cwd/'dir').mkdir()
        for args in [['hello.ore','new.s','extra'],['--run','hello.ore','stray'],['--exe','hello.ore','dir']]:
            assert invoke(args).returncode,args
        assert invoke(['--exe','hello.ore','test bin']).returncode==0
        assert (cwd/'test bin').is_file() and not list(scratch.iterdir())
        # Two concurrent outer rebuilds, including the window before PID publication.
        (seed/'.srcfp').write_text('old');(seed/'.rebuild.lock').mkdir()
        assert invoke(['hello.ore','new.s']).returncode
        (seed/'.rebuild.lock').rmdir()
        for n in ('orelink','oreasm','oreasm.receipt','SHA256SUMS'):(seed/n).write_text('anchor')
        (root/'stdlib'/'obec-ir.ore').write_text('source')
        (tools/'ore_limit.py').write_text('import os,time\nfrom pathlib import Path\nPath(os.environ["READY"]).touch()\nwhile not Path(os.environ["GO"]).exists():time.sleep(.02)\nprint("seed")')
        env.update(READY=str(t/'ready'),GO=str(t/'go'))
        with Popen([str(driver),'hello.ore','new.s'],cwd=cwd,env=env,stdout=PIPE,stderr=PIPE) as first:
            try:
                for _ in range(500):
                    if (t/'ready').exists() or first.poll() is not None:break
                    time.sleep(.01)
                assert (t/'ready').exists(),first.poll()
                lock=seed/'.rebuild.lock.owner';holder=lock.read_bytes()
                assert invoke(['hello.ore','new.s']).returncode and lock.read_bytes()==holder
                # Underlying source identity drifts while snapshot is in use: no install.
                put(tools/'seed_fingerprint.sh','#!/bin/sh\necho edited\n')
            finally:(t/'go').touch()
            _,err=first.communicate(timeout=10);assert first.returncode!=0 and b'inputs changed' in err,err
            assert not lock.exists() and (seed/'.srcfp').read_text()=='old'
    print('PASS caller paths, unchanged failed output, arity, spaced shim args, rebuild ownership, edited input refused')
if __name__=='__main__':main()
