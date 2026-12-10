#!/usr/bin/env python3
"""Draw what the terminal's /x printed: the tap at 1 ns.

    python3 tools/x_wave.py [ns per line] < saved_output.txt

Reads the 16 lines of "32 hex digits of U2, 32 hex digits of U1" from standard
input (anything else is skipped, so a whole terminal log will do) and prints
the run lengths of the receiver that carries the CAN signal (D dominant,
r recessive, in ns) and a picture, one character per ns ('_' dominant,
'#' recessive), 125 ns per line unless told otherwise: one 8 Mbit/s bit.
Where the other receiver asserts (undershoot) a line of 'v' follows.
"""
import sys, re
rows=[l.split() for l in sys.stdin.read().split('\n') if re.fullmatch(r'\s*[0-9a-f]{32} [0-9a-f]{32}\s*', l)]
u2=''.join(r[0] for r in rows); u1=''.join(r[1] for r in rows)
def bits(h): return ''.join(format(int(c,16),'04b') for c in h)
b2=bits(u2); b1=bits(u1)
print("%d ns recorded"%len(b2))
# which receiver carries CAN: the one that is low more
main,other=(b2,b1) if b2.count('0')>=b1.count('0') else (b1,b2)
# runs of the main receiver: level and length in ns
runs=[]; cur=main[0]; n=0
for c in main:
    if c==cur: n+=1
    else: runs.append((cur,n)); cur=c; n=1
runs.append((cur,n))
print("runs (D dominant / r recessive, ns):"); print(' '.join(('D' if l=='0' else 'r')+str(n) for l,n in runs))
W=int(sys.argv[1]) if len(sys.argv)>1 else 125
for i in range(0,len(main),W):
    seg=main[i:i+W]; so=other[i:i+W]
    print("%5d  %s"%(i,''.join('_' if c=='0' else '#' for c in seg)))
    if '0' in so: print("  oth  %s"%(''.join('v' if c=='0' else ' ' for c in so)))
