import subprocess,time,sys,os,statistics as S,random
f,rounds,*bins=sys.argv[1:]
R={b:[] for b in bins}
for r in range(int(rounds)+1):
    order=bins[:]; random.Random(r).shuffle(order)
    for b in order:
        a=os.times(); t=time.perf_counter(); subprocess.run([b,f],stdout=subprocess.DEVNULL,check=True); e=time.perf_counter()-t; z=os.times()
        if r: R[b].append((e*1e3,(z.children_user-a.children_user)*1e3,(z.children_system-a.children_system)*1e3))
for b,v in R.items():
    w=[x[0] for x in v]; print(f"{b:22} median {S.median(w):7.1f}  min {min(w):7.1f}  p25 {sorted(w)[len(w)//4]:7.1f} ms   user {S.median(x[1] for x in v):5.0f} sys {S.median(x[2] for x in v):4.0f}")
