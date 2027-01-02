# what the SSD can read, past the page cache, in the 56 KB pieces and with the overlap seen in the runs
import fcntl, os, random, threading, time
path="/Users/siddharthbalaji/Documents/forkd/guest/rootfs.img"; size=os.path.getsize(path); n=56*1024
total=[0]*16; end=time.monotonic()+4
def read(k):
    fd=os.open(path,os.O_RDONLY); fcntl.fcntl(fd,48,1)
    while time.monotonic()<end: total[k]+=len(os.pread(fd,n,random.randrange(0,size-n)//4096*4096))
ts=[threading.Thread(target=read,args=(k,)) for k in range(16)]; [t.start() for t in ts]; [t.join() for t in ts]
print(f"random 56 KB reads, uncached, 16 at once: {sum(total)/4e6:.0f} MB/s, {sum(total)/4/n:.0f} per second")
