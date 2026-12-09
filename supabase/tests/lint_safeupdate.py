import re,glob,sys
def strip(s):
    s=re.sub(r'--[^\n]*','',s)
    return s
bad=[]
for f in sorted(glob.glob('*.sql')):
    s=strip(open(f).read())
    for m in re.finditer(r'(?i)(?<![\w.])(update|delete\s+from)\b',s):
        before=s[max(0,m.start()-12):m.start()].lower()
        if re.search(r'(on|for|of|and|or|before|after|instead)\s*$',before) or 'trigger' in before: continue
        if m.group(1).lower()=='update' and not re.match(r'(?is)update\s+(only\s+)?[\w."]+',s[m.start():]): continue
        # take until ';' at paren depth 0
        depth=0;i=m.end();inq=False
        while i<len(s):
            c=s[i]
            if c=="'" : inq=not inq
            elif not inq:
                if c=='(':depth+=1
                elif c==')':depth-=1
                elif c==';' and depth<=0:break
            i+=1
        st=s[m.start():i]
        # depth-0 'where'
        d=0;ok=False;q=False
        for t in re.finditer(r"'|\(|\)|\bwhere\b",st,re.I):
            x=t.group(0)
            if x=="'":q=not q
            elif q:continue
            elif x=='(':d+=1
            elif x==')':d-=1
            elif d==0:ok=True;break
        if m.group(1).lower()=='update' and re.match(r'(?is)update\s+set\b',s[m.start():]): continue
        if not ok: bad.append((f,s[:m.start()].count('\n')+1,re.sub(r'\s+',' ',st)[:110]))
for b in bad:print(*b)
print(len(bad),'statements without WHERE')
