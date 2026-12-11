# Bossa nova comping timing from GuitarSet (Xi et al., CC BY 4.0): its JAMS annotations only, no audio.
# usage: python3 scripts/soundtrack-guitarset.py DIR   (DIR holds annotation.zip of Zenodo record 3371780, unzipped)
# Prints the numbers scripts/soundtrack.swift plays the guitar by: the pinch, thumb against fingers,
# note lengths, and the timing of each eighth of the bar. See docs/research/intro-sound.md.
import json, glob, statistics as st, sys
spreads=[]; thumb_minus_fingers=[]; order_up=0; order_n=0; pos_off={i:[] for i in range(8)}; pos_thumb={i:[] for i in range(8)}; pos_fing={i:[] for i in range(8)}
dur_ratio=[]; sizes=[]; resid=[]; byplayer={}
for f in sorted(glob.glob(sys.argv[1]+"/*_BN*_comp.jams")):
    d=json.load(open(f)); bpm=[a for a in d["annotations"] if a["namespace"]=="tempo"][0]["data"][0]["value"]
    e=60.0/bpm/2
    notes=[]
    for a in d["annotations"]:
        if a["namespace"]=="note_midi":
            s=int(a["annotation_metadata"]["data_source"])
            ns=sorted(a["data"],key=lambda n:n["time"])
            for i,n in enumerate(ns):
                gap=(ns[i+1]["time"]-n["time"]) if i+1<len(ns) else None
                notes.append((n["time"],s,n["duration"],gap))
    notes.sort()
    clusters=[]
    for n in notes:
        if clusters and n[0]-clusters[-1][0][0]<0.045: clusters[-1].append(n)
        else: clusters.append([n])
    offs=[]
    rows=[]
    for c in clusters:
        t=st.median([n[0] for n in c]); g=round(t/e); off=(t-g*e)*1000
        if abs(off)>e*1000*0.4: continue
        rows.append((g%8,off,c))
        offs.append(off)
    if not offs: continue
    m=st.median(offs)   # the take's own latency against the click
    pl=f.split("/")[-1][:2]
    for p,off,c in rows:
        pos_off[p].append(off-m); byplayer.setdefault(pl,{}).setdefault(p,[]).append(off-m)
        sizes.append(len(c))
        fing=[n for n in c if n[1]>=3]; th=[n for n in c if n[1]<=2]
        g=round(st.median([n[0] for n in c])/e)
        for n in th: pos_thumb[p].append((n[0]-g*e)*1000-m)
        for n in fing: pos_fing[p].append((n[0]-g*e)*1000-m)
        if len(fing)>=2:
            ts=[n[0] for n in fing]; spreads.append((max(ts)-min(ts))*1000)
            order_n+=1
            if all(fing[i][1]<=fing[i+1][1] for i in range(len(fing)-1)): order_up+=1
            if th: thumb_minus_fingers.append((st.mean([n[0] for n in th])-st.mean(ts))*1000)
        for n in c:
            if n[3] and n[3]<4*e*2: dur_ratio.append(min(1.5,n[2]/n[3]))
def q(x,p): x=sorted(x); return x[int(len(x)*p)] if x else float("nan")
print("clusters",len(sizes),"mean size",round(st.mean(sizes),2))
print("finger pinch spread ms: median %.1f  p25 %.1f p75 %.1f p90 %.1f  n=%d"%(st.median(spreads),q(spreads,.25),q(spreads,.75),q(spreads,.9),len(spreads)))
print("fingers in low-to-high order: %.0f%%"%(100*order_up/order_n))
print("thumb minus fingers ms: median %.1f p25 %.1f p75 %.1f n=%d"%(st.median(thumb_minus_fingers),q(thumb_minus_fingers,.25),q(thumb_minus_fingers,.75),len(thumb_minus_fingers)))
print("note length / gap to next on the string: median %.2f p25 %.2f p75 %.2f"%(st.median(dur_ratio),q(dur_ratio,.25),q(dur_ratio,.75)))
print("eighth position in the bar: all (median, sd, n) | thumb median | fingers median")
for p in range(8):
    a=pos_off[p]
    print(p, "%.1f %.1f %d | %s | %s"%(st.median(a),st.pstdev(a),len(a), "%.1f (%d)"%(st.median(pos_thumb[p]),len(pos_thumb[p])) if pos_thumb[p] else "-", "%.1f (%d)"%(st.median(pos_fing[p]),len(pos_fing[p])) if pos_fing[p] else "-"))
print("per player medians by position:")
for pl in sorted(byplayer): print(pl, " ".join("%6.1f"%st.median(byplayer[pl][p]) if p in byplayer[pl] and len(byplayer[pl][p])>3 else "     -" for p in range(8)))
