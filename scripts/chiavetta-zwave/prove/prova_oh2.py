# python3 prova_oh2.py [interprete]: ogni caso col suo OpenHAB finto, in parallelo
import subprocess,sys,os,json,time,urllib.request as u,tempfile,socket
from concurrent.futures import ThreadPoolExecutor
PY=sys.argv[1:] or ['python3']; Q=os.path.dirname(os.path.abspath(__file__))
def mondo(porta,n,ver,regole=True):
    d=tempfile.mkdtemp(prefix='oh2-'); c=d+'/conf'; os.makedirs(c+'/rules'); os.makedirs(c+'/items'); os.makedirs(c+'/automation/jsr223/python/personal'); os.makedirs(d+'/bin')
    if regole:
        open(c+'/rules/a.rules','w').write('rule "x"\nwhen\n  Item luce4 received command or\n  Member of gVietato received update\nthen\n  luce7.postUpdate(ON)\n  postUpdate("luce8", "ON")\nend\n// Item luce5 received command\n')
        os.makedirs(c+'/automation/jsr223/python/core'); open(c+'/automation/jsr223/python/core/l.py','w').write('"Item luce5 received command"\n')
        open(c+'/automation/jsr223/python/personal/c.py','w').write('items["luce11"] # letto e basta\n@when("Item luce11 changed")\nx("luce11 gTutte", "Message received")\nwhen("Item lu{}13 received command OFF".format(i))(f)\n')
        open(c+'/automation/jsr223/python/personal/d.py','w').write('for i in ["luce12"]:\n  when("Item {} received command".format(i))(f)\n')
        open(c+'/automation/jsr223/python/personal/b.py','w').write('@when("Item luce9 received command")\n')
        open(c+'/items/c.items','w').write('Switch luce10 "Luce [%s]" <light> (gTutte) ["x"] { channel="zwave:device:b:node10:switch",\n expire="5m,command=OFF" }\nSwitch luce11 "altro" (gTutte) { channel="a" }\n')
    open(c+'/version.properties','w').write('openhab-distro      : %s\n'%ver)
    open(d+'/bin/systemctl','w').write('#!/bin/sh\nif [ "$1" = show ]; then cat %s/systemctl.txt; exit; fi\n[ "$1 $2" = "restart openhab2" ] || exit 5\n[ -f %s/noriavvio ] && { echo rotto; exit 1; }\npython3 -c "import urllib.request as u; u.urlopen(u.Request(\'http://127.0.0.1:%d/finto/riavvio\',data=b\'\'))"\n'%(d,d,porta)); os.chmod(d+'/bin/systemctl',0o755)
    open(d+'/systemctl.txt','w').write('ActiveState=active\nActiveEnterTimestampMonotonic=1000\n')
    s=subprocess.Popen(['python3',Q+'/finto_oh2.py',str(porta),str(n)])
    while True:
        try: socket.create_connection(('127.0.0.1',porta),1).close(); break
        except OSError: time.sleep(.05)
    return d,s
def caso(a):
    k,(nome,n,ver,imposta,giri,ok,opz)=a; porta=19100+k; d,s=mondo(porta,n,ver,opz.get('regole',True))
    try:
        f=lambda q='':json.loads(u.urlopen('http://127.0.0.1:%d/finto?%s'%(porta,q)).read().decode())
        f(imposta)
        if opz.get('systemctl'): open(d+'/systemctl.txt','w').write(opz['systemctl'])
        if opz.get('noriavvio'): open(d+'/noriavvio','w').close()
        e=dict(os.environ,PATH=d+'/bin:'+os.environ['PATH'],ARFEA_OH_URL='http://127.0.0.1:%d'%porta,ARFEA_OH_CONF=d+'/conf',ARFEA_STATO=opz.get('stato',d+'/stato/s.json'),ARFEA_DURATA='8',ARFEA_RICERCA='-9',ARFEA_ATTESA_RICERCA='2',ARFEA_DOPO_RIAVVIO='5',LANG='C',LC_ALL='C'); o=''
        for g in range(giri):
            if g and opz.get('poi'): f(opz['poi'])
            if g==2 and opz.get('poi3'): f(opz['poi3'])
            r=subprocess.run(PY+[Q+'/../arfea-zwave-chiavetta.py']+opz.get('arg',[]),env=e,stdout=subprocess.PIPE,stderr=subprocess.STDOUT); o+=r.stdout.decode('utf8')
            if r.returncode: o+='\nUSCITA %d'%r.returncode
        try: st=json.load(open(opz.get('stato',d+'/stato/s.json')))
        except OSError: st=None
        z=f(); z['out']=o; z['st']=st; return nome,bool(ok(z)),z
    finally: s.kill()
V='2.5.12'
C=[('sana: silenzio, nessuna scrittura',14,V,'',2,lambda z:not z['out'] and z['st'] is None and not z['ricerche'],{}),
('item nominati da regole, Jython, expire: mai chiamati',14,V,'modo="bloccata"',1,lambda z:z['refresh'] and not set(z['refresh'])&{3,4,6,7,8,9,10,12,13} and 5 in z['refresh'] and 11 in z['refresh'],{'arg':['--prova']}),
('--prova non ripristina',14,V,'modo="bloccata"',1,lambda z:'NON trasmette' in z['out'] and not z['ricerche'] and not z['riavvii'] and z['st'] is None,{'arg':['--prova']}),
('bloccata, basta la ricerca',14,V,'modo="bloccata"&dopo_ricerca="ok"',2,lambda z:z['ricerche']==1 and not z['riavvii'] and 'bastata la ricerca' in z['out'] and z['st']['falliti']==0,{}),
('bloccata, basta il riavvio',14,V,'modo="bloccata"&dopo_riavvio="ok"',2,lambda z:z['ricerche']==1 and z['riavvii']==1 and 'bastato il riavvio' in z['out'],{}),
('bloccata, riavvio e ricerca',14,V,'modo="bloccata"&dopo_ricerca="ok"&dalla_ricerca=2',2,lambda z:z['ricerche']==2 and z['riavvii']==1 and 'con il riavvio e la ricerca' in z['out'],{}),
('rotta: un ripristino solo, poi aspetta',14,V,'modo="bloccata"',4,lambda z:z['riavvii']==1 and z['st']['falliti']==1 and z['out'].count('il prossimo dopo')==2,{}),
('rotta e poi si riprende: conto azzerato',14,V,'modo="bloccata"',3,lambda z:z['st']['falliti']==0 and z['st']['muta']==0 and z['riavvii']==1 and 'ripresa da sola' in z['out'],{'poi3':'modo="ok"'}),
('un giro fallito solo: avviso, e poi niente',14,V,'modo="bloccata"',2,lambda z:not z['ricerche'] and not z['riavvii'] and z['st']['muta']==0 and 'può essere solo occupata' in z['out'] and 'ripresa da sola' in z['out'],{'poi':'modo="ok"'}),
('occupata per un po\': nessun avviso',14,V,'modo="bloccata"&torna=4',1,lambda z:not z['out'] and not z['ricerche'] and z['st'] is None,{}),
('moduli senza corrente: niente',14,V,'modo="assenti"',3,lambda z:not z['out'] and not z['ricerche'],{}),
('comandi dati intanto: non ingannano',14,V,'modo="bloccata"&autocomando=true',2,lambda z:z['ricerche']>=1,{}),
('2.3 bloccata: moduli OFFLINE, si ripristina',20,'2.3.0','modo="bloccata"&vecchio=true&dopo_ricerca="ok"',2,lambda z:z['ricerche']==1 and 'bastata la ricerca' in z['out'],{}),
('2.3 con tutto OFFLINE dall\'inizio: si ripristina',20,'2.3.0','modo="bloccata"&vecchio=true',4,lambda z:z['riavvii']==1 and z['st']['falliti']==1,{}),
('2.3 con pochi moduli: non si tocca',6,'2.3.0','modo="bloccata"&vecchio=true',2,lambda z:not z['ricerche'] and not z['riavvii'],{'regole':False}),
('porta seriale chiusa: ripristino',14,V,'ponte="OFFLINE"',2,lambda z:z['riavvii']==1 and 'OFFLINE' in z['out'],{}),
('eventi che non arrivano: non si tocca',14,V,'modo="bloccata"&eventi=false',1,lambda z:not z['ricerche'] and not z['out'],{}),
('OpenHAB fermo: non si tocca',14,V,'modo="bloccata"',1,lambda z:not z['refresh'] and not z['out'],{'systemctl':'ActiveState=inactive\nActiveEnterTimestampMonotonic=0\n'}),
('OpenHAB appena partito: non si tocca',14,V,'modo="bloccata"',1,lambda z:not z['refresh'],{'systemctl':'ActiveState=active\nActiveEnterTimestampMonotonic=999999999999999\n'}),
('riavvio che non riesce: avviso',14,V,'modo="bloccata"',2,lambda z:'non è riuscito' in z['out'] and z['st']['falliti']==1,{'noriavvio':1}),
('stato non scrivibile: niente riavvii',14,V,'modo="bloccata"',2,lambda z:not z['ricerche'] and not z['riavvii'],{'stato':'/proc/nessuno/s.json'}),
('coda del binding ferma: la ricerca non torna, riavvio',14,V,'modo="coda"&dopo_riavvio="ok"',2,lambda z:z['ferme']==1 and z['riavvii']==1 and 'bastato il riavvio' in z['out'] and z['st']['falliti']==0 and 'USCITA' not in z['out'],{}),
('coda ferma anche dopo il riavvio: un ripristino solo, poi aspetta',14,V,'modo="coda"',4,lambda z:z['ferme']==2 and z['riavvii']==1 and z['st']['falliti']==1 and z['out'].count('il prossimo dopo')==2 and 'USCITA' not in z['out'],{}),
('un modulo solo',1,V,'',1,lambda z:not z['out'] and z['refresh'],{'regole':False})]
ko=0
with ThreadPoolExecutor(20) as ex:
    for nome,ok,z in ex.map(caso,enumerate(C)):
        print('ok ' if ok else 'KO ',nome)
        if not ok: ko+=1; print('   ',json.dumps(z,ensure_ascii=False)[:900])
print('errori:',ko); sys.exit(ko>0)
