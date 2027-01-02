import re,os,glob,sys
slug=lambda h: re.sub(r'[^\w\- ]','',h.lower()).replace(' ','-')
def heads(p):
    c=False;o=set()
    for l in open(p):
        if l.startswith('```'): c=not c
        elif not c and l.startswith('#'): o.add(slug(l.lstrip('#').strip()))
    return o
n=0
POINTERS = ['.prawduct/artifacts/api-contract.md', '.prawduct/artifacts/operational-spec.md', '.prawduct/artifacts/observability-strategy.md',
            'docs/design-12-kubernetes.md', 'docs/design-13-3tears-tools.md']
# A section of the README by name: it is one page now, and its sections are guides.
for p in glob.glob('docs/*.md')+glob.glob('docs/guide/*.md')+glob.glob('.prawduct/artifacts/*.md')+glob.glob('mcp/src/**/*.py',recursive=True):
    for cited in re.findall(r'README,\s+"[^"]+"',open(p).read()): print('broken',p,cited)
for p in ['README.md']+glob.glob('docs/guide/*.md')+POINTERS:
    for u in re.findall(r'\]\(([^)\s]+)\)',open(p).read()):
        if re.match('[a-z]+:',u): continue
        f,_,a=u.partition('#'); t=os.path.normpath(os.path.join(os.path.dirname(p),f)) if f else p; n+=1
        if not os.path.exists(t) or (a and a not in heads(t)): print('broken',p,u)
print(n,'links checked')
