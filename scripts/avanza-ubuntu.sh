#!/bin/bash
###############################################################################
# avanza-ubuntu.sh — Ubuntu alla versione dopo, senza perdere VPN e SSH (Redmine #1365)
#
# Gira SULLA CENTRALINA, da root. Porta Ubuntu da 20.04 a 22.04 e da 22.04 a
# 24.04 con do-release-upgrade, una versione e un riavvio per volta. Senza
# opzioni e' una prova a vuoto: dice cosa farebbe e cosa lo ferma, e non cambia
# niente.
#
# La VPN e' l'unica strada per arrivare in SSH alla centralina. Quindi:
#  - prima di toccare qualcosa arma il SOCCORSO, che parte dopo ogni avvio, ogni
#    5 minuti, finche' non dai --conferma:
#      rete  se la centralina non ha una rete, rimette a mano indirizzo e gateway
#            di prima sulla stessa scheda (riconosciuta dal MAC);
#      SSH   se sulla porta di SSH non risponde nessuno, lo fa ripartire, se
#            serve con la configurazione di prima;
#      VPN   se dopo 7 minuti il tunnel non c'e', ferma l'openvpn nuovo e fa
#            partire quello di prima (copiato con le sue librerie e la sua
#            configurazione). Se il nome del server non si risolve usa l'IP;
#  - durante l'aggiornamento apt non ferma VPN, rete, firewall e Docker, e una
#    sentinella rimette i file di /etc/openvpn se cambiano o spariscono;
#  - prima del riavvio controlla VPN, SSH, rete e avvio. Se una cosa non torna
#    NON riavvia: finche' non si riavvia la VPN e' quella di prima.
#
# Quello che il soccorso non puo' riparare: un kernel che non parte, una SD
# rotta, un cavo staccato. Il primo impianto si fa con qualcuno vicino.
#
# Uso, sulla centralina:
#   sudo bash avanza-ubuntu.sh                  # prova a vuoto
#   sudo bash avanza-ubuntu.sh --avanza         # una versione avanti, poi riavvia
#   sudo bash avanza-ubuntu.sh --stato          # com'e' andata, dopo il riavvio
#   sudo bash avanza-ubuntu.sh --conferma       # tutto bene: toglie il soccorso
#
# Opzioni:
#   --avanza          fa un passo. Se prima servono gli aggiornamenti della versione
#                     di adesso e chiedono un riavvio, si ferma a quello: si
#                     rilancia lo stesso comando
#   --senza-riavvio   (con --avanza e --riprendi) fa i controlli ma non riavvia
#   --riprendi        dopo un'interruzione o un controllo non passato: finisce
#                     l'aggiornamento, rifa' i controlli e riavvia
#   --stato           versione, VPN, rete, SSH, container e cosa ha fatto il soccorso
#   --conferma        toglie il soccorso e le copie con le chiavi della VPN, e
#                     riaccende i repository spenti (Docker) per la versione nuova
#   --anche-nativi    va avanti anche con servizi installati fuori da Docker
#                     (mosquitto, MariaDB, PHP, OpenHAB...), che cambiano versione
#   --senza-vpn       va avanti su una centralina senza VPN
###############################################################################
set -u   # niente pipefail: "openvpn --version" della 2.4 esce con 1 anche quando va
umask 077
export LC_ALL=C.UTF-8 TERM=${TERM:-dumb}

AV_DIR=/root/arfea-avanzamento
# In /var/lib e non in /opt: con openHABian /opt e' dell'utente openhab, che potrebbe
# sostituire la cartella, e da li' si esegue da root
SOCC=/var/lib/arfea-soccorso
STATO=$AV_DIR/stato.conf
POLICY=/usr/sbin/policy-rc.d
APTCONF=/etc/apt/apt.conf.d/99arfea-avanza-ubuntu
UPGCONF=/etc/update-manager/release-upgrades.d/arfea.cfg
PROMPT=/etc/update-manager/release-upgrades
GUARD_FLAG=/run/arfea-sentinella-vpn
UNIT=arfea-avanzamento
MARK="# ARFEA avanza-ubuntu.sh (Redmine #1365)"
CGARG=systemd.unified_cgroup_hierarchy=0
MIN_MB=3000
declare -A DOPO=([focal]=jammy [jammy]=noble)
declare -A NUMERO=([focal]=20.04 [jammy]=22.04 [noble]=24.04)

MODO=rilievo; RIAVVIA=true; NATIVI_OK=false; SENZA_VPN=false
ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --avanza) MODO=avanza ;;
    --riprendi) MODO=riprendi ;;
    --stato) MODO=stato ;;
    --conferma) MODO=conferma ;;
    --senza-riavvio) RIAVVIA=false ;;
    --anche-nativi) NATIVI_OK=true ;;
    --senza-vpn) SENZA_VPN=true ;;
    -h|--help) sed -n '2,/^####*$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "opzione sconosciuta: $1 (--help)"; exit 1 ;;
  esac
  shift
done

log()  { echo "$(date '+%F %T') [ubuntu] $*"; }
warn() { echo "$(date '+%F %T') [ubuntu] ATTENZIONE: $*"; }
die()  { echo "ERRORE: $*"; exit 1; }

[[ $EUID -eq 0 ]] || die "esegui come root: sudo bash $0"
. /etc/os-release
QUI=${VERSION_CODENAME:-?}
VERSO=${DOPO[$QUI]:-}
IO=$(readlink -f "$0")

# ═════════════════════════════════════════════════════════════════════════════
# COM'E' LA CENTRALINA
# ═════════════════════════════════════════════════════════════════════════════
VPN_UNITS=(); VPN_CONFS=(); VPN_IPS=()
vpn_leggi() {  # le VPN che girano: unita', file di configurazione, indirizzi
  VPN_UNITS=(); VPN_CONFS=(); VPN_IPS=()
  local u pid args cfg cd i
  while read -r u _; do
    [[ $u == openvpn@* || $u == openvpn-client@* ]] && VPN_UNITS+=("$u")
  done < <(systemctl list-units --type=service --state=running --no-legend --plain 'openvpn*' 2>/dev/null)
  for u in ${VPN_UNITS[@]+"${VPN_UNITS[@]}"}; do
    pid=$(systemctl show -p MainPID "$u" | cut -d= -f2)
    [[ ${pid:-0} -gt 0 ]] || continue
    mapfile -d '' -t args < "/proc/$pid/cmdline"
    cfg=""; cd=$(readlink "/proc/$pid/cwd")
    for i in "${!args[@]}"; do
      case "${args[$i]}" in
        --config) cfg=${args[$((i + 1))]} ;;
        --cd) cd=${args[$((i + 1))]} ;;
      esac
    done
    [[ -n $cfg ]] || continue
    [[ $cfg == /* ]] || cfg="$cd/$cfg"
    VPN_CONFS+=("$(readlink -f "$cfg")")
  done
  while read -r _ dev _ addr _; do
    [[ $dev =~ ^(tun|tap) ]] && VPN_IPS+=("${addr%/*}")
  done < <(ip -4 -o addr show 2>/dev/null)
  return 0
}
soccorso_vpn_attivo() { systemctl is-active --quiet arfea-soccorso-vpn-1.service 2>/dev/null; }

LAN_DEV=""; LAN_MAC=""; LAN_IP=""; LAN_GW=""; LAN_WIFI=false
lan_leggi() {  # la scheda con la rotta predefinita (non quella del soccorso)
  local r
  r=$(ip -4 route show default | grep -v 'metric 9999' | head -1)
  LAN_DEV=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$r")
  LAN_GW=$(sed -n 's/.* via \([^ ]*\).*/\1/p' <<<"$r")
  [[ -n $LAN_DEV ]] || return 1
  LAN_MAC=$(cat "/sys/class/net/$LAN_DEV/address" 2>/dev/null)
  LAN_IP=$(ip -4 -o addr show dev "$LAN_DEV" scope global | awk '{print $4; exit}')
  [[ -d /sys/class/net/$LAN_DEV/wireless || -e /sys/class/net/$LAN_DEV/phy80211 ]] && LAN_WIFI=true
  return 0
}
nm_uuid() { command -v nmcli >/dev/null && nmcli -g GENERAL.CON-UUID device show "$LAN_DEV" 2>/dev/null | head -1; }
nomi_scheda() { udevadm test-builtin net_id "/sys/class/net/$1" 2>/dev/null | sed -n 's/^ID_NET_NAME_[A-Z]*=//p'; }

kver() { uname -r | awk -F. '{printf "%d%03d", $1, $2}'; }
odroid() { [[ -f /media/boot/boot.ini ]]; }
# Coi cgroup v2, che da 22.04 sono la regola, un kernel prima del 4.15 non avvia
# nessun container (Redmine #290): serve l'argomento negli argomenti di avvio.
serve_cgroup() { (( $(kver) < 4015 )) && ! grep -q "$CGARG" /proc/cmdline; }

sshd_bin() { command -v sshd || echo /usr/sbin/sshd; }
ssh_porte() {  # se la configurazione e' rotta valgono le porte segnate dal soccorso
  local p; p=$("$(sshd_bin)" -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -un)
  [[ -n $p || ! -f $SOCC/soccorso.conf ]] || p=$(. "$SOCC/soccorso.conf"; tr ' ' '\n' <<<"$SSH_PORTE")
  echo "$p"
}
ssh_vale() {  # le regole di accesso che contano, per confrontarle prima e dopo
  mkdir -p /run/sshd
  "$(sshd_bin)" -T 2>/dev/null | grep -E '^(port|listenaddress|passwordauthentication|pubkeyauthentication|permitrootlogin|authorizedkeysfile|allowusers|allowgroups|denyusers|denygroups) ' | sort
}
ssh_risponde() {  # una connessione nuova arriva fino allo scambio delle chiavi?
  local p a
  for p in $(ssh_porte); do
    for a in 127.0.0.1 "${LAN_IP%/*}"; do
      [[ -n $a ]] && ssh-keyscan -T 8 -p "$p" "$a" 2>/dev/null | grep -q . && return 0
    done
  done
  return 1
}

# Repository di altri: si spengono, cosi' Docker e il kernel di Hardkernel
# restano quelli che funzionano.
repo_altri() {
  local f
  for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ -f $f ]] || continue
    grep -hE '^[[:space:]]*(deb|deb-src|URIs:)[[:space:]]' "$f" | grep -qvE 'https?://([a-z0-9.-]+\.)?ubuntu\.com/' && echo "$f"
  done
  return 0
}
servizi_nativi() {
  systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' \
    | grep -E '^(lighttpd|apache2|nginx|php[0-9.]*-fpm|mariadb|mysql|mosquitto|openhab2?|habapp|nodered|node-red|zigbee2mqtt|influxdb|grafana-server|postgresql(@.*)?)\.service$' \
    | sed 's/\.service$//'
  return 0
}

# Prova una configurazione senza rete (namespace vuoto) e senza toccare la VPN
# accesa: opzioni sconosciute, chiavi e certificati rifiutati, file che mancano
# fermano openvpn subito. Se dopo 15 secondi cerca ancora il server, e' accettata.
VPN_ERR=""
vpn_prova() {  # vpn_prova <configurazione> <comando openvpn...>
  local conf=$1 out rc=0; shift
  out=$(cd "$(dirname "$conf")" && timeout 15 unshare -n "$@" --cd "$(dirname "$conf")" --config "$conf" \
          --dev null --route-noexec --ifconfig-noexec --script-security 0 --verb 3 2>&1 </dev/null) || rc=$?
  (( rc == 124 )) && return 0
  VPN_ERR=$(grep -iE 'error|cannot|unrecognized|mismatch|too weak|unsupported|fatal' <<<"$out" | head -2 | cut -c1-200 | paste -sd' ')
  return 1
}

# ═════════════════════════════════════════════════════════════════════════════
# CONTROLLI PRIMA: cosa ferma l'aggiornamento e cosa va solo saputo
# ═════════════════════════════════════════════════════════════════════════════
FERMA=(); AVVISI=()
ferma()  { FERMA+=("$*"); }
avviso() { AVVISI+=("$*"); }
controlli_prima() {
  local c u mb nat pausa rel
  [[ ${ID:-} == ubuntu ]] || ferma "non e' Ubuntu (${PRETTY_NAME:-?})"
  [[ -f /etc/armbian-release ]] && ferma "e' Armbian: kernel e pacchetti di base sono suoi, e do-release-upgrade qui non e' provato"
  if [[ -z $VERSO ]]; then
    if [[ $QUI == noble ]]; then ferma "e' gia' a 24.04, dove ci si ferma"
    else ferma "da $QUI non e' previsto: lo script va da 20.04 a 22.04 e da 22.04 a 24.04"; fi
    return
  fi
  dpkg --audit | grep -q . && ferma "pacchetti lasciati a meta' (dpkg --audit): prima sudo dpkg --configure -a"
  mb=$(df -Pm / | awk 'NR == 2 {print $4}')
  (( mb >= MIN_MB )) || ferma "servono $MIN_MB MB liberi su /, ce ne sono $mb"

  vpn_leggi
  if soccorso_vpn_attivo; then
    ferma "la VPN gira col soccorso (l'openvpn di prima): prima va sistemata quella nuova"
  elif (( ${#VPN_UNITS[@]} == 0 || ${#VPN_IPS[@]} == 0 )); then
    if $SENZA_VPN; then avviso "nessuna VPN accesa: vado avanti per --senza-vpn"
    else ferma "nessuna VPN accesa col suo indirizzo. Se la centralina non ne ha: --senza-vpn"; fi
  else
    for c in "${VPN_CONFS[@]}"; do
      vpn_prova "$c" openvpn || ferma "la prova di $c non passa nemmeno con l'openvpn di adesso: $VPN_ERR"
      [[ $c == /etc/openvpn/* ]] || ferma "la configurazione $c sta fuori da /etc/openvpn: non prevista"
    done
  fi

  if ! lan_leggi; then ferma "nessuna rotta predefinita: non capisco da dove esce la centralina"
  elif $LAN_WIFI; then ferma "la centralina esce dal wifi ($LAN_DEV): il soccorso sa rimettere solo una rete col cavo"
  elif [[ ! -e /sys/class/net/$LAN_DEV/device ]]; then ferma "$LAN_DEV non e' una scheda di rete vera (bridge, vlan?): non prevista"
  elif [[ -z $LAN_IP || -z $LAN_GW ]]; then ferma "su $LAN_DEV mancano indirizzo o gateway"; fi

  [[ -n $(ssh_porte) ]] || ferma "sshd non legge la sua configurazione (sshd -T)"
  ssh_risponde || ferma "SSH non risponde nemmeno adesso su questa macchina"

  if serve_cgroup; then
    if odroid && grep -q '^setenv bootargs' /media/boot/boot.ini; then
      avviso "kernel $(uname -r): prima del riavvio aggiungo $CGARG in /media/boot/boot.ini, se no Docker non parte"
    else
      ferma "kernel $(uname -r) senza $CGARG, e non so dove scriverlo (niente /media/boot/boot.ini): Docker non partirebbe"
    fi
  fi

  for u in arfea-selfupdate arfea-pulizia arfea-network-install arfea-network-migrate arfea-network-verifica arfea-ripristino; do
    systemctl is-active --quiet "$u" 2>/dev/null && ferma "e' in corso $u: riprova quando ha finito"
  done
  if command -v docker >/dev/null; then
    pausa=$(docker ps --filter status=paused --format '{{.Names}}' 2>/dev/null | paste -sd' ')
    [[ -n $pausa ]] && ferma "container in pausa ($pausa): c'e' un backup in corso"
  fi
  nat=$(servizi_nativi | paste -sd' ')
  if [[ -n $nat ]]; then
    if $NATIVI_OK; then avviso "servizi fuori da Docker che cambiano versione: $nat"
    else ferma "servizi fuori da Docker che cambierebbero versione: $nat. Se va bene: --anche-nativi"; fi
  fi
  c=$(apt-mark showhold | paste -sd' '); [[ -n $c ]] && avviso "pacchetti bloccati, restano come sono: $c"
  c=$(repo_altri | xargs -r -n1 basename | paste -sd' ')
  [[ -n $c ]] && avviso "repository di altri, spenti fino a --conferma: $c"

  if command -v do-release-upgrade >/dev/null; then
    rel=$(prompt_lts_prova do-release-upgrade -c 2>&1 | sed -n "s/^New release '\([0-9.]*\).*/\1/p")
    if [[ -z $rel ]]; then avviso "do-release-upgrade non propone niente: con gli aggiornamenti della versione di adesso si riprova"
    elif [[ $rel != "${NUMERO[$VERSO]}"* ]]; then ferma "do-release-upgrade propone $rel invece di ${NUMERO[$VERSO]}"; fi
  else
    avviso "manca do-release-upgrade: lo installo (ubuntu-release-upgrader-core)"
  fi
}
# La proposta va letta come "solo LTS" anche se la centralina ha Prompt=never o
# normal: si guarda senza cambiare il file, e si dice.
prompt_lts_prova() {
  grep -q '^Prompt=lts' "$PROMPT" 2>/dev/null || { echo "New release '${NUMERO[$VERSO]}"; return 0; }
  "$@"
}

# ═════════════════════════════════════════════════════════════════════════════
# SOCCORSO
# ═════════════════════════════════════════════════════════════════════════════
soccorso_arma() {
  local bin loader f c d host ip n=0 confs=() ipconfs=()
  rm -rf "$SOCC.nuovo"; mkdir -m 755 "$SOCC.nuovo" "$SOCC.nuovo/lib" || return 1
  d=$SOCC.nuovo
  if (( ${#VPN_CONFS[@]} )); then
    bin=$(command -v openvpn || echo /usr/sbin/openvpn)
    cp -aL "$bin" "$d/openvpn" || return 1
    loader=$(ldd "$bin" | awk '$1 ~ /^\// && $1 ~ /ld-linux/ {print $1; exit}')
    [[ -n $loader ]] || { warn "soccorso: non trovo il caricatore di openvpn"; return 1; }
    basename "$loader" > "$d/LOADER"
    # col suo caricatore, le sue librerie e i moduli NSS gira anche sul sistema nuovo
    for f in $(ldd "$bin" | awk '/=>/ && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}') \
             /lib/*-linux-gnu*/libnss_{files,compat,dns}.so.2 /lib/*-linux-gnu*/libresolv.so.2; do
      if [[ -e $f ]]; then cp -aL "$f" "$d/lib/" || return 1; fi
    done
    [[ -f /etc/ssl/openssl.cnf ]] && cp -L /etc/ssl/openssl.cnf "$d/openssl.cnf"
    cp -a /etc/openvpn "$d/etc-openvpn" || return 1
    for c in "${VPN_CONFS[@]}"; do
      n=$((n + 1))
      f=etc-openvpn/${c#/etc/openvpn/}
      confs+=("$SOCC/$f")
      # la stessa configurazione con l'IP del server al posto del nome
      host=$(awk '$1 == "remote" {print $2; exit}' "$c")
      ip=$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1; exit}')
      [[ -n $ip ]] || { warn "soccorso: non risolvo il server della VPN"; ip=$host; }
      awk -v h="$host" -v i="$ip" '$1 == "remote" && $2 == h {$2 = i} {print}' "$d/$f" > "$d/$f.ip" || return 1
      ipconfs+=("$SOCC/$f.ip")
    done
    "$d/lib/$(cat "$d/LOADER")" --library-path "$d/lib" "$d/openvpn" --version 2>&1 | grep -q '^OpenVPN [0-9]' \
      || { warn "soccorso: l'openvpn copiato non parte"; return 1; }
    for c in "${VPN_CONFS[@]}"; do
      vpn_prova "$d/etc-openvpn/${c#/etc/openvpn/}.ip" env OPENSSL_CONF="$d/openssl.cnf" \
        "$d/lib/$(cat "$d/LOADER")" --library-path "$d/lib" "$d/openvpn" \
        || { warn "soccorso: l'openvpn copiato non accetta la sua configurazione: $VPN_ERR"; return 1; }
    done
  fi
  mkdir -p "$d/ssh"
  cp -a /etc/ssh/. "$d/ssh/" || return 1
  # Include /etc/ssh/sshd_config.d/... deve puntare alla copia
  sed "s#/etc/ssh/sshd_config\.d/#$SOCC/ssh/sshd_config.d/#" /etc/ssh/sshd_config > "$d/ssh/sshd_config.soccorso"
  { echo "$MARK"
    printf 'LAN_MAC=%q\nLAN_IP=%q\nLAN_GW=%q\n' "$LAN_MAC" "$LAN_IP" "$LAN_GW"
    printf 'SSH_PORTE=%q\n' "$(ssh_porte | paste -sd' ')"
    printf 'VPN_UNITS=%q\n' "${VPN_UNITS[*]-}"
    printf 'VPN_IPS=%q\n' "${VPN_IPS[*]-}"
    printf 'VPN_CONFS=%q\n' "${confs[*]-}"
    printf 'VPN_CONFS_IP=%q\n' "${ipconfs[*]-}"
    printf 'VPN_HOST=%q\n' "${host:-}"
  } > "$d/soccorso.conf"
  cat > "$d/soccorso.sh" <<'EOF'
#!/bin/bash
# ARFEA (avanza-ubuntu.sh, Redmine #1365): dopo l'aggiornamento di Ubuntu rimette
# in piedi rete, SSH e VPN se non sono tornate. Se ne va con --conferma.
S=/var/lib/arfea-soccorso
. $S/soccorso.conf || exit 0
di() { echo "$*"; echo "$(date '+%F %T') $*" >> /root/arfea-avanzamento/soccorso.log; }
su=$(awk '{print int($1)}' /proc/uptime)

# --- rete: nessuna rotta predefinita, a parte quella messa qui
if [[ -n $LAN_MAC ]] && ! ip -4 route show default | grep -v 'metric 9999' | grep -q .; then
  dev=""
  for d in /sys/class/net/*; do
    [[ -e $d/device && $(cat "$d/address" 2>/dev/null) == "$LAN_MAC" ]] && dev=${d##*/}
  done
  if [[ -z $dev ]]; then
    di "rete: non trovo la scheda $LAN_MAC"
  elif ! ip -4 route show default | grep -q "dev $dev .*metric 9999" || ! ip -4 -o addr show dev "$dev" | grep -q " ${LAN_IP%/*}/"; then
    ip link set "$dev" up; sleep 5
    ip addr replace "$LAN_IP" dev "$dev"
    ip route replace default via "$LAN_GW" dev "$dev" metric 9999 \
      && di "rete: nessuna rotta a $su s dall'avvio, rimessi a mano $LAN_IP e gateway $LAN_GW su $dev"
  fi
fi

# --- SSH: nessuno in ascolto sulle sue porte
ascolta() { ss -Hltn "sport = :$1" | grep -q .; }
for p in $SSH_PORTE; do
  ascolta "$p" && continue
  di "SSH: nessuno in ascolto sulla porta $p, lo faccio ripartire"
  systemctl reset-failed ssh.service ssh.socket 2>/dev/null
  systemctl restart ssh.service 2>/dev/null; sleep 3
  if ! ascolta "$p"; then
    systemctl stop ssh.socket ssh.service arfea-soccorso-ssh.service 2>/dev/null
    systemctl reset-failed arfea-soccorso-ssh.service 2>/dev/null
    # /run/sshd se ne va quando si ferma ssh.service: la rifa' questa unita'
    systemd-run --quiet --unit=arfea-soccorso-ssh -p Restart=always -p RestartSec=15 -p RuntimeDirectory=sshd -p RuntimeDirectoryMode=0755 \
      "$(command -v sshd || echo /usr/sbin/sshd)" -D -f $S/ssh/sshd_config.soccorso
    sleep 3
    if ascolta "$p"; then di "SSH: riparte con la configurazione di prima"; else di "SSH: non riparte (journalctl -u ssh)"; fi
  fi
done

# --- VPN. Durante l'aggiornamento ci pensa la sentinella
[[ -n $VPN_UNITS && ! -e /run/arfea-sentinella-vpn ]] || exit 0
vpn_su() {
  local ip n=0 ok=true
  for ip in $VPN_IPS; do n=$((n + 1)); ip -4 -o addr show | grep -q " inet $ip/" || ok=false; done
  $ok || (( $(ip -4 -o addr show | awk '$2 ~ /^(tun|tap)/' | wc -l) >= n ))
}
if vpn_su; then
  [[ -e /run/arfea-soccorso.visto ]] || { touch /run/arfea-soccorso.visto; di "VPN su a $su s dall'avvio$(systemctl is-active --quiet arfea-soccorso-vpn-1 && echo ", col soccorso")"; }
  exit 0
fi
(( su >= 420 )) || exit 0
ora=$(date +%s); cambio=$(cat /run/arfea-soccorso.cambio 2>/dev/null || echo 0)
if systemctl is-active --quiet arfea-soccorso-vpn-1; then
  # mezz'ora col soccorso e niente tunnel: si riprova con quella nuova
  (( ora - cambio >= 1800 )) || exit 0
  di "VPN: niente tunnel nemmeno col soccorso, riprovo con quella nuova"
  systemctl stop 'arfea-soccorso-vpn-*'; systemctl start $VPN_UNITS
  echo "$ora" > /run/arfea-soccorso.cambio; exit 0
fi
(( ora - cambio >= 900 )) || exit 0
confs=$VPN_CONFS
getent ahostsv4 "$VPN_HOST" >/dev/null 2>&1 || { confs=$VPN_CONFS_IP; di "VPN: il nome del server non si risolve, uso l'IP"; }
di "VPN: nessun tunnel a $su s dall'avvio, fermo $VPN_UNITS e faccio partire l'openvpn di prima"
systemctl stop $VPN_UNITS
n=0
for c in $confs; do
  n=$((n + 1)); systemctl reset-failed "arfea-soccorso-vpn-$n" 2>/dev/null
  systemd-run --quiet --unit="arfea-soccorso-vpn-$n" -p Restart=always -p RestartSec=15 --setenv=OPENSSL_CONF=$S/openssl.cnf \
    "$S/lib/$(cat $S/LOADER)" --library-path $S/lib $S/openvpn --cd "$(dirname "$c")" --config "$c"
done
echo "$ora" > /run/arfea-soccorso.cambio
EOF
  chmod 700 "$d/soccorso.sh"
  rm -rf "$SOCC"; mv "$d" "$SOCC" || return 1
  cat > /etc/systemd/system/arfea-soccorso.service <<EOF
$MARK
[Unit]
Description=ARFEA: rimette in piedi rete, SSH e VPN dopo l'aggiornamento di Ubuntu
[Service]
Type=oneshot
ExecStart=/bin/bash $SOCC/soccorso.sh
EOF
  cat > /etc/systemd/system/arfea-soccorso.timer <<EOF
$MARK
[Unit]
Description=ARFEA: controllo di rete, SSH e VPN (aggiornamento di Ubuntu)
[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=10s
[Install]
WantedBy=timers.target
EOF
  chmod 644 /etc/systemd/system/arfea-soccorso.{service,timer}
  systemctl daemon-reload
  systemctl enable --now arfea-soccorso.timer >/dev/null 2>&1
  sync
  systemctl is-enabled --quiet arfea-soccorso.timer || return 1
  log "soccorso armato: rete $LAN_IP, SSH $(ssh_porte | paste -sd' '), VPN ${VPN_IPS[*]-nessuna}"
}
soccorso_togli() {
  systemctl disable --now arfea-soccorso.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/arfea-soccorso.{service,timer}
  systemctl daemon-reload
  rm -rf "$SOCC" "$SOCC.nuovo"
}

# ═════════════════════════════════════════════════════════════════════════════
# DURANTE: apt non ferma cio' che serve per restare collegati
# ═════════════════════════════════════════════════════════════════════════════
GUARD_PID=""
sentinella_on() {
  local porta; porta=$(ssh_porte | head -1)
  touch "$GUARD_FLAG"
  # Con --riprendi la cartella puo' essere rovinata, o corretta apposta. Se la
  # configurazione che c'e' passa la prova vale quella, se no quella di prima.
  if [[ $MODO == avanza ]] || vpn_corretta; then
    rm -f "$AV_DIR"/vpn-file.*
    if [[ -d $SOCC/etc-openvpn ]]; then
      ( cd /etc/openvpn && find . -type f ! -name '*.dpkg-*' ! -name '*.ucf-*' | while IFS= read -r f; do
          dpkg -S "/etc/openvpn/${f#./}" >/dev/null 2>&1 || echo "$f"; done ) > "$AV_DIR/vpn-file.txt"
      ( cd /etc/openvpn && xargs -r -d '\n' -a "$AV_DIR/vpn-file.txt" sha256sum ) > "$AV_DIR/vpn-file.sha256"
    fi
  fi
  # Fra quando openssh-server si scompatta e quando si configura sshd e' fermo, e
  # possono passare parecchi minuti: lo rimette su il soccorso, insieme alla rete.
  ( while [[ -e $GUARD_FLAG ]]; do
      if ! ss -Hltn "sport = :$porta" | grep -q . || ! ip -4 route show default | grep -q .; then
        log "[sentinella] SSH o rete fermi: chiamo il soccorso"; systemctl start arfea-soccorso.service
      fi
      vpn_file_ok || { log "[sentinella] un file di /etc/openvpn e' cambiato o sparito: lo rimetto"; vpn_file_rimetti; }
      for u in ${VPN_UNITS[@]+"${VPN_UNITS[@]}"}; do
        systemctl is-active --quiet "$u" || { log "[sentinella] $u fermo: lo faccio ripartire"; systemctl start "$u"; }
      done
      sleep 5
    done ) &
  GUARD_PID=$!
  sync   # con la corrente che salta a meta' elenchi e copie devono essere gia' su disco
}
vpn_corretta() {  # i file di prima ci sono tutti e openvpn accetta la configurazione
  local f c
  [[ -s $AV_DIR/vpn-file.txt ]] || return 1
  while IFS= read -r f; do [[ -s /etc/openvpn/$f ]] || return 1; done < "$AV_DIR/vpn-file.txt"
  for c in ${VPN_CONFS[@]+"${VPN_CONFS[@]}"}; do vpn_prova "$c" openvpn || return 1; done
}
vpn_file_ok() { [[ ! -f $AV_DIR/vpn-file.sha256 ]] || ( cd /etc/openvpn && sha256sum -c --quiet "$AV_DIR/vpn-file.sha256" ) >/dev/null 2>&1; }
vpn_file_rimetti() { mkdir -p /etc/openvpn; ( cd "$SOCC/etc-openvpn" && xargs -r -d '\n' -a "$AV_DIR/vpn-file.txt" cp -a --parents -t /etc/openvpn ); }
protezioni_on() {
  local f
  mkdir -p "$AV_DIR"
  [[ -e $POLICY ]] && ! grep -qF "$MARK" "$POLICY" && cp -a "$POLICY" "$AV_DIR/policy-rc.d.prima"
  # apt chiede qui prima di fermare o riavviare un servizio: 101 vuol dire no.
  # SSH no: deve ripartire, se no il programma nuovo e il processo vecchio non si
  # parlano e una connessione nuova puo' non entrare. Nemmeno systemd-resolved: in
  # 24.04 e' un pacchetto a parte, e finche' non parte i nomi non si risolvono.
  cat > "$POLICY" <<EOF
#!/bin/sh
$MARK
for a in "\$@"; do
  case "\$a" in
    openvpn*|NetworkManager*|network-manager*|systemd-networkd*|networking*|networkd-dispatcher*|wpa_supplicant*|wpasupplicant*|ifup*|hostapd*|dnsmasq*|ufw*|docker*|containerd*) exit 101 ;;
  esac
done
exit 0
EOF
  chmod 755 "$POLICY"
  mkdir -p "${UPGCONF%/*}"
  printf 'Dpkg::Options { "--force-confdef"; "--force-confold"; };\nDPkg::Lock::Timeout "600";\n' > "$APTCONF"
  # niente rimozione dei pacchetti «obsoleti»: fra quelli ci sono dhclient e altre
  # cose da cui puo' dipendere la rete
  printf '[Distro]\nRemoveObsoletes=no\n' > "$UPGCONF"
  chmod 644 "$APTCONF" "$UPGCONF"
  systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null
  # Il pigz di 22.04 (lo installa Docker) non va con la zlib di 24.04: finche' non
  # si aggiorna anche lui l'initrd non si crea, e apt si ferma a meta'. Se manca,
  # mkinitramfs usa gzip e Docker il suo. Togliergli il permesso di esecuzione non
  # basta: la sh di Ubuntu lo trova lo stesso.
  for f in pigz unpigz; do
    [[ -f /usr/bin/$f ]] && mkdir -p "$AV_DIR/pigz" && mv -f "/usr/bin/$f" "$AV_DIR/pigz/"
  done
  sentinella_on
}
protezioni_off() {
  rm -f "$GUARD_FLAG"
  [[ -n $GUARD_PID ]] && { wait "$GUARD_PID" 2>/dev/null; GUARD_PID=""; }
  if grep -qsF "$MARK" "$POLICY"; then
    rm -f "$POLICY"
    [[ -f $AV_DIR/policy-rc.d.prima ]] && cp -a "$AV_DIR/policy-rc.d.prima" "$POLICY"
  fi
  rm -f "$APTCONF" "$UPGCONF"
  # pigz torna al suo posto se apt non ne ha messo uno nuovo, e solo se funziona
  if [[ -f $AV_DIR/pigz/pigz ]]; then
    if [[ ! -e /usr/bin/pigz && $(echo prova | "$AV_DIR/pigz/pigz" 2>/dev/null | gzip -dc 2>/dev/null) == prova ]]; then
      cp -a "$AV_DIR"/pigz/* /usr/bin/
    fi
    [[ -e /usr/bin/pigz ]] && rm -rf "$AV_DIR/pigz"
  fi
  [[ -f $AV_DIR/release-upgrades.prima ]] && mv "$AV_DIR/release-upgrades.prima" "$PROMPT"
  systemctl start apt-daily.timer apt-daily-upgrade.timer 2>/dev/null
  return 0
}

fotografia() {  # com'e' adesso cio' che si confronta prima del riavvio
  local d=$AV_DIR/prima
  rm -rf "$d"; mkdir -p "$d"
  tar -C / -czf "$d/etc.tar.gz" etc 2>/dev/null
  cp -a /etc/ssh "$d/ssh"
  ssh_vale > "$d/ssh.txt"
  for u in NetworkManager systemd-networkd networking systemd-resolved wpa_supplicant ufw docker containerd; do
    systemctl is-enabled --quiet "$u" 2>/dev/null && echo "$u"
  done > "$d/unita.txt"
  nm_uuid > "$d/nm-uuid.txt"
  nomi_scheda "$LAN_DEV" > "$d/nomi-scheda.txt"
  [[ -d /etc/netplan ]] && cp -a /etc/netplan "$d/netplan"
  cat /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null | awk '$1 == "nameserver" && $2 !~ /^127\./ && !v[$2]++' > "$d/dns.txt"
  [[ -f /etc/ufw/user.rules ]] && cat /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules 2>/dev/null | sha256sum > "$d/ufw.sha256"
  if odroid; then
    cp -a /media/boot/boot.ini "$d/"; [[ -f /media/boot/config.ini ]] && cp -a /media/boot/config.ini "$d/"
    ( cd /media/boot && find . -type f -print0 | sort -z | xargs -0 sha256sum ) > "$d/avvio.sha256"
  fi
  command -v docker >/dev/null && docker ps --format '{{.Names}}' 2>/dev/null | sort > "$d/container.txt"
  { printf 'DA=%q\nA=%q\nLAN_DEV=%q\n' "$QUI" "$VERSO" "$LAN_DEV"
    printf 'VPN_UNITS=(%s)\n' "${VPN_UNITS[*]-}"
    printf 'VPN_CONFS=(%s)\n' "${VPN_CONFS[*]-}"
    printf 'VPN_IPS=(%s)\n' "${VPN_IPS[*]-}"
  } > "$STATO"
}

nomi_ok() { getent ahostsv4 archive.ubuntu.com >/dev/null || getent ahostsv4 ports.ubuntu.com >/dev/null; }
# Un passo a 24.04 interrotto puo' lasciare la centralina senza systemd-resolved,
# e /etc/resolv.conf che punta a un file che non c'e': senza nomi apt non finisce.
nomi_ripara() {
  nomi_ok && return 0
  systemctl restart systemd-resolved 2>/dev/null; sleep 3
  nomi_ok && return 0
  log "i nomi non si risolvono: uso i DNS di prima finche' apt non ha finito"
  [[ -e $AV_DIR/resolv.conf.prima || -L $AV_DIR/resolv.conf.prima ]] || cp -a /etc/resolv.conf "$AV_DIR/resolv.conf.prima"
  rm -f /etc/resolv.conf
  { cat "$AV_DIR/prima/dns.txt" 2>/dev/null; echo "nameserver 1.1.1.1"; } > /etc/resolv.conf
  chmod 644 /etc/resolv.conf
  nomi_ok
}
nomi_rimetti() {  # il collegamento di prima torna solo se funziona
  [[ -e $AV_DIR/resolv.conf.prima || -L $AV_DIR/resolv.conf.prima ]] || return 0
  cp -a /etc/resolv.conf "$AV_DIR/resolv.conf.soccorso"
  rm -f /etc/resolv.conf; cp -a "$AV_DIR/resolv.conf.prima" /etc/resolv.conf
  systemctl restart systemd-resolved 2>/dev/null; sleep 3
  if nomi_ok; then rm -f "$AV_DIR/resolv.conf.prima" "$AV_DIR/resolv.conf.soccorso"; return 0; fi
  rm -f /etc/resolv.conf; mv "$AV_DIR/resolv.conf.soccorso" /etc/resolv.conf
  return 1
}

# ═════════════════════════════════════════════════════════════════════════════
# CONTROLLI DOPO: se uno non passa non si riavvia
# ═════════════════════════════════════════════════════════════════════════════
NO=()
no() { NO+=("$*"); }
avvio_prepara() {  # argomenti di avvio e modulo del firewall per i kernel vecchi
  local f=/media/boot/boot.ini n
  if serve_cgroup && ! grep -q "$CGARG" "$f" 2>/dev/null; then
    n=$(grep -n '^setenv bootargs' "$f" 2>/dev/null | tail -1 | cut -d: -f1)
    [[ -n $n ]] || return 0
    sed -i "${n}a setenv bootargs \"\${bootargs} $CGARG\"" "$f"
    ( cd /media/boot && sha256sum ./boot.ini ) > "$AV_DIR/boot.ini.sha256"
    log "avvio: aggiunto $CGARG in $f (l'originale in $AV_DIR/prima/boot.ini)"
  fi
  if (( $(kver) < 5000 )) && grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null \
     && [[ ! -f /etc/systemd/system/ufw.service.d/arfea-ip6tables.conf ]]; then
    mkdir -p /etc/systemd/system/ufw.service.d
    printf '# ARFEA (Redmine #300): sul kernel 4.9 ip6_tables non si carica da solo\n[Service]\nExecStartPre=-/sbin/modprobe ip6_tables\n' \
      > /etc/systemd/system/ufw.service.d/arfea-ip6tables.conf
    chmod 755 /etc/systemd/system/ufw.service.d; chmod 644 /etc/systemd/system/ufw.service.d/arfea-ip6tables.conf
    systemctl daemon-reload
    log "firewall: ip6_tables si carica prima di ufw (kernel $(uname -r))"
  fi
}
controlli_dopo() {  # controlli_dopo <versione che ci deve essere>
  local d=$AV_DIR/prima c u v k drv uuid t
  umask 077
  NO=()
  . "$STATO"; . /etc/os-release
  lan_leggi || no "rete: la rotta predefinita non c'e' piu'"
  [[ $VERSION_CODENAME == "$1" ]] || no "sistema: e' ancora $VERSION_CODENAME, doveva essere $1"
  dpkg --audit | grep -q . && no "pacchetti lasciati a meta' (dpkg --audit)"
  apt-get check >/dev/null 2>&1 || no "dipendenze rotte (apt-get check)"

  # VPN
  vpn_file_ok || { vpn_file_rimetti; warn "rimessi i file di /etc/openvpn"; }
  for c in ${VPN_CONFS[@]+"${VPN_CONFS[@]}"}; do
    if vpn_prova "$c" openvpn; then
      log "VPN: $c accettata da $(openvpn --version 2>/dev/null | head -1 | cut -d' ' -f1-2)"
    else no "VPN: l'openvpn nuovo non accetta $c: $VPN_ERR"; fi
  done
  for u in ${VPN_UNITS[@]+"${VPN_UNITS[@]}"}; do
    systemctl enable "$u" >/dev/null 2>&1 || no "VPN: $u non parte all'avvio"
    systemctl is-active --quiet "$u" || no "VPN: $u e' fermo"
  done
  systemctl is-enabled --quiet arfea-soccorso.timer && [[ -x $SOCC/soccorso.sh ]] || no "soccorso: non e' armato"

  # SSH
  if ! diff -q <(ssh_vale) "$d/ssh.txt" >/dev/null; then
    warn "SSH: le regole di accesso sono cambiate, rimetto quelle di prima (le nuove in $AV_DIR/ssh-nuova)"
    rm -rf "$AV_DIR/ssh-nuova"; cp -a /etc/ssh "$AV_DIR/ssh-nuova"
    cp -a "$d/ssh/sshd_config" /etc/ssh/sshd_config
    [[ -d $d/ssh/sshd_config.d ]] && { rm -rf /etc/ssh/sshd_config.d; cp -a "$d/ssh/sshd_config.d" /etc/ssh/; }
    systemctl daemon-reload; systemctl try-reload-or-restart ssh.service 2>/dev/null
    diff -q <(ssh_vale) "$d/ssh.txt" >/dev/null || no "SSH: le regole di accesso non sono quelle di prima (diff con $d/ssh.txt)"
  fi
  "$(sshd_bin)" -t 2>/dev/null || no "SSH: sshd rifiuta la sua configurazione (sshd -t)"
  systemctl is-enabled --quiet ssh.service 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null \
    || systemctl enable ssh.service >/dev/null 2>&1 || no "SSH: non parte all'avvio"
  if systemctl is-active --quiet arfea-soccorso-ssh; then
    systemctl stop arfea-soccorso-ssh
    if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then systemctl restart ssh.socket; else systemctl restart ssh.service; fi
    sleep 2
    ssh_risponde || { systemctl start arfea-soccorso.service; no "SSH: riparte solo col soccorso (journalctl -u ssh)"; }
  fi
  ssh_risponde || no "SSH: una connessione nuova non entra"

  # rete
  while read -r u; do
    systemctl is-enabled --quiet "$u" 2>/dev/null || { systemctl enable "$u" >/dev/null 2>&1 && warn "$u riacceso all'avvio"; }
    systemctl is-enabled --quiet "$u" 2>/dev/null || no "$u non parte piu' all'avvio"
  done < "$d/unita.txt"
  for u in NetworkManager systemd-networkd; do
    if ! grep -qx "$u" "$d/unita.txt" && systemctl is-enabled --quiet "$u" 2>/dev/null; then
      systemctl disable "$u" >/dev/null 2>&1; warn "$u arrivato con l'aggiornamento: spento, la rete resta a chi l'aveva"
    fi
  done
  nomi_rimetti && nomi_ok || no "rete: i nomi non si risolvono (DNS): resolvectl status"
  uuid=$(cat "$d/nm-uuid.txt")
  if [[ -n $uuid ]] && ! grep -rqsF "$uuid" /etc/NetworkManager/system-connections /etc/netplan /run/NetworkManager/system-connections /usr/lib/NetworkManager/system-connections; then
    no "rete: il profilo di NetworkManager della LAN ($uuid) non c'e' piu'"
  fi
  if [[ -d $d/netplan ]]; then
    for c in "$d"/netplan/*.yaml; do
      [[ -f $c ]] && ! cmp -s "$c" "/etc/netplan/${c##*/}" && no "rete: /etc/netplan/${c##*/} e' cambiato o sparito"
    done
    if command -v netplan >/dev/null; then
      t=$(mktemp -d); mkdir -p "$t/etc"; cp -a /etc/netplan "$t/etc/"
      netplan generate --root-dir "$t" >/dev/null 2>&1 || no "rete: netplan non accetta la configurazione (sudo netplan generate)"
      rm -rf "$t"
    fi
  fi
  if grep -qx "$LAN_DEV" "$d/nomi-scheda.txt" && ! nomi_scheda "$LAN_DEV" | grep -qx "$LAN_DEV"; then
    no "rete: dopo il riavvio la scheda $LAN_DEV puo' cambiare nome in $(nomi_scheda "$LAN_DEV" | paste -sd'/')"
  fi
  if [[ -f $d/ufw.sha256 ]]; then
    cat /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules 2>/dev/null | sha256sum | cmp -s - "$d/ufw.sha256" \
      || no "firewall: le regole di ufw sono cambiate"
  fi

  # avvio
  avvio_prepara
  if odroid; then
    c=$( { cat "$d/avvio.sha256"; cat "$AV_DIR/boot.ini.sha256" 2>/dev/null; } | awk '{s[$2] = $0} END {for (f in s) print s[f]}' \
          | ( cd /media/boot && sha256sum -c --quiet 2>/dev/null ) | cut -d: -f1 | paste -sd' ')
    [[ -z $c ]] || no "avvio: cambiati in /media/boot: $c"
    [[ -d /lib/modules/$(uname -r) ]] || no "avvio: mancano i moduli del kernel $(uname -r)"
    serve_cgroup && ! grep -q "$CGARG" /media/boot/boot.ini && no "avvio: manca $CGARG in boot.ini"
  else
    k=$(ls -1v /boot/vmlinuz-* 2>/dev/null | tail -1); v=${k#/boot/vmlinuz-}
    if [[ -z $k ]]; then no "avvio: nessun kernel in /boot"
    else
      [[ -s /boot/initrd.img-$v ]] || no "avvio: manca /boot/initrd.img-$v"
      drv=$(basename "$(readlink -f "/sys/class/net/$LAN_DEV/device/driver/module")")
      [[ $drv == module || -d /lib/modules/$v ]] || no "avvio: mancano i moduli del kernel $v"
      [[ $drv == module ]] || modinfo -k "$v" "$drv" >/dev/null 2>&1 || no "avvio: il kernel $v non ha il modulo della scheda di rete ($drv)"
    fi
  fi
  (( ${#NO[@]} == 0 ))
}
chiudi() {  # controlli e riavvio
  local poi=$1 attesa=$2
  if ! controlli_dopo "$attesa"; then
    echo; echo "NON RIAVVIO. La centralina gira ancora con VPN, rete e Docker di prima. Da sistemare:"
    printf '  ✗ %s\n' "${NO[@]}"
    echo "Poi: sudo bash $AV_DIR/avanza-ubuntu.sh --riprendi"
    echo "Fino ad allora non riavviare a mano, e non fermare la VPN."
    return 1
  fi
  log "controlli passati: ${VPN_UNITS[*]:+VPN, }SSH, rete e avvio"
  protezioni_off; trap - EXIT
  sync
  if ! $RIAVVIA; then log "non riavvio. $poi"; return 0; fi
  log "riavvio. $poi"
  sleep 5; systemctl reboot
}
dopo_riavvio() { $RIAVVIA || echo "Quando vuoi: sudo systemctl reboot. "; }

# ═════════════════════════════════════════════════════════════════════════════
# I MODI
# ═════════════════════════════════════════════════════════════════════════════
in_unita() {  # il lavoro va in un'unita' systemd: se cade SSH, va avanti
  [[ -n ${ARFEA_AV_UNIT:-} ]] && return 0
  systemctl is-active --quiet $UNIT && die "l'aggiornamento e' gia' in corso: journalctl -fu $UNIT"
  mkdir -p "$AV_DIR"
  [[ $IO == "$AV_DIR/avanza-ubuntu.sh" ]] || install -m 700 "$IO" "$AV_DIR/avanza-ubuntu.sh"
  systemctl reset-failed $UNIT >/dev/null 2>&1
  systemd-run --quiet --unit=$UNIT --setenv=ARFEA_AV_UNIT=1 --setenv=HOME=/root --setenv=TERM=dumb \
    /bin/bash "$AV_DIR/avanza-ubuntu.sh" ${ARGS[@]+"${ARGS[@]}"} || die "non riesco ad avviare l'unita' $UNIT"
  echo "Partito nell'unita' $UNIT: va avanti anche se cade la connessione."
  echo "  per seguirlo:  sudo journalctl -fu $UNIT     (Ctrl+C non lo ferma)"
  echo "  il log intero: $AV_DIR/avanzamento.log"
  [[ -t 1 ]] && exec journalctl -fu $UNIT -n 20
  exit 0
}
stampa_controlli() {
  local x
  for x in ${AVVISI[@]+"${AVVISI[@]}"}; do echo "  · $x"; done
  for x in ${FERMA[@]+"${FERMA[@]}"}; do echo "  ✗ $x"; done
}
ambiente_apt() {
  umask 022   # i file di sistema si creano coi permessi di sempre; le copie con le chiavi sono gia' fatte
  export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none UCF_FORCE_CONFFOLD=1 NEEDRESTART_SUSPEND=1
}

case "$MODO" in
rilievo)
  vpn_leggi; lan_leggi
  controlli_prima
  echo "Centralina:  $(hostname), ${PRETTY_NAME:-?}, kernel $(uname -r)"
  [[ -n $VERSO ]] && echo "Passo:       ${NUMERO[$QUI]} -> ${NUMERO[$VERSO]}"
  echo "Spazio su /: $(df -Pm / | awk 'NR == 2 {print $4}') MB liberi (ne servono $MIN_MB)"
  echo "Rete:        ${LAN_DEV:-?} ${LAN_IP:-?}, gateway ${LAN_GW:-?}"
  echo "VPN:         ${VPN_UNITS[*]-nessuna} ${VPN_IPS[*]-}"
  echo "SSH:         porta $(ssh_porte | paste -sd' ')"
  stampa_controlli
  if (( ${#FERMA[@]} )); then echo "Cosi' non parte. Prova a vuoto: non e' cambiato niente."; exit 1; fi
  echo "Si puo' fare: sudo bash $0 --avanza$($SENZA_VPN && echo ' --senza-vpn')$($NATIVI_OK && echo ' --anche-nativi')"
  echo "Prova a vuoto: non e' cambiato niente. Prima di partire: un backup, e qualcuno vicino alla centralina."
  ;;

avanza)
  if [[ -z ${ARFEA_AV_UNIT:-} ]]; then
    controlli_prima; stampa_controlli
    (( ${#FERMA[@]} )) && die "non parto, e non ho cambiato niente"
    in_unita
  fi
  exec > >(tee -a "$AV_DIR/avanzamento.log") 2>&1
  log "da ${PRETTY_NAME} verso ${NUMERO[$VERSO]:-?}"
  controlli_prima; stampa_controlli
  (( ${#FERMA[@]} )) && die "non parto, e non ho cambiato niente"
  rm -f "$AV_DIR/boot.ini.sha256"
  soccorso_arma || { soccorso_togli; die "il soccorso non e' pronto: mi fermo, il sistema e' quello di prima"; }
  fotografia
  trap protezioni_off EXIT
  ambiente_apt; protezioni_on
  while read -r f; do
    [[ -n $f ]] && mv "$f" "$f.disabled-arfea" && log "repository spento fino a --conferma: ${f##*/}"
  done < <(repo_altri)
  apt-get update -o APT::Update::Error-Mode=any && nomi_ok || die "apt-get update non riuscito: niente e' stato aggiornato"
  command -v do-release-upgrade >/dev/null || apt-get -y install ubuntu-release-upgrader-core || die "non installo ubuntu-release-upgrader-core"
  log "aggiornamenti di ${NUMERO[$QUI]}..."
  apt-get -y dist-upgrade || die "aggiornamenti non riusciti: NON riavvio, la VPN gira ancora. Poi: --riprendi"
  apt-get clean
  # do-release-upgrade non parte se un aggiornamento aspetta il riavvio. Quel
  # riavvio e' anche la prova che la centralina torna, col sistema di prima.
  if [[ -e /run/reboot-required ]]; then
    log "gli aggiornamenti di ${NUMERO[$QUI]} chiedono un riavvio"
    chiudi "$(dopo_riavvio)Poi rilancia: sudo bash $AV_DIR/avanza-ubuntu.sh ${ARGS[*]}" "$QUI"; exit $?
  fi
  if ! grep -q '^Prompt=lts' "$PROMPT" 2>/dev/null; then
    [[ -f $PROMPT ]] && cp -a "$PROMPT" "$AV_DIR/release-upgrades.prima"
    printf '[DEFAULT]\nPrompt=lts\n' > "$PROMPT"
  fi
  log "do-release-upgrade verso ${NUMERO[$VERSO]} (puo' durare piu' di un'ora)..."
  do-release-upgrade -f DistUpgradeViewNonInteractive </dev/null
  log "do-release-upgrade ha finito (uscita $?)"
  apt-get clean
  chiudi "$(dopo_riavvio)Poi, dalla VPN: sudo bash $AV_DIR/avanza-ubuntu.sh --stato" "$VERSO"
  ;;

riprendi)
  [[ -f $STATO && -d $AV_DIR/prima && -d $SOCC ]] || die "non c'e' niente da riprendere"
  in_unita
  exec > >(tee -a "$AV_DIR/avanzamento.log") 2>&1
  . "$STATO"
  log "riprendo il passo ${NUMERO[$DA]} -> ${NUMERO[$A]}"
  trap protezioni_off EXIT
  ambiente_apt; protezioni_on
  dpkg --configure -a
  nomi_ripara || die "i nomi non si risolvono: apt non puo' finire. NON riavvio"
  # il secondo giro basta quando un pacchetto aspettava un altro
  apt-get -y -f install || { dpkg --configure -a; apt-get -y -f install; } || die "apt-get -f install non riuscito: NON riavvio"
  meta=$DA
  if grep -rqsw "$A" /etc/apt/sources.list /etc/apt/sources.list.d/ --include='*.list' --include='*.sources'; then
    apt-get update -o APT::Update::Error-Mode=any && apt-get -y dist-upgrade || die "aggiornamento non finito: NON riavvio"
    if [[ $A == noble ]] && grep -qx systemd-resolved "$AV_DIR/prima/unita.txt" && ! dpkg-query -W -f '${Status}' systemd-resolved 2>/dev/null | grep -q 'ok installed'; then
      apt-get -y install systemd-resolved || die "non installo systemd-resolved: NON riavvio"
    fi
    apt-get clean; meta=$A
  fi
  if [[ $meta == "$DA" ]]; then
    [[ -e /run/reboot-required ]] || RIAVVIA=false
    dopo="Il passo a ${NUMERO[$A]} non era cominciato: rilancia sudo bash $AV_DIR/avanza-ubuntu.sh --avanza"
  else dopo="$(dopo_riavvio)Poi, dalla VPN: sudo bash $AV_DIR/avanza-ubuntu.sh --stato"; fi
  chiudi "$dopo" "$meta"
  ;;

stato)
  vpn_leggi; lan_leggi
  echo "Sistema:   ${PRETTY_NAME}, kernel $(uname -r), acceso da $(uptime -p | sed 's/^up //')"
  systemctl is-active --quiet $UNIT && echo "           l'aggiornamento e' in corso: sudo journalctl -fu $UNIT"
  if soccorso_vpn_attivo; then echo "VPN:       gira col SOCCORSO, ${VPN_IPS[*]-ancora senza tunnel}. Quella nuova va guardata: sudo journalctl -b -u 'openvpn@*'"
  else echo "VPN:       ${VPN_UNITS[*]-nessuna} ${VPN_IPS[*]-senza tunnel}, $(openvpn --version 2>/dev/null | head -1 | cut -d' ' -f1-2)"; fi
  if [[ -n $LAN_DEV ]]; then echo "Rete:      $LAN_DEV $LAN_IP"
  else echo "Rete:      $(ip -4 route show default | grep -q 'metric 9999' && echo 'rimessa a mano dal SOCCORSO: la configurazione della LAN va guardata' || echo 'nessuna rotta')"; fi
  ssh_risponde && echo "SSH:       risponde$(systemctl is-active --quiet arfea-soccorso-ssh && echo ', col SOCCORSO')" || echo "SSH:       NON risponde"
  if [[ -f $AV_DIR/prima/container.txt ]] && command -v docker >/dev/null; then
    m=$(docker ps --format '{{.Names}}' 2>/dev/null | sort | comm -13 - "$AV_DIR/prima/container.txt" | paste -sd' ')
    echo "Container: $([[ -n $m ]] && echo "MANCANO $m" || echo "$(wc -l < "$AV_DIR/prima/container.txt") accesi, come prima")"
  fi
  m=$(systemctl --failed --no-legend --plain | awk '{print $1}' | paste -sd' '); [[ -n $m ]] && echo "Servizi in errore: $m"
  if [[ -d $SOCC ]]; then
    echo "Soccorso:  armato. Cosa ha fatto:"
    tail -n 8 "$AV_DIR/soccorso.log" 2>/dev/null | sed 's/^/  /'
    if soccorso_vpn_attivo || systemctl is-active --quiet arfea-soccorso-ssh || [[ -z $LAN_DEV ]]; then
      echo "Qualcosa gira col soccorso: non riavviare e non confermare finche' non e' sistemato."
    else
      echo "Se e' tutto a posto: sudo bash $AV_DIR/avanza-ubuntu.sh --conferma"
      [[ -n $VERSO ]] && echo "Per il passo dopo, a ${NUMERO[$VERSO]}: sudo bash $AV_DIR/avanza-ubuntu.sh --avanza"
    fi
  else echo "Soccorso:  non armato"; fi
  ;;

conferma)
  [[ -d $SOCC ]] || die "il soccorso non e' armato: niente da confermare"
  systemctl is-active --quiet $UNIT && die "l'aggiornamento e' in corso"
  . $SOCC/soccorso.conf; prima_units=$VPN_UNITS
  vpn_leggi; lan_leggi
  soccorso_vpn_attivo && die "la VPN gira col soccorso: se lo tolgo adesso resti fuori. Prima va sistemata quella nuova"
  [[ -z $prima_units || ( ${#VPN_UNITS[@]} -gt 0 && ${#VPN_IPS[@]} -gt 0 ) ]] || die "la VPN non e' su: il soccorso resta"
  [[ -n $LAN_DEV ]] || die "la rete e' quella rimessa dal soccorso: il soccorso resta"
  systemctl is-active --quiet arfea-soccorso-ssh && die "SSH gira col soccorso: il soccorso resta"
  ssh_risponde || die "SSH non risponde: il soccorso resta"
  [[ -f $STATO ]] && { . "$STATO"; [[ $QUI == "$A" ]] || warn "il passo a ${NUMERO[$A]} non e' finito: il sistema e' ${NUMERO[$QUI]:-$QUI}"; }
  protezioni_off
  rm -f "$AV_DIR"/resolv.conf.*
  # i repository spenti tornano per la versione nuova, ognuno solo se risponde
  for f in /etc/apt/sources.list.d/*.disabled-arfea; do
    [[ -f $f ]] || continue
    b=${f%.disabled-arfea}; t=$(mktemp -d); chmod 755 "$t"; cp "$f" "$t/${b##*/}"; chmod 644 "$t/${b##*/}"
    sed -i -E "s/\b(focal|jammy)\b/$QUI/g" "$t/${b##*/}"
    if apt-get update -o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts="$t" -o APT::Get::List-Cleanup=0 -o APT::Update::Error-Mode=any >/dev/null 2>&1; then
      cat "$t/${b##*/}" > "$b"; chmod 644 "$b"; rm -f "$f"; log "repository riacceso per $QUI: ${b##*/}"
    else warn "repository ancora spento, non risponde per $QUI: ${f##*/}"; fi
    rm -rf "$t"
  done
  soccorso_togli
  rm -rf "$AV_DIR/prima" "$AV_DIR/ssh-nuova" "$AV_DIR"/vpn-file.* "$STATO" "$AV_DIR/boot.ini.sha256" "$AV_DIR/policy-rc.d.prima"
  log "soccorso tolto, con le copie delle chiavi della VPN. Resta il log in $AV_DIR"
  ;;
esac
