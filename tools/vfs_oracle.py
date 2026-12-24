# SPDX-License-Identifier: Apache-2.0
"""Execute the actual native hosted VFS decisions with deterministic ordinary storage facts.
Usage: python3 tools/vfs_oracle.py /path/to/ore-reference
Adapts the historical reference interpreter for explicit stub context; not a Darwin receipt.
"""
from pathlib import Path
import re,sys,tempfile,subprocess
def main():
    ore=Path(__file__).resolve().parents[1]
    src=(ore/'stdlib/vfs_host_policy.ore').read_text()
    names=re.findall(r'^fn ([a-z0-9_]+)\(',src,re.M)
    leaves=re.findall(r'^extern fn ([a-z0-9_]+)\(',src,re.M)
    src=re.sub(r'^extern fn .*;\n','',src,flags=re.M)
    # Context injection only. Each original function body and arithmetic
    # decision stays unchanged; the leaves below supply ordinary results.
    for n in names+leaves:
        src=re.sub(r'\b'+n+r'\(\s*\)',n+'(ctx)',src)
        src=re.sub(r'\b'+n+r'\((?!ctx\b)',n+'(ctx,',src)
        src=src.replace('fn '+n+'(ctx)','fn '+n+'(ctx:ptr<Fact>)')
        src=src.replace('fn '+n+'(ctx,','fn '+n+'(ctx:ptr<Fact>,')
    fixture='''
struct Fact { calls:int, flag:int, response:int, pos:int, end:int, fail:int, }
fn vh_open_fact(ctx:ptr<Fact>,p:str,f:int)->int {ctx.calls=ctx.calls+1;ctx.flag=f;return ctx.response;}
fn vh_create_fact(ctx:ptr<Fact>,p:str,m:int)->int {ctx.calls=ctx.calls+1;ctx.flag=m;return ctx.response;}
fn vh_lseek_fact(ctx:ptr<Fact>,h:int,o:int,w:int)->int{
    ctx.calls=ctx.calls+1;
    if(w==1){return ctx.pos;}
    if(w==2){ctx.pos=ctx.end;if(ctx.fail==1){return -1;}return ctx.end;}
    if(ctx.fail==2 && o==3){return -1;}
    ctx.pos=o;return o;
}
fn vh_read_fact(ctx:ptr<Fact>,h:int,b:Slice<u8>,o:int,n:int)->int{ctx.calls=ctx.calls+1;ctx.flag=n;return ctx.response;}
fn vh_write_fact(ctx:ptr<Fact>,h:int,b:Slice<u8>,o:int,n:int)->int{ctx.calls=ctx.calls+1;ctx.flag=n;return ctx.response;}
fn vh_close_fact(ctx:ptr<Fact>,h:int)->int{ctx.calls=ctx.calls+1;return ctx.response;}
fn vh_sync_fact(ctx:ptr<Fact>,h:int)->int{ctx.calls=ctx.calls+1;return ctx.response;}
fn vh_trunc_fact(ctx:ptr<Fact>,h:int,n:int)->int{ctx.calls=ctx.calls+1;return ctx.response;}
fn main()->int {
    var c=Fact(0,0,19,4,12,0);
    if(arch_svc_auth_root(c,2)!=2 || arch_svc_auth_root(c,7)!=-1){return 1;}
    if(vfs_open_raw(c,"ordinary",7)!=-5 || vfs_open_write_raw(c,"ordinary",7)!=-5 || vfs_create_raw(c,"ordinary",7)!=-5 || c.calls!=0){return 2;}
    if(vfs_open_raw(c,"ordinary",2)!=19 || c.flag!=0 || vfs_open_write_raw(c,"ordinary",2)!=19 || c.flag!=1){return 3;}
    if(vfs_create_raw(c,"ordinary",2)!=19 || c.flag!=438){return 4;}
    c.response=-3;
    if(vfs_open_raw(c,"ordinary",2)!=-2){return 5;}
    c.response=-14;
    if(vfs_open_raw(c,"ordinary",2)!=-5){return 6;}
    c.response=-2;
    if(vfs_open_write_raw(c,"ordinary",2)!=-5){return 7;}
    c.response=-123;
    if(vfs_create_raw(c,"ordinary",2)!=-1){return 8;}
    if(vfs_seek_raw(c,1,1,2)!=-1 || c.pos!=4){return 9;}
    if(vfs_seek_raw(c,1,3,1)!=7 || c.pos!=7){return 10;}
    if(vfs_seek_raw(c,1,0x7fffffffffffffff,1)!=-1 || c.pos!=7){return 11;}
    c.fail=1;
    if(vfs_seek_raw(c,1,0,0)!=-1 || c.pos!=7){return 12;}
    c.fail=2;
    if(vfs_seek_raw(c,1,3,0)!=-1 || c.pos!=7){return 13;}
    c.fail=0;
    var count=c.calls;
    if(vh_range(c,5000,4999,2)!=0 || vh_range(c,5000,4998,2)!=1 || vfs_truncate_raw(c,1,-1)!=-1 || c.calls!=count){return 14;}
    if(vh_quantum(c,5000)!=4096 || vh_count(c,4097,4096)!=-1 || vh_count(c,7,4096)!=7){return 15;}
    c.response=0;
    if(vfs_close_raw(c,1)!=0 || vfs_sync_raw(c,1)!=0 || vfs_truncate_raw(c,1,12)!=0){return 16;}
    c.response=-1;if(vfs_sync_raw(c,1)!=-1){return 17;}
    var a=new Arr(5000);var bytes=slice_from_ptr(ptr<u8>(a),5000);
    count=c.calls;
    if(vfs_write_off_raw(c,1,bytes,4999,2)!=-1 || vfs_read_off_raw(c,1,bytes,5000,1)!=-1 || c.calls!=count){return 18;}
    if(vfs_write_raw(c,1,bytes,0)!=0 || c.calls!=count){return 19;}
    c.response=4096;
    if(vfs_write_raw(c,1,bytes,5000)!=4096 || c.flag!=4096){return 20;}
    c.response=7;if(vfs_read_off_raw(c,1,bytes,2,10)!=7 || c.flag!=10){return 21;}
    c.response=11;if(vfs_read_off_raw(c,1,bytes,2,10)!=-1){return 22;}
    print("ORE-VFS-POLICY-PORTABLE-OK");return 0;
}
'''
    with tempfile.NamedTemporaryFile(suffix='.ore',mode='w') as f:
        f.write(src+fixture);f.flush();r=subprocess.run([sys.argv[1],f.name,'--interp'],capture_output=True,text=True)
    print(r.stdout,end='');print(r.stderr,end='',file=sys.stderr)
    if r.returncode or r.stdout.strip()!="ORE-VFS-POLICY-PORTABLE-OK":return 1
    return 0
if __name__=='__main__':sys.exit(main())
