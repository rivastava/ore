# SPDX-License-Identifier: Apache-2.0
"""Run the exact scalar clock conversion arithmetic on a historical Linux ORE reference.
Usage: python3 tools/clock_oracle.py /path/to/reference-ore
Does not test Darwin ABI or enum representation in the native driver.
"""
from pathlib import Path
import tempfile,subprocess,sys
def section(src,n):
    start=src.index('fn '+n+'(');p=src.index('{',start);level=1
    for i in range(p+1,len(src)):
        if src[i]=='{':level+=1
        elif src[i]=='}':level-=1
        if level==0:return src[start:i+1]
    raise ValueError(n)
def main():
    src=(Path(__file__).resolve().parents[1]/'stdlib/clock.ore').read_text()
    pair='\n'.join(section(src,n) for n in ['clock_convert','clock_ns_to_ticks'])
    pair=pair.replace('-> ClockResult','-> int').replace('clock_err(Unavailable)','-2').replace('clock_err(BadBudget)','-3').replace('clock_err(Overflow)','-1')
    code='fn clock_ok(v:int)->int{return v;}\n'+pair+'''
fn main()->int{
var q=9223372036854775807/5;var low=q*3+1;var high=q*3+2;
print(clock_convert(low,5,3));print(clock_convert(high,5,3));print(clock_ns_to_ticks(low,3,5));print(clock_ns_to_ticks(high,3,5));return 0;
}'''
    with tempfile.NamedTemporaryFile(suffix='.ore',mode='w') as f:
        f.write(code);f.flush();r=subprocess.run([sys.argv[1],f.name,'--interp'],capture_output=True,text=True)
    print(r.stdout,end='');print(r.stderr,end='',file=sys.stderr)
    if r.returncode!=0 or r.stdout.split()!=['9223372036854775806','-1','9223372036854775806','-1']:return 1
    return 0
if __name__=='__main__':sys.exit(main())
