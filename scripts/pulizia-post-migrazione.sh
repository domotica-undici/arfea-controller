#!/bin/bash
###############################################################################
# Pulizia di una centralina dopo la migrazione al controller, quando l'impianto
# e' confermato in esercizio. Gira sulla centralina, da root.
#
#   sudo bash pulizia-post-migrazione.sh              # prova a vuoto: dice cosa toglierebbe
#   sudo bash pulizia-post-migrazione.sh --apply      # toglie davvero
#   sudo bash pulizia-post-migrazione.sh --apply --nativo --pacchetti --undici-nativo
#
# Dal PC (o dallo Script Hub), su piu' centraline: lo script si manda da solo via
# ssh a ognuna, con le stesse opzioni; una centralina che non risponde non ferma le altre.
#   ./scripts/pulizia-post-migrazione.sh --centralina <alias> --centralina <alias> [--apply] [...]
#
# A fine aggiornamento lo lancia il controller, nell'unita' transitoria arfea-pulizia
# (journalctl -u arfea-pulizia): dopo quello di versione (dal 1.8.27, Redmine #542) e
# dopo quello del controller stesso (dal 1.9.17, Redmine #1363), che tiene la cache di
# build ancora valida: con lei la build dell'aggiornamento dopo dura pochi secondi.
#   bash pulizia-post-migrazione.sh --apply --dopo-aggiornamento [--tieni-cache]
# Aspetta fino a 30 minuti che OpenHAB sia sano e che non ci siano backup o
# aggiornamenti in corso, poi fa solo la manutenzione: niente backup pre-migrazione
# (la strada per tornare indietro dalla migrazione), execpipe e repository NodeSource,
# che restano alla pulizia a mano. Non si combina con --nativo, --pacchetti, --undici-nativo.
#
# Toglie:
#   - i backup pre-migrazione /opt/docker_store-backup-*.tar.gz;
#   - con OpenHAB sano, le copie tar dell'userdata che l'immagine OpenHAB scrive in
#     userdata/backup a ogni cambio di versione (300-620 MB);
#   - le immagini docker che nessun container usa e che arfea.yml non nomina
#     (restano arfea-controller e python:3.11-slim, che serve al rebuild OTA) e la
#     cache di build del controller;
#   - sorgenti (/usr/src/linux-*) e initrd (/boot) di kernel non piu' installati
#     che nessun pacchetto possiede, cache di root e degli utenti;
#   - la vecchia "execpipe" (/opt/mypipe: esegue da root quello che ci si scrive)
#     se nessun container la monta piu';
#   - cache apt, journal oltre 200 MB (e un tetto fisso di 200 MB, se nessuno ne
#     ha messo uno), log ruotati (non la storia di apt e dpkg);
#   - il repository apt di NodeSource quando nodejs non c'e' (o se ne va con --pacchetti);
#   - con --nativo, solo col container openhab sano: OpenHAB/HABApp/frontail nativi,
#     2.x compreso (pacchetti senza purge, cartelle, conffile rimasti, unita'), il
#     repository apt di OpenHAB con la sua chiave, openHABian (/opt/openhabian,
#     openhabian-config, /etc/openhabian.conf, il .bash_profile che al login da'
#     "openhab3_is_installed: command not found") e i mount /srv/openhab*. Alla
#     fine controlla che non resti niente. Dopo, tornare al nativo non e' piu'
#     possibile. Senza --nativo dice cosa resta del nativo. Poi l'utente e il gruppo
#     openhab dell'host a 9001:9001 come nel container (Redmine #869). Con il nativo
#     anche cio' che sta fuori dalle sue cartelle: le righe del cron che ci entrano
#     (crontab degli utenti, /etc/crontab, /etc/cron.d; copia in /root, Redmine #846),
#     di frontail /opt/frontail, i link di npm, l'utente e il gruppo, poi
#     /usr/lib/node_modules se nodejs non c'e', e il riquadro "openHAB Log Viewer"
#     nella UI di OpenHAB: righe di runtime.cfg e proprieta' salvate, tolte dalla
#     console Karaf (Redmine #608);
#   - con --pacchetti: i pacchetti che al controller non servono, ognuno solo se
#     la sua condizione regge (OpenJDK se niente di nativo usa Java, linux-firmware
#     col kernel Hardkernel 4.9 senza wifi/BT, nemmeno una chiavetta ancora CD-ROM,
#     nodejs, samba, ModemManager senza modem, compilatori senza dkms, nginx
#     spento), con le dipendenze rimaste orfane; usb-modeswitch resta sempre. Se
#     apt volesse togliere anche altro, la rimozione non parte;
#   - con --undici-nativo, solo se il container deasy gira ed e' sano: Undici
#     nativo (lighttpd, PHP, RXTX, Java Zulu, /opt/undici,
#     /etc/undici, /var/www, undici.service, i dati della vecchia MariaDB in
#     container rimasti fuori da deasy, i volumi docker e /var/lib/mysql delle
#     MariaDB di prima, la copia del kit in /root/deasy-kit);
#   - con --pacchetti o --undici-nativo, se niente sull'host usa Java: la Java
#     scompattata a mano (/opt/jdk di openHABian o di Undici, una JDK sciolta in
#     /usr/lib/jvm, /root/zulu*), con le sue alternative.
# Segnala, senza toccarla, una coda di posta di exim4 grande, col comando per toglierla.
# Non tocca: in /root i dump del database di deasy (che il backup del controller
# esclude) e gli archivi di Undici; deasy in docker con la sua Zulu (il kit si
# copia da li'), i backup del controller, i volumi docker di servizi in uso. Non
# parte durante un backup, un aggiornamento di versione o del controller.
###############################################################################
set -u

APPLY=false; NATIVO=false; PACCHETTI=false; UNDICI=false; DOPO=false; TIENI_CACHE=false; HOSTS=(); FWD=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=true; FWD+=(--apply) ;;
    --dopo-aggiornamento) DOPO=true; FWD+=(--dopo-aggiornamento) ;;
    --tieni-cache) TIENI_CACHE=true; FWD+=(--tieni-cache) ;;
    --nativo) NATIVO=true; FWD+=(--nativo) ;;
    --pacchetti) PACCHETTI=true; FWD+=(--pacchetti) ;;
    --undici-nativo) UNDICI=true; FWD+=(--undici-nativo) ;;
    --centralina) [[ -n "${2:-}" ]] || { echo "--centralina vuole l'alias ssh"; exit 1; }; HOSTS+=("$2"); shift ;;
    *) echo "opzione sconosciuta: $1"; exit 1 ;;
  esac
  shift
done
if $DOPO && { $NATIVO || $PACCHETTI || $UNDICI; }; then
  echo "--dopo-aggiornamento non si combina con --nativo, --pacchetti, --undici-nativo"; exit 1
fi

# Dal PC: lo script va a ogni centralina via ssh, con le stesse opzioni
if [[ ${#HOSTS[@]} -gt 0 ]]; then
  [[ -f "$0" ]] || { echo "--centralina si usa lanciando il file, non via bash -s"; exit 1; }
  rc=0
  for h in "${HOSTS[@]}"; do
    echo "=================== $h"
    if ! ssh -o BatchMode=yes -o ConnectTimeout=15 "$h" "sudo bash -s -- ${FWD[*]:-}" < "$0"; then
      echo "$h: non raggiungibile o errore"; rc=1
    fi
  done
  exit $rc
fi

# Tutto dentro main: con "bash -s" lo script arriva da stdin, e bash lo deve
# leggere intero prima che un comando (apt, docker) possa consumarne un pezzo
main() {
[[ $EUID -eq 0 ]] || { echo "va lanciato da root (o dal PC con --centralina)"; exit 1; }
$APPLY || echo "PROVA A VUOTO: niente viene tolto (--apply per farlo)"

run() { if $APPLY; then "$@"; fi; }
# Header con la chiave del controller per curl -K (fuori dalla riga di comando).
# Dal 1.9.0 il controller la vuole anche da 127.0.0.1 (Redmine #765); uno piu'
# vecchio ignora l'header.
ctrl_auth() {
  local k
  k=$(sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' /opt/docker_store/arfea-controller/config/arfea.yml 2>/dev/null \
      | head -n1 | sed -e 's/[[:space:]]#.*$//' -e "s/^[\"']//" -e "s/[\"'][[:space:]]*\$//" -e 's/[[:space:]]*$//') || k=""
  printf 'header = "X-API-Key: %s"\n' "$k"
}
state_of() {
  curl -K <(ctrl_auth) -s -m 10 "http://127.0.0.1:8888/api/$1" </dev/null \
    | python3 -c "import json,sys; print(json.load(sys.stdin).get('state',''))" 2>/dev/null
}
installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
# un servizio (attivo o abilitato) che nella riga di avvio nomina $1 (regex)
unit_uses() {
  local u
  for u in $( { systemctl list-units --type=service --state=running --no-legend --plain
                systemctl list-unit-files --type=service --state=enabled --no-legend; } </dev/null \
              | awk '{print $1}' | sort -u); do
    systemctl show -p ExecStart --value "$u" </dev/null 2>/dev/null | grep -qE "$1" && { echo "$u"; return 0; }
  done
  return 1
}
size_of() { du -sh "$1" 2>/dev/null | cut -f1; }
# un processo dell'host (non di un container: hanno un altro mount namespace, e i
# loro percorsi sono quelli interni) il cui eseguibile sta sotto $1, oppure il cui
# nome e' esattamente $2 (regex)
host_ns=$(readlink /proc/1/ns/mnt)
host_proc() {
  local p e
  for p in /proc/[0-9]*; do
    [[ "$(readlink "$p/ns/mnt" 2>/dev/null)" == "$host_ns" ]] || continue
    e=$(readlink "$p/exe" 2>/dev/null) || continue
    [[ -n "$1" && "$e" == "$1"/* ]] && return 0
    [[ -n "${2:-}" ]] && grep -qxE "$2" "$p/comm" 2>/dev/null && return 0
  done
  return 1
}
# un container (anche fermo) che monta $1 o qualcosa sotto
mounted_by_container() {
  docker ps -aq </dev/null | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' 2>/dev/null \
    | grep -qE "^$1(/|$)"
}
# i database in una cartella dati di MariaDB/MySQL (senza quelli di sistema)
dbs_in() {
  find "$1" -mindepth 1 -maxdepth 1 -type d ! -name mysql ! -name performance_schema \
    ! -name sys ! -name '#*' -printf '%f ' 2>/dev/null
}
# toglie dalle alternative di Debian quelle che puntano dentro $1
drop_alternatives() {
  local n a
  for n in $(ls /var/lib/dpkg/alternatives 2>/dev/null); do
    for a in $(update-alternatives --query "$n" 2>/dev/null | awk '/^Alternative: /{print $2}'); do
      [[ "$a" == "$1" || "$a" == "$1"/* ]] && update-alternatives --remove "$n" "$a" >/dev/null 2>&1
    done
  done
  return 0
}
# un processo dell'host (come host_proc) la cui riga di comando corrisponde a $1 (regex)
host_cmd() {
  local p a=()
  for p in /proc/[0-9]*; do
    [[ "$(readlink "$p/ns/mnt" 2>/dev/null)" == "$host_ns" ]] || continue
    mapfile -d '' -t a 2>/dev/null <"$p/cmdline" || continue
    [[ "${a[*]}" =~ $1 ]] && return 0
  done
  return 1
}
apt_sources() { ls -d /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null; }
# Toglie i repository apt il cui URL corrisponde a $1 (regex): un file che ha solo loro
# si toglie, in uno misto le righe si commentano (un .sources misto resta). Con loro la
# chiave signed-by, se nessun pacchetto la possiede e nessun'altra sorgente la usa
drop_repo() {
  local re="$1" f k keys=() gone=()
  for f in $(apt_sources); do
    grep -qE "^[^#]*($re)" "$f" || continue
    if [[ "$f" == *.sources ]]; then
      if grep -E '^URIs:' "$f" | grep -qvE "$re"; then echo "repository apt: $f resta, ha anche altre sorgenti"; continue; fi
      keys+=($(awk '$1 == "Signed-By:" && $2 ~ /^\// {print $2}' "$f"))
      gone+=("$f"); echo "repository apt: $f"; run rm -f "$f"
    else
      keys+=($(grep -E "^[^#]*($re)" "$f" | grep -oE 'signed-by=[^] ]+' | cut -d= -f2))
      if [[ "$f" != /etc/apt/sources.list ]] && ! grep -E '^[[:space:]]*deb' "$f" | grep -qvE "$re"; then
        gone+=("$f"); echo "repository apt: $f"; run rm -f "$f"
      else
        echo "repository apt: righe commentate in $f: $(grep -E "^[^#]*($re)" "$f" | tr '\n' ' ')"
        run sed -i -E "\%^[^#]*($re)%s%^%# pulizia-post-migrazione: %" "$f"
      fi
    fi
  done
  for k in $(printf '%s\n' "${keys[@]}" | sort -u); do
    [[ -f "$k" ]] && ! dpkg -S "$k" >/dev/null 2>&1 || continue
    apt_sources | grep -vxF -f <(printf '%s\n' "${gone[@]}") | xargs -r cat 2>/dev/null \
      | grep -v '^[[:space:]]*#' | grep -vE "$re" | grep -qF "$k" && continue
    echo "repository apt: chiave $k"; run rm -f "$k"
  done
}

before=$(df -h / | tail -1 | awk '{print $5" ("$4" liberi)"}')

# Mai durante un backup (ferma i container), un aggiornamento di versione o del
# controller (il rebuild gira in arfea-selfupdate e usa la cache di build): il motivo
busy() {
  case "$(state_of backup/status)" in idle|completed|failed|"") ;; *) echo "backup in corso"; return 0 ;; esac
  case "$(state_of system/releases/status)" in idle|completed|failed|rolled_back|done|"") ;; *) echo "aggiornamento in corso"; return 0 ;; esac
  case "$(state_of system/update/status)" in idle|completed|failed|"") ;; *) echo "aggiornamento del controller in corso"; return 0 ;; esac
  if systemctl is-active --quiet arfea-selfupdate 2>/dev/null || systemctl is-active --quiet arfea-controller-guard 2>/dev/null; then
    echo "rebuild del controller in corso"; return 0
  fi
  return 1
}
UB=/opt/docker_store/openhab/userdata/backup
oh_health() { docker inspect -f '{{.State.Health.Status}}' openhab 2>/dev/null </dev/null; }
# Dopo un aggiornamento OpenHAB puo' essere ancora in avvio (la recreate lo aspetta al
# massimo 10 minuti) e le copie dell'userdata si tolgono solo con OpenHAB sano: si
# aspetta lui, e che finisca un backup o un aggiornamento partito nel frattempo
if $DOPO; then
  for ((i = 0; i < 60; i++)); do
    if ! busy >/dev/null && { ! compgen -G "$UB/*.tar" >/dev/null || [[ "$(oh_health)" == healthy ]]; }; then break; fi
    sleep 30
  done
fi
if why=$(busy); then echo "$why: riprova quando ha finito"; exit 0; fi

# 1. Backup pre-migrazione di /opt/docker_store: dopo un aggiornamento resta, si toglie
#    solo a mano a impianto confermato in esercizio
for f in /opt/docker_store-backup-*.tar.gz; do
  [[ -f "$f" ]] || continue
  if $DOPO; then echo "backup pre-migrazione: $f ($(size_of "$f")) resta, si toglie a mano"; continue; fi
  echo "backup pre-migrazione: $f ($(size_of "$f"))"
  run rm -f "$f"
done

# 1b. La copia tar dell'userdata che l'immagine OpenHAB scrive a ogni cambio di
#     versione (300-620 MB sulle C4): con OpenHAB sano non serve piu', e il
#     controller fa un backup suo prima di ogni aggiornamento (Redmine #366)
if compgen -G "$UB/*.tar" >/dev/null; then
  if [[ "$(oh_health)" == healthy ]]; then
    for f in "$UB"/*.tar; do
      echo "copia dell'userdata di OpenHAB: $f ($(size_of "$f"))"
      run rm -f "$f"
    done
  else
    echo "copie dell'userdata di OpenHAB in $UB: restano, il container openhab non e' sano"
  fi
fi

# 2. OpenHAB nativo (2.x e successivi) e openHABian, con --nativo e solo col container
#    openhab sano. I pacchetti si tolgono senza purge: il purge cancella l'utente
#    openhab, che su openHABian possiede /opt e /srv. I conffile rimasti, il
#    repository apt e la sua chiave si tolgono a mano. Alla fine si controlla che non
#    resti niente; senza --nativo si dice cosa c'e' ancora
OH_REPO='openhab\.jfrog\.io|bintray\.com/openhab'
OH_PROC='openhab\.home=|/usr/share/openhab2?/|/opt/habapp/bin/|frontail'
OH_PATHS=(/etc/openhab /etc/openhab2 /var/lib/openhab /var/lib/openhab2 /usr/share/openhab /usr/share/openhab2
          /var/log/openhab /var/log/openhab2 /opt/habapp /etc/default/openhab /etc/default/openhab2 /etc/openhab-cli
          /etc/profile.d/openhab*.sh* /etc/systemd/system/habapp.service /etc/systemd/system/frontail.service
          /etc/systemd/system/openhab.service /etc/systemd/system/openhab2.service
          /etc/systemd/system/openhab.service.d /etc/systemd/system/openhab2.service.d
          /root/.firemotd-cache /home/*/.firemotd-cache)
# openHABian con OpenHAB 2 monta le cartelle sotto /srv/openhab2-* con righe bind in
# /etc/fstab: lasciate li', al riavvio systemd ricrea le cartelle vuote (Redmine #1126).
# Solo le righe che partono da una cartella del nativo
OH_FSTAB='^[[:space:]]*/(etc|usr/share|var/lib|var/log)/openhab2?(/[^[:space:]]*)?[[:space:]]+/srv/openhab[^[:space:]]*[[:space:]]'
OHB_PATHS=(/opt/openhabian /usr/local/bin/openhabian-config /etc/openhabian.conf* /opt/openHABian-install-*)
# copia dell'init di raspi-config: all'avvio mette il governor della CPU a ondemand
OHB_INIT=/etc/init.d/openhabian-config
init_on() { compgen -G '/etc/rc[S0-6].d/S[0-9]*openhabian-config' >/dev/null; }
# il ~/.bash_profile di openHABian: carica /opt/openhabian e al login stampa il logo con
# gli errori "openhab3_is_installed: command not found" e version.properties (Redmine #399)
ohb_logins() { grep -lsF /opt/openhabian /root/.bash_profile /home/*/.bash_profile /etc/skel/.bash_profile; return 0; }
# chi nomina ancora openHABian, oltre ai file che questa pulizia toglie o rinomina
ohb_users() {
  grep -rlsIE '/opt/openhabian|openhabian-config' /etc /usr/local/bin /usr/local/sbin /var/spool/cron \
      /root/.bashrc /root/.profile /root/.bash_login /root/.bash_aliases \
      /home/*/.bashrc /home/*/.profile /home/*/.bash_login /home/*/.bash_aliases \
    | grep -vE '^/etc/(openhabian\.conf|init\.d/openhabian-config$|profile\.d/openhab|skel/\.bash_profile$)|\.disabled-arfea$' \
    | tr '\n' ' '
}
oh_pkgs() {
  dpkg-query -W -f='${Package} ${Status}\n' 'openhab*' 2>/dev/null \
    | awk '$4 != "not-installed" && $4 != "config-files" {print $1}'
}
# cio' che resta dell'OpenHAB nativo e di openHABian, una voce per riga
nat_core() {
  local p
  dpkg-query -W -f='${Package} ${Status} ${Version}\n' 'openhab*' 2>/dev/null \
    | awk '$4 != "not-installed" && $4 != "config-files" {print "pacchetto " $1 " " $5 " (" $4 ")"}'
  for p in openhab openhab2 habapp frontail; do
    systemctl is-active --quiet "$p" 2>/dev/null && echo "servizio $p attivo"
  done
  host_cmd "$OH_PROC" && echo "un processo di OpenHAB, HABApp o frontail sull'host"
  for p in "${OH_PATHS[@]}" "${OHB_PATHS[@]}"; do
    [[ -e "$p" || -L "$p" ]] && echo "$p ($(size_of "$p"))"
  done
  [[ -e "$OHB_INIT" ]] && echo "$OHB_INIT$(init_on && echo ", attivo all'avvio")"
  ohb_logins | sed 's/$/ (banner di openHABian al login)/'
  ls -d /etc/systemd/system/srv-openhab* 2>/dev/null
  mount | grep -q ' /srv/openhab' && echo "mount /srv/openhab* attivi"
  grep -qsE "$OH_FSTAB" /etc/fstab && echo "righe di /etc/fstab per /srv/openhab*"
  for p in $(apt_sources); do grep -qE "^[^#]*($OH_REPO)" "$p" && echo "repository apt di OpenHAB in $p"; done
  return 0
}

# Cio' che il nativo lascia fuori dalle sue cartelle (Redmine #846, #608). Le *_left
# dicono cosa c'e' (per nat_left), le *_clean lo stampano e, con --apply, lo tolgono:
# girano nel passo del nativo, alle sue stesse condizioni.
# dove va in /root la copia di un file prima di cambiarlo (mai sopra una copia vecchia)
copy_dest() {
  local d=/root/$1.prima-della-pulizia
  [[ -e $d ]] && d+=.$(date +%Y%m%d-%H%M%S)
  echo "$d"
}

# Le righe del cron che entrano nelle cartelle del nativo: tolte le cartelle falliscono a
# ogni giro, e cron manda l'errore per posta. Su un impianto c'era "*/10 * * * * cd
# /etc/openhab2/scripts && /bin/bash system_operations.sh update_vpn_ip": la posta non si
# consegnava, e i rimbalzi congelati di exim4 hanno finito gli inode del disco (809.818
# file in /var/spool/exim4). Crontab degli utenti, /etc/crontab e /etc/cron.d (non i file
# col punto nel nome: cron li salta). Le assegnazioni (PATH=...) restano: valgono anche
# per le altre righe
CRON_SPOOL=/var/spool/cron/crontabs
CRON_LINE=$'^[[:space:]]*[^#[:space:]].*[[:space:]=:;"\'(`<>|&]/(etc|var/lib|usr/share|var/log)/openhab'
CRON_ENV='^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*='
cron_match() { grep -E "$CRON_LINE" "$1" 2>/dev/null | grep -vE "$CRON_ENV"; }
cron_strip() { sed -E -e "\\%$CRON_ENV%b" -e "\\%$CRON_LINE%d" "$@"; }
cron_where() { if [[ $1 == "$CRON_SPOOL"/* ]]; then echo "crontab di ${1##*/}"; else echo "$1"; fi; }
cron_files() {
  local f
  for f in "$CRON_SPOOL"/* /etc/crontab /etc/cron.d/*; do
    [[ -f $f ]] || continue
    [[ $f == /etc/cron.d/* && ${f##*/} == *.* ]] && continue
    cron_match "$f" | grep -q . && echo "$f"
  done
  return 0
}
cron_left() {
  local f l
  for f in $(cron_files); do
    while IFS= read -r l; do echo "$(cron_where "$f"): $l"; done < <(cron_match "$f")
  done
}
cron_clean() {
  local f u d l
  for f in $(cron_files); do
    while IFS= read -r l; do echo "cron: $(cron_where "$f"): $l"; done < <(cron_match "$f")
    $APPLY || continue
    if [[ $f == "$CRON_SPOOL"/* ]]; then
      u=${f##*/}
      # il crontab di un utente che non c'e' piu' cron non lo esegue (ORPHAN): non fallisce
      if ! getent passwd "$u" >/dev/null; then echo "cron: crontab di $u resta, l'utente non c'e' piu' e cron non lo esegue"; continue; fi
      d=$(copy_dest "crontab-$u")
      if ! crontab -u "$u" -l >"$d" 2>/dev/null; then rm -f "$d"; echo "ERRORE: crontab di $u non letto, resta com'era"; continue; fi
      chmod 600 "$d"
      if cron_strip "$d" | crontab -u "$u" -; then
        echo "cron: righe tolte dal crontab di $u (copia in $d, si rimette con crontab -u $u $d)"
      else
        echo "ERRORE: crontab di $u non riscritto (copia in $d)"
      fi
    else
      if [[ $f == /etc/crontab ]]; then d=$(copy_dest crontab); else d=$(copy_dest "cron.d-${f##*/}"); fi
      if cp -a "$f" "$d" && cron_strip -i "$f"; then echo "cron: righe tolte da $f (copia in $d)"
      else echo "ERRORE: $f non cambiato"; fi
    fi
  done
}

# frontail, il Log Viewer di openHABian: un clone git in /opt/frontail (88 MB, nessun
# pacchetto lo possiede) installato con npm (il link /usr/lib/node_modules/frontail ->
# /opt/frontail e /usr/bin/frontail), e l'utente e il gruppo frontail. Il passo del nativo
# ne toglieva solo l'unita'. Dei bin solo i link
FR_PATHS=(/opt/frontail /usr/lib/node_modules/frontail /usr/bin/frontail /usr/local/bin/frontail)
FR_UNITS=(/etc/systemd/system/frontail.service /lib/systemd/system/frontail.service /usr/lib/systemd/system/frontail.service)
fr_paths() {
  local p
  for p in "${FR_PATHS[@]}"; do
    [[ -e $p || -L $p ]] || continue
    [[ $p == */bin/frontail && ! -L $p ]] && continue
    dpkg -S "$p" >/dev/null 2>&1 || echo "$p"
  done
  return 0
}
fr_left() {
  local p
  for p in $(fr_paths); do
    if [[ -L $p ]]; then echo "$p -> $(readlink "$p")"; else echo "$p ($(size_of "$p"))"; fi
  done
  getent passwd frontail >/dev/null && echo "utente frontail"
  getent group frontail >/dev/null && echo "gruppo frontail"
  return 0
}
# un processo dell'host (come host_proc) con l'uid (-u) o il gid (-g) $2
host_owner_proc() {
  local p f=%u
  [[ $1 == -g ]] && f=%g
  for p in /proc/[0-9]*; do
    [[ "$(readlink "$p/ns/mnt" 2>/dev/null)" == "$host_ns" ]] || continue
    [[ "$(stat -c "$f" "$p" 2>/dev/null)" == "$2" ]] && return 0
  done
  return 1
}
# "uid gid percorso" dei file dell'host con l'uid $1 o il gid $2 (vuoto: non c'e'), con
# le esclusioni di oh_user_files e senza la cartella $3 (quella che se ne va prima)
fr_owned() {
  local m e=()
  [[ -n $1 ]] && e+=(-uid "$1")
  [[ -n $2 ]] && { [[ ${#e[@]} -gt 0 ]] && e+=(-o); e+=(-gid "$2"); }
  [[ ${#e[@]} -gt 0 ]] || return 0
  for m in $(findmnt -rn -t ext2,ext3,ext4,xfs,btrfs,f2fs -o TARGET </dev/null); do
    find "$m" -xdev \( -path /var/lib/docker -o -path /var/lib/containerd -o -path /opt/docker_store -o -path "${3:-/-}" \) -prune \
      -o \( "${e[@]}" \) -printf '%U %G %p\n' 2>/dev/null
  done
}
# /opt/frontail e i link quando l'unita' frontail non c'e' piu' e nessun processo li usa;
# l'utente e il gruppo se non hanno file ne' processi
fr_clean() {
  local p paths units="" why="" skip="" uid gid own n pu wu="" wg=""
  paths=$(fr_paths)
  if [[ -n $paths ]]; then
    for p in "${FR_UNITS[@]}"; do
      [[ -e $p || -L $p ]] || continue
      # nella prova a vuoto quella in /etc/systemd/system non conta: la toglie il passo del nativo
      if ! $APPLY && [[ $p == /etc/systemd/system/frontail.service ]]; then continue; fi
      units+="$p "
    done
    if [[ -n $units ]]; then why="c'e' ancora l'unita' frontail (${units% })"
    elif systemctl is-active --quiet frontail 2>/dev/null; then why="frontail e' attivo"
    elif host_cmd 'frontail'; then why="un processo dell'host usa frontail"
    elif mounted_by_container /opt/frontail; then why="un container monta /opt/frontail"
    fi
    for p in $paths; do
      if [[ -n $why ]]; then echo "frontail: $p resta, $why"; continue; fi
      if [[ -L $p ]]; then echo "frontail: $p -> $(readlink "$p")"; else echo "frontail: $p ($(size_of "$p"))"; fi
      run rm -rf "$p"
    done
    # nella prova a vuoto i file di /opt/frontail non contano per l'utente: se ne vanno prima
    [[ -z $why ]] && ! $APPLY && skip=/opt/frontail
  fi
  uid=$(getent passwd frontail | cut -d: -f3); gid=$(getent group frontail | cut -d: -f3)
  [[ -n $uid || -n $gid ]] || return 0
  [[ -n $uid ]] && host_owner_proc -u "$uid" && wu="gira un suo processo"
  [[ -n $gid ]] && host_owner_proc -g "$gid" && wg="gira un processo del gruppo"
  if [[ -n $gid && -z $wg ]]; then
    pu=$(getent passwd | awk -F: -v g="$gid" '$4 == g && $1 != "frontail" {print $1}' | tr '\n' ' ')
    [[ -n $pu ]] && wg="e' il gruppo principale di ${pu% }"
  fi
  own=$(fr_owned "$uid" "$gid" "$skip")
  if [[ -n $uid && -z $wu ]]; then
    n=$(awk -v u="$uid" '$1 == u' <<<"$own" | grep -c .)
    (( n > 0 )) && wu="ha $n file sull'host (per esempio $(awk -v u="$uid" '$1 == u {sub(/^[^ ]+ [^ ]+ /, ""); print; exit}' <<<"$own"))"
  fi
  if [[ -n $gid && -z $wg ]]; then
    n=$(awk -v g="$gid" '$2 == g' <<<"$own" | grep -c .)
    (( n > 0 )) && wg="ha $n file sull'host (per esempio $(awk -v g="$gid" '$2 == g {sub(/^[^ ]+ [^ ]+ /, ""); print; exit}' <<<"$own"))"
  fi
  if [[ -n $uid ]]; then
    if [[ -n $wu ]]; then
      echo "frontail: utente frontail resta, $wu"
    else
      echo "frontail: utente frontail (uid $uid), senza file ne' processi"
      if $APPLY && ! userdel frontail >/dev/null 2>&1; then echo "ERRORE: userdel frontail non riuscito"; fi
    fi
  fi
  if [[ -n $gid ]]; then
    if [[ -n $uid && -n $wu ]]; then
      echo "frontail: gruppo frontail resta con l'utente"
    elif [[ -n $wg ]]; then
      echo "frontail: gruppo frontail resta, $wg"
    else
      echo "frontail: gruppo frontail (gid $gid), senza file ne' processi"
      # userdel lo toglie gia' se e' il gruppo dell'utente e non ha altri membri
      if $APPLY && getent group frontail >/dev/null && ! groupdel frontail >/dev/null 2>&1; then
        echo "ERRORE: groupdel frontail non riuscito"
      fi
    fi
  fi
}

# /usr/lib/node_modules senza nodejs: con frontail ci restano il suo link e cio' che dpkg
# lascia di npm e corepack quando toglie nodejs (i file che npm aggiorna da se' non sono
# del pacchetto). Si toglie intera se nodejs non e' installato, nessun pacchetto ha file
# li' dentro, non c'e' un node fuori dai pacchetti e nessun processo la usa; con lei i
# link di /usr/bin e /usr/local/bin che ci puntano (npm, npx, corepack)
NM=/usr/lib/node_modules
nm_pkgs() { dpkg -S "$NM*" 2>/dev/null | sed 's/: .*//' | tr ',' '\n' | tr -d ' ' | sort -u | tr '\n' ' '; }
nm_left() {
  [[ -d $NM && ! -L $NM ]] && ! installed nodejs && [[ -z "$(nm_pkgs)" ]] || return 0
  echo "$NM senza nodejs ($(size_of "$NM"): $(ls -A "$NM" | paste -sd " "))"
}
nm_clean() {
  local why="" p l
  [[ -d $NM && ! -L $NM ]] && ! installed nodejs || return 0
  p=$(nm_pkgs)
  if [[ -n ${p// /} ]]; then why="ci sono file dei pacchetti ${p% }"
  elif l=$(command -v node || command -v nodejs); then why="c'e' un node fuori dai pacchetti ($l)"
  elif host_cmd "$NM/"; then why="un processo dell'host la usa"
  elif mounted_by_container "$NM"; then why="un container la monta"
  fi
  if [[ -n $why ]]; then echo "node_modules: $NM resta, $why"; return 0; fi
  echo "node_modules: $NM, nodejs non e' installato ($(size_of "$NM"): $(ls -A "$NM" | paste -sd " "))"
  for l in /usr/bin/* /usr/local/bin/*; do
    [[ -L $l && "$(readlink "$l")" == *lib/node_modules/* ]] || continue
    [[ " ${FR_PATHS[*]} " == *" $l "* ]] && continue   # quelli di frontail li toglie fr_clean
    dpkg -S "$l" >/dev/null 2>&1 && continue
    echo "node_modules: link $l -> $(readlink "$l")"; run rm -f "$l"
  done
  run rm -rf "$NM"
}

# Il riquadro "openHAB Log Viewer" che openHABian aggiunge alla UI di OpenHAB: righe
# <pid>:frontail-link-name|url|imageurl in conf/services/runtime.cfg, che la migrazione
# porta nel container. Punta alla 9001 di frontail, che non c'e' piu'. Togliere le righe
# non basta: OpenHAB ha gia' salvato le proprieta' nella sua configurazione
# (userdata/config/<pid>.config), e da li' si tolgono con la console Karaf
OHD=/opt/docker_store/openhab
RTCFG=$OHD/conf/services/runtime.cfg
TILE_RE='^[[:space:]]*[A-Za-z0-9_.-]+:frontail-link-[A-Za-z]+[[:space:]]*='
# conf/services la scrive OpenHAB (9001) e la pulizia gira da root: un runtime.cfg che e'
# un link non si legge e non si tocca
rtcfg_ok() { [[ -f $RTCFG && ! -L $RTCFG ]]; }
tile_saved() {  # "<pid> <proprieta'>" salvate da OpenHAB (file con le righe in CRLF)
  local f pid
  while IFS= read -r f; do
    pid=$(sed -n 's/^service\.pid="\([^"]*\)".*/\1/p' "$f" | head -n1)
    [[ $pid =~ ^[A-Za-z0-9_.-]+$ ]] || continue
    grep -oE '^frontail-link-[A-Za-z]+' "$f" | sed "s/^/$pid /"
  done < <(grep -rlsE '^frontail-link-[A-Za-z]+[[:space:]]*=' "$OHD/userdata/config" --include='*.config')
  return 0
}
tile_has() { tile_saved | awk -v p="$1" '$1 == p {f = 1} END {exit !f}'; }
tile_left() {
  local n=0
  rtcfg_ok && n=$(grep -cE "$TILE_RE" "$RTCFG")
  (( n > 0 )) && echo "$n righe frontail-link in $RTCFG"
  tile_saved | sed "s/^/proprieta' salvata in OpenHAB: /"
  return 0
}
# La console Karaf del container openhab, come in sicurezza-host.sh: i comandi da stdin (come
# argomento OpenHAB 5 non li esegue). Il client esce sempre con 0: l'esito si guarda su
# cio' che OpenHAB ha salvato
karaf() {
  timeout 120 docker exec -i openhab /openhab/runtime/bin/client -p habopen 2>&1 | tr -d '\r' | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'
}
tile_clean() {
  local n=0 saved pid keys k d out man i cmds
  rtcfg_ok && n=$(grep -cE "$TILE_RE" "$RTCFG")
  saved=$(tile_saved)
  (( n > 0 )) || [[ -n $saved ]] || return 0
  if (( n > 0 )); then
    echo "riquadro di frontail: $n righe di $RTCFG ($(grep -oE '[A-Za-z0-9_.-]+:frontail-link-[A-Za-z]+' "$RTCFG" | tr '\n' ' ' | sed 's/ $//'))"
    if $APPLY; then
      d=$(copy_dest runtime.cfg)
      # La riscrittura la fa l'utente di OpenHAB nel suo container, non root sull'host:
      # la cartella e' sua, e un link messo li' da root farebbe scrivere un file dell'host
      # shellcheck disable=SC2016  # le variabili sono della shell nel container
      if cp -a "$RTCFG" "$d" && timeout 60 docker exec -i -u 9001:9001 openhab sh -c '
           f=/openhab/conf/services/runtime.cfg
           t=$(mktemp "${f%/*}/.runtime.cfg.XXXXXX") || exit 1
           grep -vE "$1" "$f" >"$t"; [ $? -le 1 ] || { rm -f "$t"; exit 1; }
           chmod --reference="$f" "$t" 2>/dev/null || chmod 644 "$t"
           mv -f "$t" "$f"' sh "$TILE_RE" </dev/null; then
        echo "riquadro di frontail: righe tolte da $RTCFG (copia in $d)"
        # OpenHAB rilegge il file: la console dopo, perche' non rimetta le proprieta' tolte
        [[ -n $saved ]] && sleep 10
      else
        echo "ERRORE: $RTCFG non cambiato"
      fi
    fi
  fi
  for pid in $(awk '{print $1}' <<<"$saved" | sort -u); do
    keys=$(awk -v p="$pid" '$1 == p {print $2}' <<<"$saved" | sort -u | tr '\n' ' ')
    cmds=("config:edit $pid")
    for k in $keys; do cmds+=("config:property-delete $k"); done
    cmds+=(config:update)
    man="printf '%s\n' $(printf "'%s' " "${cmds[@]}")| sudo docker exec -i openhab /openhab/runtime/bin/client -p habopen"
    echo "riquadro di frontail: proprieta' salvate in OpenHAB ($pid: ${keys% })"
    if ! $APPLY; then
      out=$(printf '%s\n' "config:list \"(service.pid=$pid)\"" | karaf)
      if grep -q 'frontail-link-' <<<"$out"; then
        echo "  la console Karaf risponde: con --apply si tolgono da li'"
      else
        echo "  la console Karaf non risponde ($(grep . <<<"$out" | tail -n1 | cut -c1-100)): con --apply restano, a mano: $man"
      fi
      continue
    fi
    out=$(printf '%s\n' "${cmds[@]}" | karaf)
    for i in 1 2 3 4 5 6 7 8 9 10; do   # ConfigAdmin scrive il file subito, ma non si sa mai
      tile_has "$pid" || break
      sleep 1
    done
    if tile_has "$pid"; then
      echo "ERRORE: proprieta' non tolte dalla console Karaf ($(grep . <<<"$out" | tail -n1 | cut -c1-100)): a mano $man"
    else
      echo "riquadro di frontail: proprieta' tolte dalla console Karaf ($pid)"
    fi
  done
}

nat_extra() {
  cron_left | sed 's/^/cron: /'
  fr_left | sed 's/^/frontail: /'
  nm_left | sed 's/^/node_modules: /'
  tile_left | sed 's/^/riquadro di frontail: /'
}
NAT_EXTRA_RE='^(cron|frontail|node_modules|riquadro di frontail): '
nat_left() { nat_core; nat_extra; }

# NAT_DONE: il nativo se ne va adesso o non c'e' gia' piu' (per il passo 8c)
NATIVO_ASKED=$NATIVO; NAT_DONE=false
nat=$(nat_left)
if $NATIVO; then
  health=$(docker inspect -f '{{.State.Health.Status}}' openhab 2>/dev/null </dev/null)
  if [[ -z "$nat" ]]; then
    echo "OpenHAB nativo: niente da togliere"; NATIVO=false; NAT_DONE=true
  elif [[ "$health" != healthy ]]; then
    echo "OpenHAB nativo: resta, il container openhab non c'e' o non e' sano (${health:-assente})"; NATIVO=false
  else
    for s in openhab openhab2 habapp frontail; do
      if systemctl is-active --quiet "$s"; then
        echo "ERRORE: $s nativo ancora attivo, il nativo non si tocca"; NATIVO=false
      fi
    done
    if $NATIVO && host_cmd "$OH_PROC"; then
      echo "ERRORE: sull'host gira ancora un OpenHAB, HABApp o frontail nativo, il nativo non si tocca"; NATIVO=false
    fi
    # anche una sorgente che e' un link verso una cartella nativa
    msrc=$(docker ps -aq </dev/null | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' 2>/dev/null \
           | sed '/^$/d' | while read -r s; do echo "$s"; readlink -f "$s"; done)
    for p in "${OH_PATHS[@]}" "${OHB_PATHS[@]}"; do
      if [[ -e "$p" ]] && grep -qE "^$p(/|$)" <<<"$msrc"; then
        echo "ERRORE: un container monta $p, il nativo non si tocca"; NATIVO=false
      fi
    done
    # /srv/openhab* montata da fstab e' la stessa cartella del nativo, con un altro nome
    if grep -qE '^/srv/openhab' <<<"$msrc" && grep -qsE "$OH_FSTAB" /etc/fstab; then
      echo "ERRORE: un container monta una cartella /srv/openhab*, il nativo non si tocca"; NATIVO=false
    fi
  fi
fi
if $NATIVO; then
  # le voci fuori dalle cartelle del nativo le stampano le *_clean, piu' sotto
  grep -vE "^repository apt|$NAT_EXTRA_RE" <<<"$nat" | sed 's/^/OpenHAB nativo: /'
  # apt non deve togliere altro che i pacchetti di OpenHAB; se non li toglie, i loro
  # file restano (sotto un pacchetto installato non si cancella niente)
  go=true
  pk=$(oh_pkgs | tr '\n' ' ')
  if [[ -n "${pk// /}" ]]; then
    extra=$(LC_ALL=C apt-get -s remove $pk </dev/null 2>/dev/null | awk '/^Remv/{print $2}' | grep -vxF -f <(tr ' ' '\n' <<<"$pk") | tr '\n' ' ')
    if [[ -n "${extra// /}" ]]; then echo "OpenHAB nativo: resta, apt toglierebbe anche $extra"; go=false; fi
  fi
  ohb_keep=$(ohb_users)
  [[ -n "$ohb_keep" ]] && echo "openHABian: resta, lo nomina ancora $ohb_keep"
  init_on && echo "openHABian: $OHB_INIT resta, e' attivo all'avvio (governor della CPU): update-rc.d openhabian-config remove, poi si toglie"
  if $go && $APPLY && [[ -n "${pk// /}" ]]; then
    apt-mark unhold $pk >/dev/null 2>&1 || true
    if out=$(DEBIAN_FRONTEND=noninteractive apt-get remove -y -q $pk </dev/null 2>&1); then
      echo "OpenHAB nativo: pacchetti tolti: $pk"
    else
      echo "ERRORE: apt non ha tolto $pk, il resto del nativo non si tocca:"; grep -E "^(E:|dpkg)" <<<"$out" | head -5 | sed 's/^/  /'
      go=false
    fi
  fi
  if $go && $APPLY; then
    for f in /etc/systemd/system/srv-openhab*.mount; do
      [[ -e "$f" ]] || continue
      systemctl stop "${f##*/}" 2>/dev/null || true; systemctl disable "${f##*/}" 2>/dev/null || true
      rm -f "$f"
    done
    if grep -qsE "$OH_FSTAB" /etc/fstab; then
      for f in $(grep -E "$OH_FSTAB" /etc/fstab | awk '{print $2}'); do umount "$f" 2>/dev/null || true; done
      cp -a /etc/fstab /root/fstab.prima-della-pulizia && sed -i -E "\\#$OH_FSTAB#d" /etc/fstab \
        && echo "OpenHAB nativo: righe di /srv/openhab* tolte da /etc/fstab (copia in /root/fstab.prima-della-pulizia)"
    fi
    rmdir /srv/openhab-addons /srv/openhab-conf /srv/openhab-sys /srv/openhab-userdata /srv/openhab2-* 2>/dev/null || true
    for p in "${OH_PATHS[@]}"; do rm -rf "$p"; done
    find /etc/systemd/system -xtype l \( -name 'openhab*.service' -o -name habapp.service -o -name frontail.service \
      -o -name 'srv-openhab*.mount' \) -delete 2>/dev/null
    # bash torna a ~/.profile, che il .bash_profile di openHABian caricava in fondo
    for f in $(ohb_logins); do
      mv "$f" "$f.disabled-arfea" && echo "openHABian: $f rinominato in $f.disabled-arfea"
    done
    if [[ -z "$ohb_keep" ]]; then for p in "${OHB_PATHS[@]}"; do rm -rf "$p"; done; fi
    init_on || rm -f "$OHB_INIT"
  fi
  $go && drop_repo "$OH_REPO"
  # fuori dalle cartelle del nativo (Redmine #846, #608): dopo di lui, cosi' l'unita'
  # frontail e' gia' tolta. /usr/lib/node_modules anche al passo 8c, se nodejs se ne va
  if $go; then
    NAT_DONE=true
    cron_clean; fr_clean; nm_clean; tile_clean
  fi
  if $APPLY; then
    systemctl daemon-reload; systemctl reset-failed 2>/dev/null || true
    # il controllo: dell'OpenHAB nativo non deve restare niente
    nat=$(nat_left)
    if [[ -z "$nat" ]]; then
      echo "OpenHAB nativo: tolto, sull'host non restano pacchetti, servizi, processi, cartelle, openHABian, repository, righe del cron ne' avanzi di frontail"
    else
      echo "ATTENZIONE: dell'OpenHAB nativo resta ancora:"; sed 's/^/  /' <<<"$nat"
    fi
  fi
elif ! $NATIVO_ASKED && [[ -n "$nat" ]]; then
  echo "OpenHAB nativo ancora sull'host (lo toglie --nativo):"; sed 's/^/  /' <<<"$nat"
fi

# 2b. L'utente openhab dell'host (Redmine #869). Dove c'era il nativo e' quello del
#     pacchetto (per esempio 110:115), mentre il container e le installazioni nuove
#     usano 9001:9001: sull'host i file di /opt/docker_store/openhab risultano di
#     nessuno, e un "chown openhab:" li darebbe a un utente che il container non e'.
#     Si allinea con --nativo, quando del nativo non resta niente (prima e' l'utente
#     del pacchetto), se 9001 e' libero e nessun processo gira con l'utente. groupmod
#     sposta anche chi ha openhab come gruppo primario. I file dell'host con l'uid o
#     il gid vecchi si ripassano con find; mai in /var/lib/docker, /var/lib/containerd
#     e /opt/docker_store, dove gli uid sono quelli dei container.
oh_user_files() {  # oh_user_files <-uid|-gid> <numero>: i file dell'host con quell'uid o gid
  local m
  for m in $(findmnt -rn -t ext2,ext3,ext4,xfs,btrfs,f2fs -o TARGET </dev/null); do
    find "$m" -xdev \( -path /var/lib/docker -o -path /var/lib/containerd -o -path /opt/docker_store \) -prune \
      -o "$1" "$2" -print0 2>/dev/null
  done
}
oh_user_fix() {  # oh_user_fix [stato]: con "stato" dice soltanto com'e'
  local u g who n
  u=$(id -u openhab 2>/dev/null) || return 0
  g=$(getent group openhab </dev/null | cut -d: -f3)
  [[ "$u" == 9001 && "$g" == 9001 ]] && return 0
  if [[ -z "$g" ]]; then
    echo "utente openhab dell'host: $u, ma il gruppo openhab non c'e': resta com'e'"; return 0
  fi
  if [[ "${1:-}" == stato ]]; then
    echo "utente openhab dell'host: $u:$g, il container usa 9001:9001 (lo allinea --nativo, quando del nativo non resta niente)"
    return 0
  fi
  who=$(getent passwd 9001 </dev/null | cut -d: -f1)
  if [[ -n "$who" && "$who" != openhab ]]; then
    echo "utente openhab dell'host: $u:$g resta, l'uid 9001 e' gia' di $who"; return 0
  fi
  who=$(getent group 9001 </dev/null | cut -d: -f1)
  if [[ -n "$who" && "$who" != openhab ]]; then
    echo "utente openhab dell'host: $u:$g resta, il gid 9001 e' gia' di $who"; return 0
  fi
  if [[ "$u" != 9001 ]] && pgrep -u "$u" >/dev/null 2>&1; then
    echo "utente openhab dell'host: $u:$g resta, gira ancora un processo con l'uid $u: $(pgrep -u "$u" -l | head -3 | tr '\n' ' ')"
    return 0
  fi
  n=$( { [[ "$u" != 9001 ]] && oh_user_files -uid "$u"; [[ "$g" != 9001 ]] && oh_user_files -gid "$g"; } | tr -cd '\0' | wc -c)
  echo "utente openhab dell'host: $u:$g -> 9001:9001 come nel container ($n file dell'host da ripassare)"
  $APPLY || return 0
  if [[ "$g" != 9001 ]] && ! groupmod -g 9001 openhab; then
    echo "ERRORE: groupmod non riuscito, l'utente openhab resta $u:$g"; return 0
  fi
  if [[ "$u" != 9001 ]] && ! usermod -u 9001 openhab; then
    echo "ERRORE: usermod non riuscito, l'utente openhab resta uid $u (il gruppo e' gia' 9001)"; return 0
  fi
  [[ "$u" != 9001 ]] && oh_user_files -uid "$u" | xargs -0 -r chown -h 9001
  [[ "$g" != 9001 ]] && oh_user_files -gid "$g" | xargs -0 -r chgrp -h 9001
  n=$( { [[ "$u" != 9001 ]] && oh_user_files -uid "$u"; [[ "$g" != 9001 ]] && oh_user_files -gid "$g"; } | tr -cd '\0' | wc -c)
  echo "utente openhab dell'host: ora $(id -u openhab):$(getent group openhab </dev/null | cut -d: -f3)$( (( n > 0 )) && echo ", ma restano $n file con l'uid o il gid vecchi")"
}
if ! $DOPO; then
  # conta il nativo vero e proprio: righe del cron e avanzi di frontail non c'entrano
  if $NATIVO_ASKED && { [[ -z "$(nat_core)" ]] || { ! $APPLY && $NATIVO; }; }; then
    oh_user_fix
  else
    oh_user_fix stato
  fi
fi

# 3. Immagini docker che nessun container usa e che arfea.yml non nomina. Si guarda di
#    nuovo che non sia partito un aggiornamento: l'immagine che ha appena scaricato non
#    e' ancora in arfea.yml ne' in un container, e sembrerebbe da togliere
if why=$(busy); then
  echo "immagini e cache di build di docker: restano, $why"
else
yml=/opt/docker_store/arfea-controller/config/arfea.yml
keep=$(grep -E "^[[:space:]]+image:" "$yml" 2>/dev/null | awk '{print $2}' | tr -d "'\"" | sort -u)
used=$(docker ps -aq </dev/null | xargs -r docker inspect -f '{{.Image}}' | sort -u)
while read -r id tag size; do
  case "$tag" in arfea-controller:*|python:3.11-slim|"<none>:<none>") continue ;; esac
  grep -qx "$id" <<<"$used" && continue
  grep -qx "$tag" <<<"$keep" && continue
  echo "immagine non usata: $tag ($size)"
  if $APPLY; then docker rmi "$tag" </dev/null >/dev/null 2>&1 || echo "  non tolta: $tag"; fi
done < <(docker image ls --no-trunc --format '{{.ID}} {{.Repository}}:{{.Tag}} {{.Size}}' </dev/null)
run docker image prune -f </dev/null >/dev/null 2>&1 || true
# la cache di build del rebuild del controller (~475 MB): dalla 1.8.16 la toglie il
# guardiano dopo ogni rebuild, prima restava
bc=$(docker builder du </dev/null 2>/dev/null | awk '/^Reclaimable:/{print $2}')
if $TIENI_CACHE; then
  [[ -n "$bc" && "$bc" != 0B ]] && echo "cache di build di docker: $bc, resta quella ancora valida"
  run docker builder prune -f </dev/null >/dev/null 2>&1 || true
else
  [[ -n "$bc" && "$bc" != 0B ]] && echo "cache di build di docker: $bc"
  run docker builder prune -af </dev/null >/dev/null 2>&1 || true
fi
fi

# 4. Kernel non piu' installati (niente /usr/lib/modules/<versione>): sorgenti e
#    initrd che nessun pacchetto possiede. Il kernel Hardkernel 4.9 ne lascia uno
#    per ogni aggiornamento (71 MB l'uno in /usr/src). Si avvia da /media/boot.
K=$(uname -r)
for p in /usr/src/linux-[0-9]* /boot/initrd.img-* /boot/uInitrd-*; do
  [[ -e "$p" ]] || continue
  v=${p#/usr/src/linux-}; v=${v#/boot/initrd.img-}; v=${v#/boot/uInitrd-}
  [[ "$v" == "$K" || -d "/usr/lib/modules/$v" ]] && continue
  dpkg -S "$p" >/dev/null 2>&1 && continue
  # mai un file che la configurazione di avvio nomina
  grep -qsF "$(basename "$p")" /media/boot/boot.ini /boot/boot.ini /boot/extlinux/extlinux.conf /boot/armbianEnv.txt && continue
  echo "kernel $v non installato: $p ($(size_of "$p"))"
  run rm -rf "$p"
done

# 5. Cache di root e degli utenti (npm, pip, ...) e glmark2, benchmark della GPU
#    compilato sulle ODROID quando sono state preparate (con lui i compilatori)
for p in /root/.npm /root/.cache /home/*/.cache /root/glmark2* /home/*/glmark2* /usr/local/bin/glmark2* /usr/local/share/glmark2; do
  [[ -e "$p" ]] || continue
  echo "cache e avanzi: $p ($(size_of "$p"))"
  run rm -rf "$p"
done

# 6. execpipe: il vecchio OpenHAB in docker scriveva comandi in /opt/mypipe e un
#    ciclo da root (/opt/execpipe.sh, @reboot nel crontab) li eseguiva. Il
#    controller fa queste cose dalla sua API: si toglie se nessun container la monta.
#    Dopo un aggiornamento resta: e' della migrazione, si toglie a mano
if [[ -e /opt/execpipe.sh || -p /opt/mypipe ]] || crontab -l 2>/dev/null | grep -q execpipe; then
  if $DOPO; then
    echo "execpipe: resta, si toglie a mano"
  elif docker ps -aq </dev/null | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' | grep -qx /opt/mypipe; then
    echo "execpipe: resta, un container monta ancora /opt/mypipe"
  else
    echo "execpipe: ciclo fermato, riga @reboot tolta dal crontab di root, /opt/mypipe e /opt/execpipe.sh tolti"
    if $APPLY; then
      pkill -f '^/bin/bash /opt/execpipe.sh'; pkill -f '^sudo nohup /opt/execpipe.sh'; pkill -f '^cat /opt/mypipe'
      if cur=$(crontab -l 2>/dev/null); then printf '%s\n' "$cur" | grep -v execpipe | crontab -; fi
      rm -f /opt/mypipe /opt/execpipe.sh /opt/mypipeoutput.txt
    fi
  fi
fi

# 6b. La posta in coda di exim4. Cron manda per posta ogni errore, e se la posta non si
#     consegna resta li': su un impianto i rimbalzi congelati erano 809.818 file e
#     avevano finito gli inode del disco (Redmine #846). La pulizia non la tocca: se e'
#     grande lo dice, col comando per toglierla
EXIM=/var/spool/exim4
if [[ -d $EXIM/input || -d $EXIM/msglog ]]; then
  en=$(timeout 300 find "$EXIM/input" "$EXIM/msglog" -type f 2>/dev/null | wc -l)
  ekb=$(timeout 300 du -sk "$EXIM/input" "$EXIM/msglog" 2>/dev/null | awk '{s += $1} END {print s + 0}')
  if (( en > 1000 || ekb > 102400 )); then
    echo "posta in coda di exim4: $en file, $((ekb / 1024)) MB in $EXIM/input e $EXIM/msglog (inode di / in uso: $(df -Pi / | awk 'NR == 2 {print $5}')): resta, la pulizia non la tocca"
    # exim4 da solo: exiqgrep vuole moduli perl che sulle installazioni minime mancano
    if command -v exim4 >/dev/null; then
      echo "  quanti messaggi e quanti congelati: sudo exim4 -bpc; sudo exim4 -bp | grep -c frozen"
      echo "  per togliere i congelati: sudo exim4 -bp | awk '/frozen/ {print \$3}' | sudo xargs -r exim4 -Mrm"
    else
      echo "  exim4 non c'e' piu', la coda si toglie con: sudo rm -rf $EXIM/input $EXIM/msglog"
    fi
  fi
fi

# 7. Undici nativo, quando Undici gira in docker (deasy-to-docker.sh)
D=/opt/docker_store/deasy
undici_native=false
{ systemctl is-enabled --quiet undici 2>/dev/null || systemctl is-active --quiet undici 2>/dev/null; } && undici_native=true
UNDICI_PKGS=()
if $UNDICI; then
  health=$(docker inspect -f '{{.State.Health.Status}}' deasy 2>/dev/null </dev/null)
  if [[ "$health" != healthy || ! -f "$D/docker-compose.yml" ]]; then
    echo "Undici nativo: resta, il container deasy non c'e' o non e' sano (${health:-assente})"; UNDICI=false
  elif $undici_native; then
    echo "Undici nativo: resta, undici.service e' ancora attivo o abilitato"; UNDICI=false
  fi
fi
if $UNDICI; then
  # i dati stanno gia' nel compose di deasy (deasy-to-docker ne ha fatto anche l'archivio in /root)
  for p in /opt/undici /etc/undici /var/www; do
    [[ -e "$p" ]] || continue
    if [[ -e "$D$p" ]]; then echo "Undici nativo: $p ($(size_of "$p")), la copia e' in $D$p"; run rm -rf "$p"
    else echo "Undici nativo: $p resta, manca la copia $D$p"; fi
  done
  for p in /usr/lib/jvm/zulu*; do
    [[ -d "$p" ]] && ! dpkg -S "$p" >/dev/null 2>&1 && { echo "Undici nativo: Java $p ($(size_of "$p"))"; run rm -rf "$p"; }
  done
  for p in /lib/systemd/system/undici.service /etc/systemd/system/undici.service; do
    [[ -f "$p" ]] && ! dpkg -S "$p" >/dev/null 2>&1 && { echo "Undici nativo: $p"; run rm -f "$p"; }
  done
  # i dati di una vecchia MariaDB in container rimasti fuori da deasy, se nessun container li monta
  if [[ -d /opt/docker_store/mariadb && -d "$D/mariadb/database" ]] \
     && ! docker ps -aq </dev/null | xargs -r docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' | grep -q '^/opt/docker_store/mariadb'; then
    echo "Undici nativo: /opt/docker_store/mariadb ($(size_of /opt/docker_store/mariadb)), il database sta in $D/mariadb"
    run rm -rf /opt/docker_store/mariadb
  fi
  # le MariaDB di prima di deasy: volumi docker che nessun container usa con dentro
  # un database (i container della MariaDB di Undici), e /var/lib/mysql di una
  # MariaDB nativa gia' tolta (pacchetto non installato, nessun mysqld sull'host,
  # nessun container che la monta). Su un impianto erano 600 MB (Redmine #305)
  if [[ -d "$D/mariadb/database" ]]; then
    for v in $(docker volume ls -qf dangling=true </dev/null 2>/dev/null); do
      p=$(docker volume inspect -f '{{.Mountpoint}}' "$v" </dev/null 2>/dev/null)
      [[ -n "$p" && ( -e "$p/ibdata1" || -e "$p/aria_log_control" || -d "$p/mysql" ) ]] || continue
      echo "Undici nativo: volume di una vecchia MariaDB $v ($(size_of "$p"); database: $(dbs_in "$p")), il database sta in $D/mariadb"
      run docker volume rm "$v" </dev/null >/dev/null
    done
    if [[ -d /var/lib/mysql ]]; then
      if dpkg-query -W -f='${Status}\n' 'mariadb-server*' 'mysql-server*' 2>/dev/null | grep -q "install ok installed"; then
        echo "Undici nativo: /var/lib/mysql resta, il pacchetto del server e' installato (si toglie al giro dopo la sua rimozione)"
      elif systemctl is-active --quiet mariadb || systemctl is-active --quiet mysql || host_proc "" 'mysqld|mariadbd'; then
        echo "Undici nativo: /var/lib/mysql resta, c'e' un server MariaDB/MySQL in esecuzione sull'host"
      elif mounted_by_container /var/lib/mysql; then
        echo "Undici nativo: /var/lib/mysql resta, un container la monta"
      else
        echo "Undici nativo: /var/lib/mysql di una MariaDB nativa tolta ($(size_of /var/lib/mysql); database: $(dbs_in /var/lib/mysql)), il database sta in $D/mariadb"
        run rm -rf /var/lib/mysql
      fi
    fi
  fi
  # la copia del kit che deasy-to-docker ha usato: la sorgente e' $D di un impianto con deasy
  if [[ -d /root/deasy-kit ]] && docker image inspect deasy-deasy >/dev/null 2>&1 </dev/null; then
    echo "Undici nativo: copia del kit /root/deasy-kit ($(size_of /root/deasy-kit))"
    run rm -rf /root/deasy-kit
  fi
  # le librerie armhf della Zulu restano (17 MB): per apt libc6:armhf e' essenziale
  for x in $(dpkg-query -W -f='${Package}\n' 'lighttpd*' 'php*' librxtx-java 2>/dev/null); do
    installed "$x" && UNDICI_PKGS+=("$x")
  done
  # MariaDB nativa (dump fatto da deasy-to-docker): pacchetti tolti senza purge, i dati restano
  if ! systemctl is-active --quiet mariadb && ! systemctl is-active --quiet mysql; then
    for x in $(dpkg-query -W -f='${Package}\n' 'mariadb-server*' 'mysql-server*' 2>/dev/null); do
      installed "$x" && { UNDICI_PKGS+=("$x"); echo "Undici nativo: $x (i dati in /var/lib/mysql restano)"; }
    done
  fi
fi

# Chi usa Java sull'host (i container hanno la loro): Undici o OpenHAB nativi, un servizio
java_user=""
if $PACCHETTI || $UNDICI; then
  $undici_native && ! $UNDICI && java_user="undici (nativo)"
  for s in openhab openhab2; do
    [[ -z "$java_user" ]] && systemctl is-enabled --quiet "$s" 2>/dev/null && java_user="$s (nativo)"
  done
  [[ -z "$java_user" ]] && java_user=$(unit_uses '(/|[[:space:]])java([[:space:]]|;)' || true)
fi

# 7b. Java scompattata a mano, fuori dai pacchetti: /opt/jdk (openHABian e Undici
#     nativo), una JDK sciolta direttamente in /usr/lib/jvm, le Zulu in /root. Solo se
#     niente sull'host usa Java; con lei le alternative (/usr/bin/java) che puntano li'
if $PACCHETTI || $UNDICI; then
  J=()
  for p in /opt/jdk/* /root/zulu*; do
    [[ -e "$p" ]] && ! dpkg -S "$p" >/dev/null 2>&1 && J+=("$p")
  done
  # una JDK scompattata in /usr/lib/jvm stessa (release e bin/java al primo livello):
  # solo le sue voci, mai le cartelle dei pacchetti (java-*-openjdk-*, .jinfo)
  if [[ -f /usr/lib/jvm/release && -e /usr/lib/jvm/bin/java ]] && ! dpkg -S /usr/lib/jvm/release >/dev/null 2>&1; then
    for n in bin conf demo include jmods legal lib man sample jre src.zip release readme.txt \
             README.html Welcome.html DISCLAIMER ASSEMBLY_EXCEPTION THIRD_PARTY_README LICENSE COPYRIGHT; do
      p=/usr/lib/jvm/$n
      [[ -e "$p" ]] && ! dpkg -S "$p" >/dev/null 2>&1 && J+=("$p")
    done
  fi
  if [[ ${#J[@]} -gt 0 ]]; then
    users="$java_user"
    if [[ -z "$users" ]]; then
      for p in "${J[@]}"; do
        [[ -d "$p" ]] && host_proc "$p" && { users="un processo dell'host ($p)"; break; }
      done
    fi
    if [[ -n "$users" ]]; then
      echo "Java scompattata a mano: resta, la usa $users"
    else
      for p in "${J[@]}"; do
        echo "Java scompattata a mano: $p ($(size_of "$p"))"
        if $APPLY; then drop_alternatives "$p"; rm -rf "$p"; fi
      done
      run rmdir /opt/jdk 2>/dev/null || true
    fi
  fi
fi

# 8. Pacchetti che a una centralina col controller non servono, ognuno con la sua condizione

# Un dispositivo wifi o bluetooth, anche una chiavetta USB che non e' ancora wifi: molte
# chiavette Realtek partono come CD-ROM coi driver per Windows (0bda:1a2b, /dev/sr0) e le
# passa a wifi solo la regola udev di usb-modeswitch-data. Fermo cosi', niente wlan0, ma
# il wifi c'e' (Redmine #813). Riconosciuta dal nome in lsusb o da una regola di
# usb_modeswitch per il suo id
wifi_bt_present() {
  local d v p rules
  if compgen -G '/sys/class/net/*/wireless' >/dev/null || compgen -G '/sys/class/net/*/phy80211' >/dev/null \
     || compgen -G '/sys/class/bluetooth/*' >/dev/null; then return 0; fi
  if command -v lsusb >/dev/null \
     && lsusb </dev/null 2>/dev/null | grep -qiE 'wlan|wireless|wi-?fi|802\.11|bluetooth'; then return 0; fi
  rules=$(cat /usr/lib/udev/rules.d/40-usb_modeswitch.rules /lib/udev/rules.d/40-usb_modeswitch.rules 2>/dev/null)
  [[ -n "$rules" ]] || return 1
  for d in /sys/bus/usb/devices/*/idVendor; do
    v=$(cat "$d" 2>/dev/null) && p=$(cat "${d%/idVendor}/idProduct" 2>/dev/null) || continue
    grep -qF "ATTR{idVendor}==\"$v\", ATTR{idProduct}==\"$p\"" <<<"$rules" && return 0
  done
  return 1
}

ROOTS=(); GONE=""
if $PACCHETTI; then
  jdk=()
  for x in $(dpkg-query -W -f='${Package}\n' 'openjdk-*' 'default-jre*' 'default-jdk*' ca-certificates-java 2>/dev/null); do
    installed "$x" && jdk+=("$x")
  done
  if [[ ${#jdk[@]} -gt 0 && -n "$java_user" ]]; then echo "pacchetti: OpenJDK resta, lo usa $java_user"
  elif [[ ${#jdk[@]} -gt 0 ]]; then ROOTS+=("${jdk[@]}"); fi
  if installed linux-firmware; then
    if [[ "$K" != 4.9.* || ! -d /media/boot ]]; then echo "pacchetti: linux-firmware resta (kernel $K)"
    elif wifi_bt_present; then
      echo "pacchetti: linux-firmware resta, c'e' un dispositivo wifi o bluetooth"
    else ROOTS+=(linux-firmware); fi
  fi
  if installed nodejs; then
    u=$(unit_uses '/(node|nodejs|npm|npx|pm2|node-red|frontail)[ ;]' || true)
    if [[ -n "$u" ]]; then echo "pacchetti: nodejs resta, lo usa $u"; else ROOTS+=(nodejs); fi
  fi
  if installed samba; then
    if systemctl is-active --quiet smbd || systemctl is-enabled --quiet smbd 2>/dev/null; then
      echo "pacchetti: samba nativo resta, smbd e' attivo o abilitato"
    else
      for x in samba samba-common samba-common-bin samba-libs python3-samba samba-dsdb-modules samba-vfs-modules; do
        installed "$x" && ROOTS+=("$x")
      done
    fi
  fi
  if installed modemmanager; then
    if command -v mmcli >/dev/null && mmcli -L </dev/null 2>/dev/null | grep -q /Modem/; then
      echo "pacchetti: ModemManager resta, vede un modem"
    else ROOTS+=(modemmanager); fi
  fi
  if installed dkms; then
    echo "pacchetti: compilatori restano, c'e' dkms"
  else
    # gli attrezzi per costruire pacchetti Debian, installati a mano per compilare qualcosa,
    # e i -dev (intestazioni e librerie per compilare). Non systemd-dev: dalle versioni
    # recenti systemd ne dipende (e' fra i protetti)
    for x in build-essential gcc g++ cpp dpkg-dev fakeroot debhelper devscripts dh-autoreconf \
             dh-strip-nondeterminism lintian libtool autoconf automake autotools-dev cmake \
             $(dpkg-query -W -f='${Package}\n' 'gcc-*' 'g++-*' 'cpp-*' '*-dev' 2>/dev/null \
               | grep -E '^(gcc|g\+\+|cpp)-[0-9]+$|-dev$'); do
      installed "$x" && ROOTS+=("$x")
    done
  fi
  if dpkg-query -W -f='${Status}\n' 'nginx*' 2>/dev/null | grep -q "install ok installed"; then
    if systemctl is-active --quiet nginx || systemctl is-enabled --quiet nginx 2>/dev/null; then
      echo "pacchetti: nginx resta, e' attivo o abilitato"
    else
      for x in $(dpkg-query -W -f='${Package}\n' 'nginx*' 'libnginx-mod-*' 2>/dev/null); do installed "$x" && ROOTS+=("$x"); done
    fi
  fi
fi
ROOTS+=("${UNDICI_PKGS[@]}")
if [[ ${#ROOTS[@]} -gt 0 ]]; then
  # Restano: quello che serve al controller e agli script, quello che apt gia' oggi
  # darebbe per inutile (lo stato di prima), e Undici nativo finche' c'e'
  PROTECT="docker.io docker-ce docker-ce-cli containerd containerd.io runc docker-compose-v2
    docker-compose-plugin docker-buildx docker-buildx-plugin openvpn network-manager openssh-server
    openssh-client python3 python3-yaml python3-requests python3-urllib3 python3-certifi python3-idna
    python3-chardet curl wget ca-certificates xz-utils git rsync socat jq iw wpasupplicant ufw iptables
    nftables unattended-upgrades sudo cron vim nano htop zip unzip systemd-dev slirp4netns
    fuse-overlayfs usb-modeswitch usb-modeswitch-data"
  # usb-modeswitch arriva come raccomandato di ModemManager e se ne andava con lui da
  # orfano: al riavvio dopo una chiavetta wifi restava CD-ROM, e con lei create_ap e gli
  # Shelly del suo wifi (Redmine #813)
  # le chiavi dei repository (docker, sury, nodesource, ...): senza, apt update li rifiuta
  PROTECT+=" $(dpkg-query -W -f='${Package}\n' '*keyring*' 2>/dev/null | tr '\n' ' ')"
  if $undici_native || ! $UNDICI; then
    PROTECT+=" $(dpkg-query -W -f='${Package}\n' 'lighttpd*' 'php*' librxtx-java 'libmysqlclient*' mysql-common 2>/dev/null | tr '\n' ' ')"
    PROTECT+=" $(dpkg -l | awk '$1=="ii" && $2 ~ /:armhf$/ {print $2}' | tr '\n' ' ')"
  fi
  # e le librerie dei programmi compilati a mano (/usr/local, /opt): tolto il loro -dev,
  # apt le darebbe per orfane, ma servono a farli girare
  handmade=$(find /usr/local /opt -xdev -path /opt/docker_store -prune -o -type f \( -perm -u+x -o -name '*.so*' \) -print 2>/dev/null \
    | grep -v glmark2 | while read -r f; do [[ "$(head -c4 "$f" 2>/dev/null)" == $'\x7fELF' ]] && ldd "$f" 2>/dev/null; done \
    | awk '/=> \//{print $3}' | sort -u | while read -r l; do
        dpkg -S "$l" 2>/dev/null || dpkg -S "${l#/usr}" 2>/dev/null || dpkg -S "/usr$l" 2>/dev/null
      done | cut -d: -f1 | sort -u | tr '\n' ' ')
  protect=$( { LC_ALL=C apt-get -s autoremove </dev/null | awk '/^Remv/{print $2}'; printf '%s\n' $PROTECT $handmade; } \
             | sed 's/:arm64$//' | sort -u)
  # Cosa toglierebbe apt (simulazione); un errore di apt vuol dire "non si tocca",
  # e anche un pacchetto essenziale nell'elenco (apt -y poi si rifiuterebbe).
  # Il motivo del rifiuto resta in $remv_err (un file: remv gira in un sottoshell)
  remv_err=$(mktemp)
  remv() {
    local out; out=$(LC_ALL=C apt-get -s remove "$@" </dev/null 2>&1)
    if [[ $? -ne 0 ]]; then
      grep -E "^E:|: (Depends|PreDepends|Breaks|Conflicts):" <<<"$out" | sed 's/^ *//' | head -3 | tr '\n' ' ' >"$remv_err"
      return 1
    fi
    if grep -q "essential packages will be removed" <<<"$out"; then echo "toglierebbe pacchetti essenziali" >"$remv_err"; return 1; fi
    awk '/^Remv/{print $2}' <<<"$out" | sed 's/:arm64$//' | sort -u
  }
  # un candidato protetto non e' piu' candidato (systemd-dev fra i -dev)
  mapfile -t ROOTS < <(printf '%s\n' "${ROOTS[@]}" | grep -vxF -f <(printf '%s\n' $PROTECT $handmade))
  cand=$(printf '%s\n' "${ROOTS[@]}" | sed 's/:arm64$//' | sort -u)
  # Prima tutti insieme. Se apt rifiuta, o se si portano dietro un pacchetto che non e'
  # candidato (che dipende da loro: devscripts da dpkg-dev), si prova uno per uno e
  # restano quelli che apt non toglie da soli o che si portano dietro altro
  OK=("${ROOTS[@]}")
  while [[ ${#OK[@]} -gt 0 ]]; do
    if all=$(remv "${OK[@]}"); then
      extra=$(grep -vxF -f <(printf '%s\n' "$cand") <<<"$all" | sed '/^$/d')
      [[ -z "$extra" ]] && break
    else
      echo "pacchetti: tutti insieme apt li rifiuta ($(cat "$remv_err")): li provo uno per uno"
    fi
    new=()
    for r in "${OK[@]}"; do
      if ! one=$(remv "$r"); then echo "pacchetti: $r resta, apt da solo non lo toglie ($(cat "$remv_err"))"; continue; fi
      out_=$(grep -vxF -f <(printf '%s\n' "$cand") <<<"$one" | sed '/^$/d' | tr '\n' ' ')
      if [[ -n "${out_// /}" ]]; then echo "pacchetti: $r resta, toglierlo porterebbe via anche $out_"; continue; fi
      new+=("$r")
    done
    if [[ ${#new[@]} -eq ${#OK[@]} ]]; then echo "pacchetti: NON tolti, apt non li toglie insieme ($(cat "$remv_err"))"; OK=(); break; fi
    OK=("${new[@]}")
  done
  ROOTS=("${OK[@]}")
fi
if [[ ${#ROOTS[@]} -gt 0 ]]; then
  # i protetti passati ad apt come "da tenere" (nome+): restano anche le loro dipendenze
  keep=$(for x in $protect; do installed "$x" && echo "$x"; done | grep -vxF -f <(printf '%s\n' "$cand") | sed 's/$/+/' | tr '\n' ' ')
  FINAL=$(LC_ALL=C apt-get -s -o APT::Get::AutomaticRemove=1 remove "${ROOTS[@]}" $keep </dev/null | awk '/^Remv/{print $2}' \
            | sed 's/:arm64$//' | sort -u | grep -vxF -f <(printf '%s\n' "$protect") \
            | { cat; printf '%s\n' "${UNDICI_PKGS[@]}"; } | sed '/^$/d' | sort -u | tr '\n' ' ')
  if [[ -n "${FINAL// /}" ]]; then
    kb=$(dpkg-query -W -f='${Installed-Size}\n' $FINAL 2>/dev/null | awk '{s+=$1} END{print s+0}')
    echo "pacchetti: $(wc -w <<<"$FINAL") da togliere, circa $((kb/1024)) MB: $FINAL"
    # apt non deve togliere nulla oltre l'elenco
    sim=$(remv $FINAL | tr '\n' ' ')
    [[ "$sim" == "$FINAL" ]] && GONE=" $FINAL"
    if [[ "$sim" != "$FINAL" ]]; then
      echo "pacchetti: NON tolti, apt toglierebbe anche: $(comm -13 <(tr ' ' '\n' <<<"$FINAL" | sort) <(tr ' ' '\n' <<<"$sim" | sort) | tr '\n' ' ')"
    elif $APPLY; then
      boot_before=$(sha256sum /media/boot/* 2>/dev/null)
      # cio' che resta non deve diventare "inutile" per un autoremove futuro
      for x in $protect; do installed "$x" && echo "$x"; done | xargs -r apt-mark manual >/dev/null
      DEBIAN_FRONTEND=noninteractive apt-get remove --purge -y -q $FINAL </dev/null 2>&1 | grep -E "^(E:|W:)" || true
      if [[ "$(sha256sum /media/boot/* 2>/dev/null)" != "$boot_before" ]]; then
        echo "ATTENZIONE: /media/boot e' cambiata dopo la rimozione dei pacchetti: controllarla prima di riavviare"
      fi
      if ! dpkg -l | awk '$2 ~ /:armhf$/' | grep -q .; then
        dpkg --print-foreign-architectures | grep -qx armhf && dpkg --remove-architecture armhf && echo "architettura armhf tolta"
      fi
    fi
  fi
fi
if $UNDICI; then
  run systemctl daemon-reload
  [[ -L /etc/alternatives/java && ! -e /etc/alternatives/java ]] && run rm -f /etc/alternatives/java /usr/bin/java
fi

# 8b. Il repository NodeSource (openHABian lo metteva per frontail) quando nodejs non
#     c'e', o se ne va adesso: da li' non viene altro. Non dopo un aggiornamento
if $DOPO; then :
elif [[ "$(dpkg-query -W -f='${Status}' nodejs 2>/dev/null)" != *" installed" ]] \
   || { ! $APPLY && [[ "$GONE" == *" nodejs "* ]]; }; then
  drop_repo 'deb\.nodesource\.com'
fi

# 8c. /usr/lib/node_modules quando nodejs se ne e' andato adesso, al passo 8 (Redmine
#     #608): solo con --nativo, se il nativo se n'e' andato o non c'era piu'
if $NAT_DONE && [[ -d $NM && "$GONE" == *" nodejs "* ]]; then
  if $APPLY; then nm_clean; else echo "node_modules: $NM si guarda dopo la rimozione di nodejs (con --apply, nello stesso giro)"; fi
fi

# 9. Cache apt, journal, log ruotati
echo "cache apt: $(size_of /var/cache/apt), journal: $(size_of /var/log/journal)"
run apt-get clean </dev/null 2>&1 | grep -v apt-fast
# Tetto fisso al journal: il vacuum da solo non basta, un servizio in ciclo lo riporta a
# 1 GB in pochi giorni (Redmine #367). Solo se nessuno ne ha gia' messo uno
JC=/etc/systemd/journald.conf.d/arfea.conf
if ! grep -qsE '^[[:space:]]*SystemMaxUse=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/*.conf; then
  echo "journal: tetto fisso a 200 MB ($JC)"
  if $APPLY; then
    mkdir -p "${JC%/*}"
    printf '[Journal]\n# pulizia-post-migrazione.sh: il journal non supera i 200 MB\nSystemMaxUse=200M\n' > "$JC"
    systemctl restart systemd-journald
  fi
fi
run journalctl --vacuum-size=200M >/dev/null 2>&1 || true
# tranne la storia di apt e dpkg: pochi KB, ed e' l'unico modo di sapere poi quale
# pacchetto se n'e' andato e quando (Redmine #813)
run find /var/log -type f \( -name "*.gz" -o -name "*.[0-9]" -o -name "*.old" \) \
  ! -path '/var/log/apt/*' ! -name 'dpkg.log*' -delete 2>/dev/null || true

echo "disco prima: $before, dopo: $(df -h / | tail -1 | awk '{print $5" ("$4" liberi)"}')"
docker ps -a --format '{{.Names}} {{.Status}}' </dev/null | grep -v " Up " | sed 's/^/container non su: /' || true
}

main
