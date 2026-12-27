#!/bin/bash
# Usage: sudo ./measure.sh   (start an app first). Prints clock, transfer time and frame rate.
T=/sys/kernel/tracing
vcgencmd measure_clock core
for e in spi_message_start spi_message_done; do echo 1 > $T/events/spi/$e/enable; done
echo > $T/trace; sleep 5; DATA=$(cat $T/trace)
for e in spi_message_start spi_message_done; do echo 0 > $T/events/spi/$e/enable; done
echo "$DATA" | python3 -I -c '
import re,sys,statistics as st
start={}; big=[]
for l in sys.stdin:
    m=re.search(r"\s(\d+\.\d+): spi_message_(start|done): spi0\.0 (\S+)(.*)",l)
    if not m: continue
    t,i=float(m[1]),m[3]
    if m[2]=="start": start[i]=t
    else:
        n=re.search(r"len=(\d+)/",m[4]); s=start.pop(i,None)
        if n and s and int(n[1])>1000: big.append((s,t))
if len(big)<2: sys.exit("no frames seen")
print("transfer ms %.2f" % st.median((b-a)*1000 for a,b in big))
print("frames per second %.1f" % ((len(big)-1)/(big[-1][0]-big[0][0])))
'
cubectl status | python3 -I -c 'import json,sys; s=json.load(sys.stdin); print("spi_errors", s["display"]["spi_errors"])'
