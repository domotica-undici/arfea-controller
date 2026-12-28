#!/bin/bash
###############################################################################
# sicurezza-oh2.sh: gira SULLA centralina con OpenHAB 2 nativo (openHABian sulle
# Raspberry e sulle ODROID XU4, senza controller), da root (Redmine #802).
#
#   sicurezza-oh2.sh pacchetto rilievo|applica       # tutto, con un solo riavvio di OpenHAB
#   sicurezza-oh2.sh log4j rilievo|applica
#   sicurezza-oh2.sh nginx rilievo|applica|togli
#   sicurezza-oh2.sh firewall rilievo|applica|conferma|togli
#
# Lo copia sull'host sicurezza-centraline.sh (comando oh2, dal PC). Python va
# scritto per la 3.5 di Raspbian 9: niente f-string.
#
# LOG4J (Redmine #806). OpenHAB 2 si porta dentro log4j 2.8.2 (OpenHAB 2.3) o
# 2.12.1 (2.5.x), inglobato in pax-logging-log4j2: Log4Shell (CVE-2021-44228,
# CVE-2021-45046). Basta che OpenHAB scriva nel log un testo scelto da fuori (un
# comando arrivato dal cloud, una pagina letta da un binding) per fargli aprire
# una connessione LDAP e, con la Java 8u152 delle Raspberry, caricare ed eseguire
# codice; e l'utente openhab ha sudo su tutto. Sistema e OpenHAB non si possono
# aggiornare, e per la 2.8.2 l'opzione -Dlog4j2.formatMsgNoLookups non esiste:
# si toglie org/apache/logging/log4j/core/lookup/JndiLookup.class dal jar, come
# dice la guida di log4j. log4j la cerca per nome e, se manca, va avanti senza.
# I jar sono due copie: quella di sistema (runtime/system) e quella che Karaf usa
# davvero (cache/org.eclipse.osgi/<n>/0/bundleFile); si correggono tutte e due,
# l'originale va in /var/backups/arfea-log4shell/. Poi si riavvia l'OpenHAB acceso
# a cui appartengono i file (un openhab2 spento accanto a un openhab no).
# OpenHAB in docker del vecchio compose: la copia di sistema sta nell'immagine e
# non si tocca, si corregge quella della cache (userdata, sull'host), che e' quella
# caricata e resta finche' non cambia la versione; poi si riavvia il container.
# Un jar con log4j di altri programmi (fuori da OpenHAB) si segnala soltanto.
#
# NGINX (Redmine #809, #825). OpenHAB 2 non ha password: dalla LAN chiunque crea
# una regola o un thing exec ed e' root. OpenHAB resta sulla 8080, ma solo su
# 127.0.0.1 (OPENHAB_HTTP_ADDRESS in /etc/default/openhab2, copia di prima in
# /var/backups/arfea-openhab-proxy/). Le connessioni da fuori alla 8080 il kernel
# le gira (REDIRECT, arfea-openhab-proxy-rinvio) a un nginx suo sulla 18080, il
# servizio arfea-openhab-proxy (config in /etc/arfea/openhab-proxy/); quelle della
# centralina verso se stessa vanno dritte a OpenHAB. Per chi usa OpenHAB non
# cambia niente: indirizzo :8080, annuncio mDNS, link nelle risposte. Dalla VPN
# dei tecnici passa tutto; dalla LAN solo l'uso (pagine, app, item, sitemap,
# eventi). Se il rinvio sparisce, OpenHAB da fuori non risponde (non si apre).
# Il nginx di sistema (il sito di openHABian su 80/443 con la password, che
# inoltra a localhost:8080) sarebbe una strada senza filtro: si spegne e i suoi
# siti vanno in /var/backups/arfea-openhab-proxy/nginx-sistema/; il programma
# nginx resta, lo usa il filtro. Dopo il riavvio si prova da solo: richieste finte
# dalla LAN e dalla VPN al filtro, e un client finto in un namespace di rete che
# chiama la 8080 come un telefono in LAN. Se non va, rimette tutto com'era.
# Solo OpenHAB 2 nativo: dalla 3 OpenHAB ha gli utenti, e in docker non si tocca.
#
# FIREWALL (Redmine #808). Dalla LAN si chiudono porte precise: Samba (139, 445) e
# ser2net (1470 e le sue) se tornassero, language server di OpenHAB (5007),
# OpenHAB in https (8443), Karaf (8101), frontail (9001), Node-RED (1880,
# solo se non c'e' la dashboard: su un impianto il cliente la usa dalla LAN).
# Solo dove openhab2 e' acceso e non c'e' il controller (che ha il suo).
# Il resto resta com'e' (SSH, OpenHAB sulla 8080, MQTT, i binding). VPN (tun, tap)
# e centralina passano sempre. IPv4 e IPv6, catena ARFEA-OH2 saltata da INPUT;
# la rimette arfea-firewall-oh2.service a ogni avvio e un timer ogni 10 minuti (ufw
# o un reload la possono togliere). Applicandola si arma il ritorno indietro: se
# entro 5 minuti nessuno conferma con una connessione SSH nuova, si toglie.
#
# L'ultima riga e' sempre "ESITO|<stato>|<nota>" (la legge sicurezza-centraline.sh).
###############################################################################
set -u
CMD=${1:-}; MODE=${2:-}
BACKUP=/var/backups/arfea-log4shell
# Radici di OpenHAB (si correggono) e degli altri programmi (solo segnalati).
# ARFEA_OH2_RADICI / ARFEA_ALTRE_RADICI solo per le prove in docker.
read -r -a OH_RADICI <<<"${ARFEA_OH2_RADICI:-/usr/share/openhab2 /var/lib/openhab2 /usr/share/openhab /var/lib/openhab /opt/docker_store/openhab/userdata}"
read -r -a ALTRE_RADICI <<<"${ARFEA_ALTRE_RADICI:-/opt /srv /usr/local /home /root}"
# Solo per le prove in docker: niente systemctl, OpenHAB lo riavvia chi prova.
PROVA=${ARFEA_OH2_PROVA_DOCKER:-}

log() { echo "   $*"; }
# Spegne e disabilita. Mai "systemctl disable --now": su Debian 9 (systemd 232),
# con lo script in /etc/init.d (nginx, samba), disabilita ma NON ferma, ed esce
# con 0 (Redmine #825: il nginx di openHABian su un impianto e' rimasto acceso).
spegni() { systemctl stop "$@" >/dev/null 2>&1; systemctl disable "$@" >/dev/null 2>&1; }
esito() { echo "ESITO|$1|$2"; exit 0; }
[[ $EUID -eq 0 ]] || esito "errore" "serve root"
# Se la connessione SSH cade (VPN, Ctrl+C sul PC) lo script NON deve morire alla
# prima riga che scrive: su un impianto e' morto subito dopo il ritorno indietro,
# senza fare il firewall (Redmine #830), e a meta' puo' lasciare OpenHAB su
# 127.0.0.1 senza filtro acceso. Quando cambia qualcosa l'uscita passa da tee -p,
# che scrive anche in /var/log/arfea-sicurezza-oh2.log e, se il PC non ascolta
# piu', continua sul file: lo script non riceve SIGPIPE e va fino in fondo.
trap '' HUP
case $MODE in
  applica|togli|conferma)
    echo "=== $(date '+%F %T') $CMD $MODE" >>/var/log/arfea-sicurezza-oh2.log
    exec > >(tee -p -a /var/log/arfea-sicurezza-oh2.log) 2>&1 ;;
esac
command -v python3 >/dev/null 2>&1 || esito "errore" "manca python3"

# Porta HTTP di un OpenHAB nativo (/etc/default/openhab2 o /etc/default/openhab)
oh_porta() {
  local p
  p=$(sed -n 's/^[[:space:]]*OPENHAB_HTTP_PORT=["'\'']\{0,1\}\([0-9]*\).*/\1/p' "/etc/default/$1" 2>/dev/null | tail -1)
  echo "${p:-8080}"
}
# Container docker che monta la userdata di OpenHAB del vecchio compose
oh_container() {
  command -v docker >/dev/null 2>&1 || return 0
  local c
  for c in $(docker ps --format '{{.Names}}' 2>/dev/null); do
    docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" 2>/dev/null \
      | tr ' ' '\n' | grep -qx '/opt/docker_store/openhab/userdata' && { echo "$c"; return 0; }
  done
  return 0
}
# A chi appartiene un file corretto: "svc:openhab2", "svc:openhab" o "docker"
proprietario() {
  case $1 in
    /usr/share/openhab2/*|/var/lib/openhab2/*) echo svc:openhab2 ;;
    /usr/share/openhab/*|/var/lib/openhab/*) echo svc:openhab ;;
    /opt/docker_store/openhab/*) echo docker ;;
  esac
}
# Aspetta che il REST risponda 200 (OpenHAB 2 su una Raspberry 3: qualche minuto)
oh_aspetta() {  # oh_aspetta <porta> <secondi>
  local p=$1 fine=$(( $(date +%s) + $2 )) c
  while (( $(date +%s) < fine )); do
    c=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$p/rest/" 2>/dev/null)
    [[ $c == 200 ]] && return 0
    sleep 10
  done
  return 1
}
# OpenHAB 2 pronto davvero: /rest/ risponde dopo una trentina di secondi, sitemap
# e thing anche minuti dopo (su un impianto la prova del filtro, fatta appena
# /rest/ rispondeva, e' fallita e ha rimesso tutto com'era). Diretto, su 127.0.0.1.
oh_pronto() {  # oh_pronto <porta> <secondi>
  local p=$1 fine=$(( $(date +%s) + $2 )) a b
  while (( $(date +%s) < fine )); do
    a=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$p/rest/sitemaps" 2>/dev/null)
    b=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1:$p/rest/things" 2>/dev/null)
    [[ $a == 200 && $b == 200 ]] && return 0
    sleep 10
  done
  return 1
}
# Riavvia gli OpenHAB accesi a cui appartengono i file (uno per riga su stdin) e
# aspetta che rispondano. Stampa cosa ha riavviato; esce 1 se uno non torna.
oh_riavvia() {
  local chi=() k s c rc=0
  mapfile -t chi < <(while read -r f; do proprietario "$f"; done | sort -u)
  for k in "${chi[@]}"; do
    case $k in
      svc:*)
        s=${k#svc:}
        systemctl is-active -q "$s" 2>/dev/null || { log "$s spento: corretto, non riavviato"; continue; }
        log "riavvio $s..."; systemctl restart "$s"
        if oh_aspetta "$(oh_porta "$s")" 900; then log "$s di nuovo su"; else log "ERRORE: $s non risponde dopo 15 minuti"; rc=1; fi ;;
      docker)
        c=$(oh_container)
        [[ -n $c ]] || { log "nessun container acceso con la userdata di OpenHAB: niente da riavviare"; continue; }
        log "riavvio il container $c..."; docker restart "$c" >/dev/null
        if oh_aspetta 8080 900; then log "$c di nuovo su"; else log "ERRORE: $c non risponde dopo 15 minuti"; rc=1; fi ;;
    esac
  done
  return $rc
}

# --------------------------------------------------------------------------- log4j
# log4j_py trova|correggi <radici di OpenHAB...> -- <altre radici...>
# trova: righe "OH|<file>|<versione>" e "ALTRO|<file>|<versione>" per i jar con
# JndiLookup e log4j sotto la 2.16.0 (dalla 2.16 le ricerche JNDI sono spente).
# correggi: riscrive i file OH senza JndiLookup.class, "FATTO|<file>|<versione>"
# o "ERRORE|<file>|<motivo>".
log4j_py() {
  python3 - "$BACKUP" "$@" <<'PY'
import os, re, shutil, sys, tempfile, zipfile
backup, modo = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
sep = args.index('--')
oh, altre = args[:sep], args[sep + 1:]
CLASSE = 'org/apache/logging/log4j/core/lookup/JndiLookup.class'
POM = 'META-INF/maven/org.apache.logging.log4j/log4j-core/pom.properties'

def versione(z, nome):
    try:
        for l in z.read(POM).decode('utf-8', 'replace').splitlines():
            if l.startswith('version='):
                return l.split('=', 1)[1].strip()
    except KeyError:
        pass
    m = re.search(r'log4j-core-(\d[\w.-]*)\.jar$', nome)
    return m.group(1) if m else '?'

def vulnerabile(v):
    m = re.match(r'(\d+)\.(\d+)', v)
    if not m:
        return True                     # versione sconosciuta: meglio correggerla
    return (int(m.group(1)), int(m.group(2))) < (2, 16)

VISTI = set()       # (device, inode): /srv/openhab2-* di openHABian sono le stesse cartelle

def candidati(radici):
    visti = VISTI
    for r in radici:
        if not os.path.isdir(r):
            continue
        for d, dirs, files in os.walk(r):
            dirs[:] = [x for x in dirs if not os.path.islink(os.path.join(d, x))]
            for f in files:
                if f.endswith('.jar') or f == 'bundleFile':
                    p = os.path.join(d, f)
                    if os.path.islink(p):
                        continue
                    try:
                        k = (os.stat(p).st_dev, os.stat(p).st_ino)
                    except OSError:
                        continue
                    if k not in visti:
                        visti.add(k)
                        yield p

def esamina(p):
    try:
        with zipfile.ZipFile(p) as z:
            if CLASSE not in z.namelist():
                return None
            return versione(z, p)
    except (zipfile.BadZipfile, OSError, IOError):
        return None

def correggi(p, v):
    st = os.stat(p)
    dest = os.path.join(backup, p.lstrip('/'))
    if not os.path.exists(dest):
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        shutil.copy2(p, dest)
    fd, tmp = tempfile.mkstemp(prefix='.arfea-log4j.', dir=os.path.dirname(p))
    os.close(fd)
    try:
        with zipfile.ZipFile(p) as zin, zipfile.ZipFile(tmp, 'w') as zout:
            n = 0
            for info in zin.infolist():
                if info.filename == CLASSE:
                    continue
                zout.writestr(info, zin.read(info.filename))
                n += 1
        with zipfile.ZipFile(tmp) as z:
            if z.testzip() is not None or CLASSE in z.namelist() or len(z.namelist()) != n:
                raise RuntimeError('jar riscritto non valido')
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
        with open(tmp, 'rb') as f:
            os.fsync(f.fileno())
        os.rename(tmp, p)               # il processo in corso tiene il file vecchio
        return None
    except Exception as e:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return str(e)

for tipo, radici in (('OH', oh), ('ALTRO', altre)):
    for p in candidati(radici):
        if tipo == 'ALTRO' and any(p.startswith(r.rstrip('/') + '/') for r in oh):
            continue
        v = esamina(p)
        if v is None or not vulnerabile(v):
            continue
        if modo == 'correggi' and tipo == 'OH':
            err = correggi(p, v)
            print('{}|{}|{}'.format('ERRORE' if err else 'FATTO', p, err or v))
        else:
            print('{}|{}|{}'.format(tipo, p, v))
PY
}

log4j() {
  local out oh altri n_oh n_altri v nota_altri=""
  out=$(log4j_py trova "${OH_RADICI[@]}" -- "${ALTRE_RADICI[@]}")
  oh=$(grep '^OH|' <<<"$out"); altri=$(grep '^ALTRO|' <<<"$out")
  n_oh=$(grep -c . <<<"$oh"); n_altri=$(grep -c . <<<"$altri")
  v=$(cut -d'|' -f3 <<<"$oh" | sort -u | tr '\n' ' ')
  [[ -n $oh ]] && while IFS='|' read -r _ f ver; do log "OpenHAB: log4j $ver con JndiLookup in $f"; done <<<"$oh"
  [[ -n $altri ]] && while IFS='|' read -r _ f ver; do log "ALTRO PROGRAMMA (non lo tocco): log4j $ver con JndiLookup in $f"; done <<<"$altri"
  (( n_altri > 0 )) && nota_altri="; $n_altri jar di altri programmi da vedere a mano"
  [[ -n $oh ]] || esito "a posto" "OpenHAB senza log4j vulnerabile$nota_altri"
  if [[ $MODE != applica ]]; then
    log "applica: tolgo JndiLookup.class da $n_oh file e riavvio OpenHAB (qualche minuto fermo)"
    esito "da correggere" "log4j ${v% } in $n_oh file di OpenHAB$nota_altri"
  fi

  out=$(log4j_py correggi "${OH_RADICI[@]}" -- "${ALTRE_RADICI[@]}")
  grep '^FATTO|' <<<"$out" | while IFS='|' read -r _ f _; do log "corretto $f"; done
  if grep -q '^ERRORE|' <<<"$out"; then
    grep '^ERRORE|' <<<"$out" | while IFS='|' read -r _ f e; do log "ERRORE su $f: $e"; done
    esito "errore" "jar non corretti (originali in $BACKUP): OpenHAB non riavviato"
  fi
  command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "log4j: JndiLookup tolta da $n_oh jar di OpenHAB (Redmine #806)"
  [[ -n $PROVA ]] && esito "corretto" "PROVA: $n_oh file corretti, OpenHAB lo riavvia chi prova"
  if ! grep '^FATTO|' <<<"$out" | cut -d'|' -f2 | oh_riavvia; then
    esito "errore" "jar corretti, ma OpenHAB non torna su (originali in $BACKUP)"
  fi
  # Controllo finale: niente piu' JndiLookup nei jar di OpenHAB
  if log4j_py trova "${OH_RADICI[@]}" -- | grep -q '^OH|'; then
    esito "errore" "OpenHAB riavviato, ma un jar ha ancora JndiLookup"
  fi
  esito "corretto" "JndiLookup tolta da $n_oh file, OpenHAB riavviato e sano$nota_altri"
}


# nginx e firewall solo su un OpenHAB 2 nativo ACCESO e senza controller: dove ci
# sono openhab2 e openhab insieme, quello vecchio spento non va riacceso; dove
# c'e' il controller, il firewall e' il suo (lan_guard).
# Indirizzo locale nell'uscita di ss, coi due formati: [::1]:8080 e
# [::ffff:127.0.0.1]:8080 (iproute2 nuovo), ::1:8080 e ::ffff:127.0.0.1:8080
# (Debian 9: su un impianto il filtro e' tornato indietro per questo, #830)
LOCALE='^(127\.|\[?::1\]?:|\[?::ffff:127\.)'
oh2_acceso() { systemctl is-active -q openhab2 2>/dev/null; }
con_controller() { [[ -f /opt/docker_store/arfea-controller/config/arfea.yml ]]; }

# --------------------------------------------------------------------------- nginx
PX_DIR=/etc/arfea/openhab-proxy
PX_CONF=$PX_DIR/nginx.conf
PX_UNIT=/etc/systemd/system/arfea-openhab-proxy.service
PX_RINVIO=/usr/local/sbin/arfea-openhab-proxy-rinvio
PX_TIMER=/etc/systemd/system/arfea-openhab-proxy-rinvio.timer
PX_BK=/var/backups/arfea-openhab-proxy
NG_BK=$PX_BK/nginx-sistema       # siti e stato del nginx di sistema tolto
PX_PORTA=18080                   # il nginx del filtro: ci arriva il rinvio della 8080
OH_PORTA=8080                    # OpenHAB, solo su 127.0.0.1
DEF2=/etc/default/openhab2

px_conf_testo() {
  local v6="" lo6=""
  if grep -q . /proc/net/if_inet6 2>/dev/null; then
    v6="listen [::]:$PX_PORTA default_server ipv6only=on;"
    # chi chiama localhost:8080 e trova ::1 per primo (OpenHAB e' solo su 127.0.0.1)
    grep -qE '^0{31}1 .*[[:space:]]lo$' /proc/net/if_inet6 && lo6="listen [::1]:$OH_PORTA;"
  fi
  sed -e "s|@IPV6@|$v6|" -e "s|@LO6@|$lo6|" <<'NGX'
# ARFEA (Redmine #809, #825): il filtro davanti a OpenHAB 2. Scritto da
# sicurezza-oh2.sh: non modificare a mano.
# OpenHAB ascolta su 127.0.0.1:8080. Le connessioni da fuori (LAN, VPN) alla 8080
# il kernel le gira qui, sulla 18080 (arfea-openhab-proxy-rinvio); quelle della
# centralina verso se stessa vanno dritte a OpenHAB. Gira da solo (servizio
# arfea-openhab-proxy); il nginx di sistema e' spento e senza siti.
# Fidati, tutto passa: la VPN dei tecnici (11.8.0.0/24) e la centralina (127.0.0.1,
# ::1). Gli altri (LAN, access point) solo l'uso: pagine e app, item (comandi e
# stato), sitemap, eventi, grafici, icone, HABPanel in lettura. Niente Paper UI,
# HABmin, thing, regole, addon, servizi.
user www-data;
worker_processes 1;
pid /run/arfea-openhab-proxy.pid;
error_log /var/log/arfea-openhab-proxy.log warn;
events { worker_connections 256; }
http {
    server_tokens off;
    client_body_temp_path /var/lib/arfea-openhab-proxy/body;
    proxy_temp_path /var/lib/arfea-openhab-proxy/proxy;
    fastcgi_temp_path /var/lib/arfea-openhab-proxy/fastcgi;
    uwsgi_temp_path /var/lib/arfea-openhab-proxy/uwsgi;
    scgi_temp_path /var/lib/arfea-openhab-proxy/scgi;

    geo $arfea_rete_fidata {
        default        0;
        127.0.0.0/8    1;
        ::1            1;
        11.8.0.0/24    1;
    }
    # Uso, dalla LAN. $uri e' gia' decodificato e normalizzato.
    map "$request_method:$uri" $arfea_uso {
        default 0;
        "~^(GET|HEAD):/$"                                                            1;
        "~^(GET|HEAD):/(start|basicui|classicui|habpanel|icon|images|static|chart|rrdchart\.png|proxy|CMD|favicon\.ico)(/|$)" 1;
        "~^(GET|HEAD):/rest/?$"                                                      1;
        "~^(GET|HEAD):/rest/(uuid|sitemaps|items|events|iconsets|persistence/items)(/|$)" 1;
        "~^(GET|HEAD):/rest/services/org\.openhab\.habpanel/config$"                 1;
        "~^POST:/rest/items/[^/]+$"                                                  1;
        "~^PUT:/rest/items/[^/]+/state$"                                             1;
        "~^POST:/rest/sitemaps/events/subscribe$"                                    1;
    }
    map "$arfea_rete_fidata$arfea_uso" $arfea_negato {
        default 0;
        "00"    1;
    }
    # Solo le richieste rifiutate (poche righe: la microSD non si consuma)
    access_log /var/log/arfea-openhab-proxy-negati.log combined if=$arfea_negato;

    server {
        listen 18080 default_server;
        @IPV6@
        @LO6@
        server_name _;
        # X-Real-IP vale solo da 127.0.0.1 e ::1 (le prove del filtro lo usano)
        set_real_ip_from 127.0.0.1;
        set_real_ip_from ::1;
        real_ip_header X-Real-IP;
        client_max_body_size 4m;
        location / {
            if ($arfea_negato) { return 403; }
            proxy_pass http://127.0.0.1:8080;
            proxy_http_version 1.1;
            proxy_set_header Host $http_host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Connection "";
            proxy_buffering off;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
        }
    }
}
NGX
}
# Il rinvio della 8080 nel kernel (tabella nat), IPv4 e IPv6
px_rinvio_testo() {
  cat <<'BIN'
#!/bin/bash
# ARFEA (Redmine #825): OpenHAB 2 ascolta su 127.0.0.1:8080. Le connessioni da
# fuori (LAN, VPN) alla 8080 vanno al nginx del filtro sulla 18080; quelle della
# centralina verso un suo indirizzo (LAN, VPN) vanno dritte a OpenHAB.
# Scritto da sicurezza-oh2.sh. uso: applica | controlla | togli
# Senza queste regole OpenHAB da fuori non risponde (e' solo su 127.0.0.1): le
# rimette arfea-openhab-proxy all'avvio e un timer ogni 10 minuti.
# Le connessioni rinviate passano anche un firewall che apriva la 8080 (ufw):
# dopo il rinvio la porta e' la 18080, e senza ARFEA-OH2-IN ufw le scarterebbe.
set -u
regole() {  # regole 4|6
  local lo=127.0.0.0/8; [[ $1 == 6 ]] && lo=::1/128
  echo "*nat"
  echo ":ARFEA-OH2-PRE - [0:0]"
  echo ":ARFEA-OH2-OUT - [0:0]"
  echo "-A ARFEA-OH2-PRE -p tcp --dport 8080 -m addrtype --dst-type LOCAL -j REDIRECT --to-ports 18080"
  echo "-A ARFEA-OH2-OUT -p tcp -m multiport --dports 8080,8443 -m addrtype --dst-type LOCAL ! -d $lo -j REDIRECT"
  echo "COMMIT"
  echo "*filter"
  echo ":ARFEA-OH2-IN - [0:0]"
  echo "-A ARFEA-OH2-IN -p tcp --dport 18080 -m conntrack --ctstate DNAT --ctorigdstport 8080 -j ACCEPT"
  echo "COMMIT"
}
SALTI="nat:PREROUTING:ARFEA-OH2-PRE nat:OUTPUT:ARFEA-OH2-OUT filter:INPUT:ARFEA-OH2-IN"
a_posto() {  # a_posto <iptables|ip6tables>: una regola per catena e i tre salti
  local s t b c
  for s in $SALTI; do
    IFS=: read -r t b c <<<"$s"
    [[ $($1 -w -t $t -S $c 2>/dev/null | grep -c '^-A') == 1 ]] || return 1
    $1 -w -t $t -C $b -j $c 2>/dev/null || return 1
  done
}
modo=${1:-applica}
for f in 4 6; do
  ipt=iptables; [[ $f == 6 ]] && ipt=ip6tables
  command -v $ipt >/dev/null 2>&1 || continue
  case $modo in
    applica|controlla)
      a_posto $ipt && continue
      if ! regole $f | ${ipt}-restore -n 2>/dev/null; then
        # IPv6 senza nat nel kernel: da fuori in IPv6 OpenHAB non si raggiunge
        [[ $f == 4 ]] && { echo "iptables non accetta il rinvio della 8080" >&2; exit 1; }
        continue
      fi
      for s in $SALTI; do
        IFS=: read -r t b c <<<"$s"
        $ipt -w -t $t -C $b -j $c 2>/dev/null || $ipt -w -t $t -I $b 1 -j $c
      done
      [[ $modo == controlla ]] && logger -t arfea-sicurezza "rinvio della 8080 al filtro rimesso ($ipt)" 2>/dev/null ;;
    togli)
      for s in $SALTI; do
        IFS=: read -r t b c <<<"$s"
        while $ipt -w -t $t -D $b -j $c 2>/dev/null; do :; done
        $ipt -w -t $t -F $c 2>/dev/null; $ipt -w -t $t -X $c 2>/dev/null
      done ;;
  esac
done
exit 0
BIN
}
px_unit_testo() {
  cat <<UNIT
# ARFEA (Redmine #809, #825): filtro di OpenHAB 2 per la LAN. Scritto da sicurezza-oh2.sh.
[Unit]
Description=ARFEA: filtro di OpenHAB 2 per la LAN (Redmine #809, #825)
After=network.target netfilter-persistent.service ufw.service
[Service]
Type=forking
PIDFile=/run/arfea-openhab-proxy.pid
ExecStartPre=/usr/sbin/nginx -t -q -c $PX_CONF
ExecStartPre=$PX_RINVIO applica
ExecStart=/usr/sbin/nginx -c $PX_CONF
ExecReload=/usr/sbin/nginx -c $PX_CONF -s reload
ExecStop=/usr/sbin/nginx -c $PX_CONF -s quit
Restart=on-failure
RestartSec=10
[Install]
WantedBy=multi-user.target
UNIT
}
px_timer_scrivi() {
  printf '%s\n' "[Unit]" "Description=ARFEA: controllo del rinvio della 8080 al filtro (Redmine #825)" \
    "[Service]" "Type=oneshot" "ExecStart=$PX_RINVIO controlla" >"${PX_TIMER%.timer}.service"
  printf '%s\n' "[Unit]" "Description=ARFEA: controllo del rinvio della 8080 ogni 10 minuti (Redmine #825)" \
    "[Timer]" "OnBootSec=3min" "OnUnitActiveSec=10min" \
    "[Install]" "WantedBy=timers.target" >"$PX_TIMER"
}
def_val() { sed -n "s/^[[:space:]]*$1=[\"']\{0,1\}\([^\"' ]*\).*/\1/p" "$DEF2" 2>/dev/null | tail -1; }
def_scrivi() {  # def_scrivi <variabile> <valore>: sostituisce la riga o la aggiunge
  if grep -qE "^[[:space:]]*#?[[:space:]]*$1=" "$DEF2"; then
    sed -i -E "s|^[[:space:]]*#?[[:space:]]*$1=.*|$1=$2|" "$DEF2"
  else
    echo "$1=$2" >>"$DEF2"
  fi
}
# ufw acceso che non apre la 8080 a tutti (le regole del rinvio la riaprono a chi
# arriva rinviato dalla 8080: va bene solo se prima entrava chiunque)
ufw_8080_chiusa() {
  command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active' || return 1
  ! ufw status 2>/dev/null | grep -qE '^8080(/tcp)?[[:space:]]+ALLOW( IN)?[[:space:]]+Anywhere[[:space:]]*$'
}
px_fatto() {  # 0 se OpenHAB e' gia' dietro il filtro
  [[ $(def_val OPENHAB_HTTP_ADDRESS) == 127.0.0.1 && $(oh_porta openhab2) == "$OH_PORTA" && -f $PX_CONF && -x $PX_RINVIO ]]
}
px_codice() {  # px_codice <X-Real-IP> <percorso>: codice HTTP passando dal filtro
  curl -s -o /dev/null -m 15 -w '%{http_code}' -H "X-Real-IP: $1" "http://127.0.0.1:$PX_PORTA$2" 2>/dev/null
}
# Prova da fuori: un client finto in un namespace di rete, collegato con una coppia
# veth, chiama la 8080 come un telefono in LAN: passa dal rinvio del kernel, dal
# firewall e dal filtro. Stampa "<codice sitemaps> <codice things>", o "salta".
px_prova_fuori() {
  local ns=arfea-prova-$$ a b
  command -v ip >/dev/null 2>&1 && ip netns add "$ns" 2>/dev/null || { echo salta; return; }
  if ! ip link add arfea-p0 type veth peer name arfea-p1 2>/dev/null || ! ip link set arfea-p1 netns "$ns" 2>/dev/null; then
    ip link del arfea-p0 2>/dev/null; ip netns del "$ns" 2>/dev/null; echo salta; return
  fi
  ip addr add 192.0.2.1/30 dev arfea-p0; ip link set arfea-p0 up
  ip netns exec "$ns" ip addr add 192.0.2.2/30 dev arfea-p1
  ip netns exec "$ns" ip link set arfea-p1 up; ip netns exec "$ns" ip link set lo up
  sleep 1
  a=$(ip netns exec "$ns" curl -s -o /dev/null -m 10 -w '%{http_code}' http://192.0.2.1:8080/rest/sitemaps 2>/dev/null)
  b=$(ip netns exec "$ns" curl -s -o /dev/null -m 10 -w '%{http_code}' http://192.0.2.1:8080/rest/things 2>/dev/null)
  ip link del arfea-p0 2>/dev/null; ip netns del "$ns" 2>/dev/null
  echo "${a:-000} ${b:-000}"
}
px_prova() {  # dopo il riavvio: OpenHAB solo su 127.0.0.1, rinvio al suo posto, il filtro filtra
  local a b c f
  a=$(px_codice 192.0.2.10 /rest/sitemaps); b=$(px_codice 192.0.2.10 /rest/things); c=$(px_codice 11.8.0.50 /rest/things)
  log "prova del filtro: LAN /rest/sitemaps $a (200), LAN /rest/things $b (403), VPN /rest/things $c (200)"
  [[ $a == 200 && $b == 403 && $c == 200 ]] || return 1
  ss -Hltnp 2>/dev/null | grep -E "[:.]$PX_PORTA " | grep -q nginx || { log "sulla $PX_PORTA non c'e' nginx"; return 1; }
  # Il ss di Debian 9 scrive ::ffff:127.0.0.1:8080, quelli nuovi [::ffff:127.0.0.1]:8080
  f=$(ss -Hltnp 2>/dev/null | grep java | awk '{print $4}' | grep -E ':(8080|8443)$' | grep -vE "$LOCALE" | tr '\n' ' ')
  if [[ -n $f ]]; then log "OpenHAB ascolta ancora fuori da 127.0.0.1: $f"; return 1; fi
  if systemctl is-active -q nginx; then log "il nginx di sistema e' ancora acceso"; return 1; fi
  iptables -w -t nat -C PREROUTING -j ARFEA-OH2-PRE 2>/dev/null && iptables -w -C INPUT -j ARFEA-OH2-IN 2>/dev/null \
    || { log "manca il rinvio della 8080"; return 1; }
  f=$(px_prova_fuori)
  if [[ $f == salta ]]; then
    log "prova da fuori non fatta (niente namespace di rete): rinvio controllato solo nelle regole"
  else
    log "prova da fuori, come un telefono in LAN: /rest/sitemaps ${f% *} (200), /rest/things ${f#* } (403)"
    [[ $f == "200 403" ]] || return 1
  fi
  return 0
}

# Il nginx di sistema (il sito di openHABian su 80/443, siti vecchi): OpenHAB e' su
# 127.0.0.1 senza filtro, e un sito che inoltra a localhost:8080 sarebbe una strada
# per la LAN senza filtro. Si spegne, i siti vanno in $NG_BK; il programma nginx
# resta (lo usa il filtro). Se il filtro non va, si rimette com'era.
ng_siti() {  # siti accesi del nginx di sistema, relativi a /etc/nginx
  local f
  for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
    [[ -e $f || -L $f ]] && echo "${f#/etc/nginx/}"
  done
}
ng_acceso() { systemctl is-active -q nginx 2>/dev/null || systemctl is-enabled -q nginx 2>/dev/null; }
ng_rilievo() {  # stampa cosa c'e'; 0 se c'e' un nginx di sistema da togliere
  local s f l cl
  [[ -x /usr/sbin/nginx ]] || return 1
  ng_acceso || [[ -n $(ng_siti) ]] || return 1
  log "nginx di sistema: $(systemctl is-active nginx 2>/dev/null), $(systemctl is-enabled nginx 2>/dev/null): si spegne e i suoi siti si tolgono"
  while read -r s; do
    [[ -n $s ]] || continue
    f=/etc/nginx/$s
    l=$(grep -hoE '^[[:space:]]*(listen|proxy_pass|auth_basic)[[:space:]]+[^;]*' "$f" 2>/dev/null | awk '{$1=$1; print}' | sort -u | paste -sd, - | cut -c1-150)
    log "  sito $s: ${l:-niente listen}"
  done <<<"$(ng_siti)"
  cl=$(cat /var/log/nginx/access.log /var/log/nginx/access.log.1 2>/dev/null | awk '{print $1}' | grep -vE '^(127\.|::1$)' | sort -u | wc -l)
  log "  client nel suo log (ultime due settimane circa): $cl"
  return 0
}
ng_togli() {
  local s
  mkdir -p "$NG_BK"; chmod 700 "$PX_BK"
  if [[ ! -f $NG_BK/stato ]]; then
    printf 'attivo=%s\nabilitato=%s\n' "$(systemctl is-active nginx 2>/dev/null)" "$(systemctl is-enabled nginx 2>/dev/null)" >"$NG_BK/stato"
    ( umask 077; tar czf "$PX_BK/etc-nginx-$(date +%F).tar.gz" -C / etc/nginx 2>/dev/null )
  fi
  systemctl stop nginx >/dev/null 2>&1
  if systemctl is-active -q nginx; then
    echo "MOTIVO|il nginx di sistema non si ferma"; return 1
  fi
  systemctl disable nginx >/dev/null 2>&1
  # disabilitato male (systemd-sysv-install che sbaglia): mascherato, se no riparte all'avvio
  if systemctl is-enabled -q nginx 2>/dev/null; then
    systemctl mask nginx >/dev/null 2>&1 && echo "mascherato=si" >>"$NG_BK/stato"
  fi
  while read -r s; do
    [[ -n $s ]] || continue
    mkdir -p "$NG_BK/$(dirname "$s")"
    mv -f "/etc/nginx/$s" "$NG_BK/$s" && echo "$s" >>"$NG_BK/siti"
  done <<<"$(ng_siti)"
  log "nginx di sistema spento, siti in $NG_BK (copia di /etc/nginx in $PX_BK)"
}
ng_rimetti() {  # dopo un filtro che non va
  local s
  [[ -f $NG_BK/stato ]] || return 0
  while read -r s; do
    [[ -n $s && -e $NG_BK/$s || -L $NG_BK/$s ]] && mv -f "$NG_BK/$s" "/etc/nginx/$s"
  done <"$NG_BK/siti" 2>/dev/null
  grep -qx 'mascherato=si' "$NG_BK/stato" && systemctl unmask nginx >/dev/null 2>&1
  grep -qx 'abilitato=enabled' "$NG_BK/stato" && systemctl enable nginx >/dev/null 2>&1
  grep -qx 'attivo=active' "$NG_BK/stato" && systemctl start nginx >/dev/null 2>&1
  rm -f "$NG_BK/stato" "$NG_BK/siti"
  log "nginx di sistema rimesso com'era"
}
px_indietro() {
  log "rimetto com'era: OpenHAB sulla 8080 per tutti, filtro spento"
  spegni arfea-openhab-proxy-rinvio.timer arfea-openhab-proxy
  [[ -x $PX_RINVIO ]] && "$PX_RINVIO" togli
  [[ -f $PX_BK/openhab2.default ]] && cp -a "$PX_BK/openhab2.default" "$DEF2"
  systemctl restart openhab2
  oh_aspetta "$(oh_porta openhab2)" 900 && log "OpenHAB di nuovo sulla $(oh_porta openhab2)"
  ng_rimetti
}
# Prepara tutto senza riavviare. Esce 0 se c'e' da riavviare, 2 se gia' fatto,
# 1 se non si puo' (il motivo su stdout come "MOTIVO|...").
px_prepara() {
  local nuovo=no
  if ! command -v /usr/sbin/nginx >/dev/null 2>&1; then
    log "nginx non c'e': lo installo (apt)"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -o DPkg::Lock::Timeout=120 nginx >/dev/null 2>&1; then
      # liste dei pacchetti vecchie: si aggiornano e si riprova una volta
      apt-get update -qq >/dev/null 2>&1
      if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -o DPkg::Lock::Timeout=120 nginx >/dev/null 2>&1; then
        echo "MOTIVO|nginx non c'e' e apt non lo installa"; return 1
      fi
    fi
    nuovo=si
    spegni nginx    # il sito di serie sulla 80 non serve
    rm -f /etc/nginx/sites-enabled/default
  fi
  mkdir -p "$PX_DIR" "$PX_BK" /var/lib/arfea-openhab-proxy
  chmod 700 "$PX_BK"
  chown www-data /var/lib/arfea-openhab-proxy 2>/dev/null
  px_conf_testo >"$PX_CONF.nuovo"
  # -t prova anche le porte? No: solo la sintassi. Le porte le prova l'avvio.
  if ! /usr/sbin/nginx -t -q -c "$PX_CONF.nuovo" >/dev/null 2>&1; then
    echo "MOTIVO|nginx non accetta la config: $(/usr/sbin/nginx -t -c "$PX_CONF.nuovo" 2>&1 | grep -m1 emerg | cut -c1-120)"
    rm -f "$PX_CONF.nuovo"; return 1
  fi
  mv -f "$PX_CONF.nuovo" "$PX_CONF"
  if ufw_8080_chiusa; then
    echo "MOTIVO|ufw e' acceso e non apre la 8080 a tutti: col rinvio cambierebbe chi entra, da vedere a mano"; return 1
  fi
  px_rinvio_testo >"$PX_RINVIO"; chmod 755 "$PX_RINVIO"
  if ! "$PX_RINVIO" applica || ! "$PX_RINVIO" togli; then
    echo "MOTIVO|iptables non accetta il rinvio della 8080 (manca il nat nel kernel?)"; return 1
  fi
  px_unit_testo >"$PX_UNIT"; px_timer_scrivi; systemctl daemon-reload
  if [[ -x /usr/sbin/nginx ]] && { ng_acceso || [[ -n $(ng_siti) ]]; }; then
    ng_togli || return 1
  fi
  px_fatto && return 2
  [[ -f $PX_BK/openhab2.default ]] || cp -a "$DEF2" "$PX_BK/openhab2.default"
  def_scrivi OPENHAB_HTTP_ADDRESS 127.0.0.1
  [[ $nuovo == si ]] && log "nginx installato (il servizio nginx di serie resta spento)"
  return 0
}
# Dopo il riavvio di OpenHAB: accende rinvio e filtro, aspetta, prova. 1 se non va
# (gia' rimesso com'era).
px_accendi() {
  local i
  systemctl enable arfea-openhab-proxy arfea-openhab-proxy-rinvio.timer >/dev/null 2>&1
  for i in 1 2 3 4 5 6; do systemctl restart arfea-openhab-proxy >/dev/null 2>&1 && break; sleep 10; done
  systemctl start arfea-openhab-proxy-rinvio.timer >/dev/null 2>&1
  if ! oh_pronto "$OH_PORTA" 900; then
    log "OpenHAB non risponde su sitemap e thing dopo 15 minuti"; px_indietro; return 1
  fi
  # qualche tentativo: appena pronto, un servizio di OpenHAB puo' ancora mancare
  for i in 1 2 3 4 5 6; do
    px_prova && break
    (( i < 6 )) || { px_indietro; return 1; }
    log "riprovo fra 20 secondi ($i/5)"; sleep 20
  done
  command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "OpenHAB su 127.0.0.1:$OH_PORTA, da fuori la 8080 passa dal filtro arfea-openhab-proxy (Redmine #809, #825)"
  return 0
}
px_rilievo() {
  local cl p a
  if ! systemctl list-unit-files openhab2.service 2>/dev/null | grep -q '^openhab2'; then
    echo "SALTA|niente OpenHAB 2 nativo (dalla 3 OpenHAB ha gli utenti; in docker non si tocca)"; return
  fi
  oh2_acceso || { echo "SALTA|openhab2 c'e' ma e' spento: non lo tocco"; return; }
  p=$(oh_porta openhab2)
  [[ $p == "$OH_PORTA" ]] || { echo "SALTA|OpenHAB 2 sulla $p, non sulla $OH_PORTA: da vedere a mano"; return; }
  if px_fatto && systemctl is-active -q arfea-openhab-proxy && ! ng_acceso; then
    echo "FATTO|OpenHAB su 127.0.0.1:$OH_PORTA, da fuori la 8080 passa dal filtro"; return
  fi
  a=$(def_val OPENHAB_HTTP_ADDRESS)
  log "OpenHAB 2 ascolta su ${a:-0.0.0.0}:$p, senza password"
  if command -v /usr/sbin/nginx >/dev/null 2>&1; then
    log "nginx $(/usr/sbin/nginx -v 2>&1 | sed 's/.*nginx\///'), realip: $(/usr/sbin/nginx -V 2>&1 | grep -q with-http_realip_module && echo si || echo NO)"
    ng_rilievo
  else
    log "nginx non c'e': va installato (apt install nginx)"
  fi
  cl=$(ss -Htn state established "( sport = :$p )" 2>/dev/null | awk '{print $4}' | sed 's/:[0-9]*$//; s/^\[//; s/\]$//; s/^::ffff://' | grep -vE '^(127\.|::1$)' | sort -u | tr '\n' ' ')
  log "client sulla $p adesso: ${cl:-nessuno} (dopo, dalla LAN, solo l'uso)"
  echo "DAFARE|OpenHAB su 127.0.0.1:$OH_PORTA, la 8080 da fuori passa dal filtro (riavvio di OpenHAB)"
}
nginx_parte() {
  local r
  if [[ $MODE == togli ]]; then
    [[ -f $PX_UNIT || -f $PX_BK/openhab2.default || -f $NG_BK/stato ]] || esito "a posto" "niente da togliere"
    oh2_acceso || esito "errore" "openhab2 e' spento: non lo riaccendo, da vedere a mano"
    px_indietro
    rm -f "$PX_UNIT" "$PX_TIMER" "${PX_TIMER%.timer}.service" "$PX_RINVIO" "$PX_CONF"
    rm -f "$PX_BK/openhab2.default"; systemctl daemon-reload
    command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "filtro di OpenHAB tolto a mano (Redmine #825)"
    esito "tolto" "OpenHAB di nuovo sulla 8080 per tutti, filtro tolto, nginx di sistema com'era"
  fi
  r=$(px_rilievo); grep -v '^\(SALTA\|FATTO\|DAFARE\)|' <<<"$r"
  case $(tail -1 <<<"$r" | cut -d'|' -f1) in
    SALTA) esito "saltato" "$(tail -1 <<<"$r" | cut -d'|' -f2-)" ;;
    FATTO) esito "a posto" "$(tail -1 <<<"$r" | cut -d'|' -f2-)" ;;
  esac
  [[ $MODE == applica ]] || esito "da fare" "$(tail -1 <<<"$r" | cut -d'|' -f2-)"
  r=$(px_prepara); local rc=$?; grep -v '^MOTIVO|' <<<"$r" | grep .
  (( rc == 1 )) && esito "errore" "$(grep '^MOTIVO|' <<<"$r" | cut -d'|' -f2-): niente cambiato"
  log "riavvio openhab2 (qualche minuto fermo)..."
  systemctl restart openhab2
  px_accendi || esito "errore" "il filtro non va: rimesso com'era (OpenHAB sulla 8080 per tutti)"
  esito "fatto" "OpenHAB su 127.0.0.1:$OH_PORTA, la 8080 da fuori passa dal filtro"
}

# --------------------------------------------------------------------------- firewall
FW_BIN=/usr/local/sbin/arfea-firewall-oh2
FW_PORTE=/etc/arfea/firewall-oh2.porte
FW_UNIT=/etc/systemd/system/arfea-firewall-oh2.service
FW_TIMER=/etc/systemd/system/arfea-firewall-oh2.timer
FW_FISSE="139 445 1470 5007 8101 8443 9001"
# Node-RED (1880) si chiude solo se non c'e' la dashboard: su un impianto il
# cliente la usa dalla LAN.
nr_dashboard() {
  find /home /root /opt /usr/lib/node_modules /usr/local/lib/node_modules -maxdepth 4 -type d \
       -name node-red-dashboard 2>/dev/null | head -1
}
fw_porte() {  # le fisse, Node-RED senza dashboard, le porte di ser2net se c'e' ancora
  { tr ' ' '\n' <<<"$FW_FISSE"
    [[ -z $(nr_dashboard) ]] && echo 1880
    grep -hoE '^[[:space:]]*[0-9]+:' /etc/ser2net.conf 2>/dev/null | tr -dc '0-9\n'
    grep -hoE 'accepter:[^#]*,[[:space:]]*[0-9]+' /etc/ser2net.yaml 2>/dev/null | grep -oE '[0-9]+$'
  } | grep . | sort -un | head -15 | paste -sd, -
}
fw_bin_testo() {
  cat <<'BIN'
#!/bin/bash
# ARFEA (Redmine #808): porte di servizio chiuse alla LAN sulle centraline con
# OpenHAB 2 nativo. Scritto da sicurezza-oh2.sh.
# uso: applica | controlla | togli | ritorno (togli e spegne servizio e timer: e' il
# ritorno indietro armato all'applicazione, se nessuno conferma)
# Porte in /etc/arfea/firewall-oh2.porte (separate da virgola, massimo 15).
set -u
P=$(tr -dc '0-9,' </etc/arfea/firewall-oh2.porte 2>/dev/null)
regole() {
  echo "*filter"
  echo ":ARFEA-OH2 - [0:0]"
  echo "-A ARFEA-OH2 -i lo -j RETURN"
  echo "-A ARFEA-OH2 -i tun+ -j RETURN"
  echo "-A ARFEA-OH2 -i tap+ -j RETURN"
  [[ -n $P ]] && echo "-A ARFEA-OH2 -p tcp -m multiport --dports $P -j REJECT --reject-with tcp-reset"
  echo "-A ARFEA-OH2 -j RETURN"
  echo "COMMIT"
}
attese() { [[ -n $P ]] && echo 5 || echo 4; }
if [[ ${1:-} == ritorno ]]; then
  systemctl stop arfea-firewall-oh2.timer arfea-firewall-oh2.service >/dev/null 2>&1
  systemctl disable arfea-firewall-oh2.timer arfea-firewall-oh2.service >/dev/null 2>&1
  logger -t arfea-sicurezza "firewall: nessuna conferma, tolto (ritorno indietro)" 2>/dev/null
  set -- togli
fi
for ipt in iptables ip6tables; do
  command -v $ipt >/dev/null 2>&1 || continue
  case ${1:-applica} in
    applica)
      regole | ${ipt}-restore -n || exit 1
      $ipt -w -C INPUT -j ARFEA-OH2 2>/dev/null || $ipt -w -I INPUT 1 -j ARFEA-OH2 ;;
    controlla)
      n=$($ipt -w -S ARFEA-OH2 2>/dev/null | grep -c '^-A')
      if [[ $n != $(attese) ]] || ! $ipt -w -C INPUT -j ARFEA-OH2 2>/dev/null; then
        regole | ${ipt}-restore -n
        $ipt -w -C INPUT -j ARFEA-OH2 2>/dev/null || $ipt -w -I INPUT 1 -j ARFEA-OH2
        logger -t arfea-sicurezza "firewall: catena ARFEA-OH2 rimessa ($ipt)" 2>/dev/null
      fi ;;
    togli)
      while $ipt -w -D INPUT -j ARFEA-OH2 2>/dev/null; do :; done
      $ipt -w -F ARFEA-OH2 2>/dev/null; $ipt -w -X ARFEA-OH2 2>/dev/null ;;
  esac
done
exit 0
BIN
}
fw_attivo() { iptables -w -C INPUT -j ARFEA-OH2 2>/dev/null; }
firewall_parte() {
  local porte aperte
  if [[ $MODE != togli && $MODE != conferma ]]; then
    con_controller && esito "saltato" "c'e' il controller: il firewall e' il suo"
    oh2_acceso || esito "saltato" "niente OpenHAB 2 nativo acceso"
  fi
  porte=$(fw_porte)
  [[ -n $(nr_dashboard) ]] && log "Node-RED con la dashboard: la 1880 resta aperta alla LAN"
  aperte=$(ss -Hltn 2>/dev/null | awk '{print $4}' | grep -vE "$LOCALE" | sed 's/.*://' | sort -un | grep -xE "$(tr ',' '|' <<<"$porte")" | paste -sd, -)
  case $MODE in
    conferma)
      systemctl stop arfea-firewall-oh2-ritorno.timer >/dev/null 2>&1
      systemctl reset-failed arfea-firewall-oh2-ritorno.timer arfea-firewall-oh2-ritorno.service >/dev/null 2>&1
      fw_attivo || esito "errore" "da confermare, ma la catena non c'e' piu' (ritorno gia' scattato?)"
      esito "confermato" "firewall fisso: porte $porte chiuse alla LAN" ;;
    togli)
      spegni arfea-firewall-oh2.timer arfea-firewall-oh2.service
      [[ -x $FW_BIN ]] && "$FW_BIN" togli
      rm -f "$FW_UNIT" "$FW_TIMER" "${FW_TIMER%.timer}-controlla.service" "$FW_BIN" "$FW_PORTE"; systemctl daemon-reload
      esito "tolto" "firewall ARFEA-OH2 tolto" ;;
  esac
  log "porte da chiudere alla LAN: $porte (in ascolto adesso fuori da localhost: ${aperte:-nessuna})"
  if fw_attivo && [[ $(tr -dc '0-9,' <"$FW_PORTE" 2>/dev/null) == "$porte" ]] && systemctl is-enabled -q arfea-firewall-oh2.service 2>/dev/null; then
    esito "a posto" "porte $porte chiuse alla LAN"
  fi
  [[ $MODE == applica ]] || esito "da fare" "chiudere alla LAN $porte"
  command -v iptables-restore >/dev/null 2>&1 || esito "errore" "manca iptables-restore"
  mkdir -p /etc/arfea
  echo "$porte" >"$FW_PORTE"
  fw_bin_testo >"$FW_BIN"; chmod 755 "$FW_BIN"
  printf '%s\n' "# ARFEA (Redmine #808), scritto da sicurezza-oh2.sh" "[Unit]" \
    "Description=ARFEA: porte di servizio chiuse alla LAN (Redmine #808)" \
    "Wants=network-pre.target" "Before=network-pre.target" "DefaultDependencies=no" "After=local-fs.target" \
    "[Service]" "Type=oneshot" "RemainAfterExit=yes" "ExecStart=$FW_BIN applica" \
    "[Install]" "WantedBy=multi-user.target" >"$FW_UNIT"
  printf '%s\n' "[Unit]" "Description=ARFEA: controllo del firewall (Redmine #808)" \
    "[Service]" "Type=oneshot" "ExecStart=$FW_BIN controlla" >"${FW_TIMER%.timer}-controlla.service"
  printf '%s\n' "[Unit]" "Description=ARFEA: controllo del firewall ogni 10 minuti (Redmine #808)" \
    "[Timer]" "OnBootSec=2min" "OnUnitActiveSec=10min" "Unit=arfea-firewall-oh2-controlla.service" \
    "[Install]" "WantedBy=timers.target" >"$FW_TIMER"
  systemctl daemon-reload
  # Ritorno indietro armato PRIMA di applicare
  systemctl stop arfea-firewall-oh2-ritorno.timer >/dev/null 2>&1
  systemctl reset-failed arfea-firewall-oh2-ritorno.timer arfea-firewall-oh2-ritorno.service >/dev/null 2>&1
  systemd-run --on-active="${ARFEA_FW_RITORNO:-300}" --unit arfea-firewall-oh2-ritorno "$FW_BIN" ritorno >/dev/null 2>&1 \
    || esito "errore" "non riesco ad armare il ritorno indietro (systemd-run): niente cambiato"
  if ! "$FW_BIN" applica; then
    "$FW_BIN" togli; systemctl stop arfea-firewall-oh2-ritorno.timer >/dev/null 2>&1
    esito "errore" "iptables non accetta le regole: niente cambiato"
  fi
  systemctl enable arfea-firewall-oh2.service arfea-firewall-oh2.timer >/dev/null 2>&1
  systemctl start arfea-firewall-oh2.timer >/dev/null 2>&1
  command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "firewall: porte $porte chiuse alla LAN (Redmine #808), da confermare entro 5 minuti"
  esito "da confermare" "porte $porte chiuse alla LAN; se nessuno conferma entro 5 minuti si toglie"
}

# --------------------------------------------------------------------------- pacchetto
# log4j e nginx con un solo riavvio di OpenHAB, poi il firewall.
esito_campo() { grep '^ESITO|' <<<"$1" | tail -1 | cut -d'|' -f"$(( $2 + 1 ))"; }
pacchetto() {
  local fatti=() out oh n_log4j r rc fw px px_nota px_ok=no fissati=()
  echo "   [log4j]"
  out=$(log4j_py trova "${OH_RADICI[@]}" -- "${ALTRE_RADICI[@]}")
  oh=$(grep '^OH|' <<<"$out"); n_log4j=$(grep -c . <<<"$oh")
  [[ -n $oh ]] && while IFS='|' read -r _ f ver; do log "OpenHAB: log4j $ver con JndiLookup in $f"; done <<<"$oh"
  grep '^ALTRO|' <<<"$out" | while IFS='|' read -r _ f ver; do log "ALTRO PROGRAMMA (non lo tocco): log4j $ver con JndiLookup in $f"; done
  (( n_log4j > 0 )) || log "OpenHAB senza log4j vulnerabile"
  echo "   [nginx]"
  r=$(px_rilievo); grep -v '^\(SALTA\|FATTO\|DAFARE\)|' <<<"$r"
  px=$(tail -1 <<<"$r" | cut -d'|' -f1); px_nota=$(tail -1 <<<"$r" | cut -d'|' -f2-)
  log "$px_nota"
  echo "   [firewall]"
  r=$(MODE=rilievo firewall_parte); grep -v '^ESITO|' <<<"$r"
  fw=$(esito_campo "$r" 2)
  if [[ $MODE != applica ]]; then
    local da=()
    (( n_log4j > 0 )) && da+=("log4j ($n_log4j file)")
    [[ $px == DAFARE ]] && da+=("nginx")
    [[ $(esito_campo "$r" 1) == "da fare" ]] && da+=("firewall")
    if [[ ${#da[@]} -eq 0 && $px == SALTA && $(esito_campo "$r" 1) == saltato ]]; then
      esito "saltato" "niente OpenHAB 2 nativo acceso: ${px_nota}"
    fi
    [[ ${#da[@]} -gt 0 ]] || esito "a posto" "log4j, nginx ($px_nota) e firewall gia' a posto"
    esito "da fare" "${da[*]}$( (( n_log4j > 0 )) || [[ $px == DAFARE ]] && echo '; un riavvio di OpenHAB')"
  fi

  # 1. log4j, senza riavvio
  if (( n_log4j > 0 )); then
    r=$(log4j_py correggi "${OH_RADICI[@]}" -- "${ALTRE_RADICI[@]}")
    if grep -q '^ERRORE|' <<<"$r"; then
      grep '^ERRORE|' <<<"$r" | while IFS='|' read -r _ f e; do log "ERRORE su $f: $e"; done
      esito "errore" "log4j: jar non corretti (originali in $BACKUP): niente riavviato, nginx e firewall non fatti"
    fi
    mapfile -t fissati < <(grep '^FATTO|' <<<"$r" | cut -d'|' -f2)
    for f in "${fissati[@]}"; do log "corretto $f"; done
    command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "log4j: JndiLookup tolta da $n_log4j jar di OpenHAB (Redmine #806)"
    fatti+=("log4j")
  fi
  # 2. nginx, senza riavvio
  if [[ $px == DAFARE ]]; then
    r=$(px_prepara); rc=$?; grep -v '^MOTIVO|' <<<"$r" | grep .
    if (( rc == 0 )); then px_ok=prep
    elif (( rc == 1 )); then log "nginx NON fatto: $(grep '^MOTIVO|' <<<"$r" | cut -d'|' -f2-)"; fi
  fi
  # 3. un solo riavvio: openhab2 col proxy, poi gli altri OpenHAB dei file corretti
  local altri=("${fissati[@]}")
  if [[ $px_ok == prep ]]; then
    log "riavvio openhab2 (qualche minuto fermo)..."
    systemctl restart openhab2
    if px_accendi; then fatti+=("nginx"); px_ok=si; else log "nginx: il filtro non va, rimesso com'era"; px_ok=no; fi
    mapfile -t altri < <(for f in "${fissati[@]}"; do [[ $(proprietario "$f") == svc:openhab2 ]] || echo "$f"; done)
  fi
  if [[ ${#altri[@]} -gt 0 ]]; then
    printf '%s\n' "${altri[@]}" | oh_riavvia || esito "errore" "log4j corretto, ma OpenHAB non torna su (originali in $BACKUP)"
  fi
  if (( n_log4j > 0 )) && log4j_py trova "${OH_RADICI[@]}" -- | grep -q '^OH|'; then
    esito "errore" "OpenHAB riavviato, ma un jar ha ancora JndiLookup"
  fi
  # 4. firewall
  r=$(MODE=applica firewall_parte); grep -v '^ESITO|' <<<"$r"
  fw=$(esito_campo "$r" 1)
  if [[ $fw == errore ]]; then esito "errore" "${fatti[*]:+fatti: ${fatti[*]}; }firewall: $(esito_campo "$r" 2)"; fi
  [[ $fw == "da confermare" ]] && fatti+=("firewall")
  [[ $fw == saltato ]] && log "firewall: $(esito_campo "$r" 2)"
  if [[ $px == DAFARE && $px_ok != si ]]; then
    esito "$([[ $fw == "da confermare" ]] && echo "da confermare" || echo "in parte")" "fatti: ${fatti[*]:-niente}; nginx NON fatto"
  fi
  [[ $fw == "da confermare" ]] && esito "da confermare" "fatti: ${fatti[*]}"
  esito "fatto" "fatti: ${fatti[*]:-niente, era tutto a posto}"
}

case "$CMD" in
  pacchetto) pacchetto ;;
  log4j) log4j "$@" ;;
  nginx) nginx_parte "$@" ;;
  firewall) firewall_parte ;;
  *) echo "uso: $0 pacchetto|log4j|nginx|firewall rilievo|applica (nginx e firewall anche togli)"; esito "errore" "comando sconosciuto" ;;
esac
