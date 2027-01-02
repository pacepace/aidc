import re,os,glob,sys
slug=lambda h: re.sub(r'[^\w\- ]','',h.lower()).replace(' ','-')
def heads(p):
    c=False;o=set()
    for l in open(p):
        if l.startswith('```'): c=not c
        elif not c and l.startswith('#'): o.add(slug(l.lstrip('#').strip()))
    return o
n=0
for p in ['README.md']+glob.glob('docs/guide/*.md'):
    for u in re.findall(r'\]\(([^)\s]+)\)',open(p).read()):
        if re.match('[a-z]+:',u): continue
        f,_,a=u.partition('#'); t=os.path.normpath(os.path.join(os.path.dirname(p),f)) if f else p; n+=1
        if not os.path.exists(t) or (a and a not in heads(t)): print('broken',p,u)
print(n,'links checked')
