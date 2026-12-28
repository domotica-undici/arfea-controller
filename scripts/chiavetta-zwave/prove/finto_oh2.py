# OpenHAB 2 finto: /rest/things, /rest/items, eventi, ricerca. Comandi di prova su /finto?modo=...
import http.server,json,threading,time,queue,sys,urllib.parse as U
S={'modo':'ok','ponte':'ONLINE','dopo_ricerca':None,'dopo_riavvio':None,'refresh':[],'ricerche':0,'riavvii':0,'vecchio':False,'autocomando':False,'eventi':True}
N=json.loads(sys.argv[2]) if len(sys.argv)>2 else 14
stato={i:'ONLINE' for i in range(2,2+N)}; code=[]
def evento(item,tipo,val):
    d='event: message\ndata: '+json.dumps({'topic':'smarthome/items/%s/%s'%(item,tipo),'payload':json.dumps({'type':'x','value':val}),'type':'x'})+'\n\n'
    for q in list(code): q.put(d.encode())
def radio(i):
    time.sleep(.2)
    if S['modo']=='ok': stato[i]='ONLINE'; evento('luce%d'%i,'state','ON')
    elif S['modo']=='assenti' or (S['modo']=='bloccata' and S['vecchio']): time.sleep(.3); stato[i]='OFFLINE'
    if S['autocomando']: evento('luce%d'%i,'command','OFF'); evento('luce%d'%i,'state','OFF')
class H(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.0'
    def j(self,x): b=json.dumps(x).encode(); self.send_response(200); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        u=U.urlparse(self.path)
        if u.path=='/finto':
            for k,v in U.parse_qsl(u.query): S[k]=json.loads(v)
            if 'torna' in S: threading.Timer(S.pop('torna'),lambda:S.update(modo='ok')).start()
            return self.j(S)
        if u.path=='/rest/things': return self.j([{'UID':'zwave:serial_zstick:b','statusInfo':{'status':S['ponte']},'channels':[]}]+[{'UID':'zwave:device:b:node%d'%i,'statusInfo':{'status':stato[i]},'properties':{'zwave_listening':'true' if i!=3 else 'false'},'channels':[{'linkedItems':['luce%d'%i]},{'linkedItems':[]}]} for i in stato])
        if u.path=='/rest/items': return self.j([{'name':'luce%d'%i,'groupNames':['gTutte']+(['gVietato'] if i==6 else [])} for i in stato])
        if u.path=='/rest/events':
            if not S['eventi']: self.send_response(200); self.end_headers(); return
            self.send_response(200); self.end_headers(); q=queue.Queue(); code.append(q)
            try:
                while True: self.wfile.write(q.get()); self.wfile.flush()
            except OSError: code.remove(q)
            return
        self.send_error(404)
    def do_POST(self):
        b=self.rfile.read(int(self.headers.get('Content-Length') or 0)).decode()
        if self.path.startswith('/rest/items/luce'):
            assert b=='REFRESH' and self.headers['Content-Type']=='text/plain',b
            i=int(self.path.split('luce')[1]); S['refresh'].append(i); evento('luce%d'%i,'command','REFRESH'); threading.Thread(target=radio,args=(i,),daemon=True).start(); return self.j({})
        if self.path=='/rest/discovery/bindings/zwave/scan':
            if S['modo']=='coda': S['ferme']=S.get('ferme',0)+1; time.sleep(30); return
            S['ricerche']+=1
            if S['dopo_ricerca'] and S['ricerche']>=S.get('dalla_ricerca',1): S['modo']=S['dopo_ricerca']
            return self.j(60)
        if self.path=='/finto/riavvio':
            S['riavvii']+=1
            for i in stato: stato[i]='ONLINE'
            if S['dopo_riavvio']: S['modo']=S['dopo_riavvio']
            return self.j({})
        self.send_error(404)
    def log_message(self,*a): pass
http.server.ThreadingHTTPServer.daemon_threads=True
http.server.ThreadingHTTPServer(('127.0.0.1',int(sys.argv[1])),H).serve_forever()
