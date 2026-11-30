import sys, struct, math, json, os, hashlib, collections
def ent(b):
    if not b: return 0
    c=collections.Counter(b); n=len(b); return -sum(v/n*math.log2(v/n) for v in c.values())
class PE:
    def __init__(s,path):
        s.d=open(path,'rb').read(); d=s.d
        pe=struct.unpack_from('<I',d,0x3c)[0]; assert d[pe:pe+4]==b'PE\0\0'
        s.machine,s.nsec,s.ts,_,_,s.optsz,s.chars=struct.unpack_from('<HHIIIHH',d,pe+4)
        o=pe+24; s.magic=struct.unpack_from('<H',d,o)[0]
        s.entry=struct.unpack_from('<I',d,o+16)[0]; s.base=struct.unpack_from('<I',d,o+28)[0]
        s.linker=(d[o+2],d[o+3]); s.subsys=struct.unpack_from('<H',d,o+68)[0]; s.dllchars=struct.unpack_from('<H',d,o+70)[0]
        s.dirs=[struct.unpack_from('<II',d,o+96+8*i) for i in range(16)]
        so=o+s.optsz; s.secs=[]
        for i in range(s.nsec):
            nm,vs,va,rs,ra=struct.unpack_from('<8sIIII',d,so+40*i); ch=struct.unpack_from('<I',d,so+40*i+36)[0]
            s.secs.append((nm.rstrip(b'\0').decode('latin1'),va,vs,ra,rs,ch))
    def off(s,rva):
        for nm,va,vs,ra,rs,ch in s.secs:
            if va<=rva<va+max(vs,rs): return rva-va+ra
        return None
    def cstr(s,rva):
        o=s.off(rva); e=s.d.index(b'\0',o); return s.d[o:e].decode('latin1')
    def imports(s):
        r=collections.OrderedDict(); rva=s.dirs[1][0]
        if rva:
            o=s.off(rva)
            while True:
                ilt,_,_,name,iat=struct.unpack_from('<IIIII',s.d,o)
                if not name: break
                dll=s.cstr(name); fns=[]; t=s.off(ilt or iat)
                while True:
                    e=struct.unpack_from('<I',s.d,t)[0]; t+=4
                    if not e: break
                    fns.append('#%d'%(e&0xffff) if e&0x80000000 else s.cstr(e+2))
                r.setdefault(dll,[]).extend(fns); o+=20
        rva=s.dirs[13][0]
        if rva:
            o=s.off(rva)
            while True:
                at,name,_,_,int_=struct.unpack_from('<IIIII',s.d,o)[:5]
                if not name: break
                dll=s.cstr(name)+' [delay]'; fns=[]; t=s.off(int_)
                while True:
                    e=struct.unpack_from('<I',s.d,t)[0]; t+=4
                    if not e: break
                    fns.append('#%d'%(e&0xffff) if e&0x80000000 else s.cstr(e+2))
                r[dll]=fns; o+=32
        return r
    def exports(s):
        rva=s.dirs[0][0]
        if not rva: return []
        o=s.off(rva); n=struct.unpack_from('<I',s.d,o+24)[0]; names=struct.unpack_from('<I',s.d,o+32)[0]
        no=s.off(names); return [s.cstr(struct.unpack_from('<I',s.d,no+4*i)[0]) for i in range(n)]
if __name__=='__main__':
    mode=sys.argv[1]
    for p in sys.argv[2:]:
        x=PE(p); b=os.path.basename(p)
        if mode=='hdr':
            print('==',b,'sha256',hashlib.sha256(x.d).hexdigest())
            print('  machine %#x chars %#x (LAA=%s) ts %d linker %d.%d entry %#x base %#x subsys %d dllchars %#x'%(x.machine,x.chars,bool(x.chars&0x20),x.ts,*x.linker,x.entry,x.base,x.subsys,x.dllchars))
            for nm,va,vs,ra,rs,ch in x.secs: print('   %-8s va %#9x vsz %#9x rsz %#9x ent %.2f ch %#x'%(nm,va,vs,rs,ent(x.d[ra:ra+rs]),ch))
            print('  reloc dir', x.dirs[5], 'tls', x.dirs[9], 'loadcfg', x.dirs[10])
        elif mode=='imp':
            print('==',b)
            for dll,f in x.imports().items(): print('  %-34s %4d'%(dll,len(f)))
        elif mode=='impfull':
            print(json.dumps({dll:f for dll,f in x.imports().items()}))
        elif mode=='exp':
            e=x.exports(); print('==',b,len(e),'exports:',' '.join(e[:15]))
