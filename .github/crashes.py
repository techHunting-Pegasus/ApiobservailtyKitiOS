import json,glob,os
for f in glob.glob(os.path.expanduser('~/Library/Logs/DiagnosticReports/*.ips')):
    if 'host' not in f.lower(): continue
    d=json.loads(open(f).read().split('\n',1)[1]); t=d.get('faultingThread')
    print('==',os.path.basename(f),d.get('exception'),d.get('asi'),'faulting',t)
    def show(i,th,n):
        print(' thread',i,th.get('queue'),th.get('triggered'))
        prev=None
        for x in th['frames']:
            l=f"   {d['usedImages'][x['imageIndex']].get('name')} {x.get('symbol')}"[:170]
            if l!=prev: print(l); n-=1
            prev=l
            if n<=0: break
    if t is not None and d['exception']['signal']!='SIGILL': show(t,d['threads'][t],30)
    else:
        for i,th in enumerate(d['threads']):
            if len(th['frames'])>60: show(i,th,14)
            elif any('Host' in str(d['usedImages'][x['imageIndex']].get('name')) for x in th['frames']): show(i,th,12)
