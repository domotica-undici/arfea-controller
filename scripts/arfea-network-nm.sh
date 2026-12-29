#!/bin/bash
###############################################################################
# arfea-network-nm.sh — passa la rete della centralina a NetworkManager
#
# Il controller gestisce LAN (DHCP/statico), wifi e access point di emergenza
# tramite NetworkManager. Armbian e Ubuntu Server nascono invece con netplan +
# systemd-networkd, che non sa né scansionare le reti wifi né fare da access
# point: questo script fa il passaggio, una volta sola per centralina.
#
# USO:
#   sudo ./scripts/arfea-network-nm.sh              # applica SUBITO, con rollback automatico
#   sudo ./scripts/arfea-network-nm.sh --boot       # prepara, diventa attivo al prossimo riavvio
#   sudo ./scripts/arfea-network-nm.sh --rollback   # torna a netplan/systemd-networkd
#
# Cosa fa:
#   1. installa network-manager, dnsmasq-base (DHCP dell'AP) e iw
#   2. scrive /etc/NetworkManager/conf.d/90-arfea.conf: NM non tocca le
#      interfacce di Docker e della VPN, e non fa NAT per l'AP
#   3. crea il profilo "arfea-lan" per la scheda cablata RIPRENDENDO la
#      configurazione in uso: stesso MAC e stesso client-id DHCP (il router
#      riassegna lo stesso IP), oppure lo stesso IP statico con gateway e DNS.
#      Col cavo scollegato la prende dalla configurazione di systemd-networkd
#   4. se il wifi collega la centralina al router (netplan o wpa_supplicant con
#      systemd-networkd), crea allo stesso modo il profilo "arfea-wifi" con la
#      stessa rete, la stessa password e lo stesso IP. Col profilo di NM un wifi
#      collegato ma senza indirizzo si ricollega da solo: systemd-networkd
#      aspettava e basta (Redmine #1347, #1352)
#   5. salva i file netplan in /var/backups/arfea-network/<data>/, li toglie da
#      /etc/netplan e disattiva systemd-networkd. I 90-NM-*.yaml restano: da
#      Ubuntu 23.10 sono i profili di NetworkManager stesso
#   6. attiva NM e verifica che ogni router raggiunto prima risponda ancora: se
#      entro 90 s non risponde ripristina tutto da solo. Con --boot la verifica
#      la fa un servizio al riavvio (arfea-network-verifica), con 4 minuti
#
# Una scheda wifi che fa da access point per altri dispositivi (create_ap,
# hostapd) non si tocca: resta fuori da NetworkManager. Se il suo indirizzo lo
# da' systemd-networkd lo script si ferma prima di cambiare qualcosa.
#
# Il passaggio vero gira in un'unità systemd transitoria: se la sessione SSH
# cade mentre la rete si riconfigura, il lavoro (e l'eventuale rollback)
# prosegue lo stesso. Log in /var/log/arfea-network.log.
# Idempotente: se LAN e wifi sono già di NetworkManager non fa nulla.
# Su una Raspberry Pi non fa nulla in nessun modo: la rete resta a Raspberry Pi OS.
###############################################################################

set -euo pipefail

BACKUP_ROOT=/var/backups/arfea-network
NM_CONF=/etc/NetworkManager/conf.d/90-arfea.conf
LAN_CON=arfea-lan
WIFI_CON=arfea-wifi
LOG=/var/log/arfea-network.log
UNIT=arfea-network-migrate
BOOT_UNIT=arfea-network-verifica     # controllo dopo il riavvio di --boot
VERIFY_SECONDS=90
BOOT_VERIFY_SECONDS=240

log() { echo "$(date +%F_%T) [arfea-network] $*" | tee -a "$LOG"; }
die() { log "ERRORE: $*"; exit 1; }

usage() {
  sed -n '/^# USO:/,/^#$/p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

[[ $EUID -eq 0 ]] || { echo "Va eseguito come root (sudo)" >&2; exit 1; }

MODE=now
case "${1:-}" in
  "")          MODE=now ;;
  --boot)      MODE=boot ;;
  --rollback)  MODE=rollback ;;
  --apply)     MODE=apply ;;     # interno: il passaggio vero, dentro l'unità transitoria
  --restore)   MODE=restore ;;   # interno: il ripristino, dentro l'unità transitoria
  --verifica)  MODE=verifica ;;  # interno: il controllo al primo avvio dopo --boot
  *)           usage ;;
esac

# ── Raspberry Pi: la rete resta a Raspberry Pi OS (Redmine #522) ─────────────
# Raspberry Pi OS ha gia' NetworkManager col suo profilo DHCP: non c'e' niente da
# passare, e il passaggio l'ha rotta (LAN DHCP presa per statica, profilo senza
# DNS perche' resolvectl non c'e', no-auto-default che toglie il profilo di
# serie: VPN giu'). Neanche --rollback: rimetterebbe systemd-networkd senza
# configurazione.
BOARD_MODEL=$(tr -d '\0' 2>/dev/null < /proc/device-tree/model || true)
if [[ "$BOARD_MODEL" == *"Raspberry Pi"* ]]; then
  log "$BOARD_MODEL: la rete resta a Raspberry Pi OS (NetworkManager di serie, DHCP), il controller non la gestisce"
  if [[ -f "$NM_CONF" ]] || nmcli -g NAME connection show 2>/dev/null | grep -qx "$LAN_CON"; then
    die "qui ci sono $NM_CONF o il profilo $LAN_CON di un passaggio precedente: vanno tolti (MANUALE §4.9)"
  fi
  exit 0
fi

# ── Scheda cablata ───────────────────────────────────────────────────────────
# Quella della route di default se è cablata, altrimenti la prima scheda fisica
# non wifi. Mai un'interfaccia virtuale (Docker, VPN, bridge).
detect_lan_if() {
  local dev
  dev=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  if [[ -n "$dev" && -e "/sys/class/net/$dev/device" && ! -e "/sys/class/net/$dev/wireless" ]]; then
    echo "$dev"; return
  fi
  for p in /sys/class/net/*; do
    dev=$(basename "$p")
    [[ -e "$p/device" && ! -e "$p/wireless" && "$(cat "$p/type")" == 1 ]] || continue
    echo "$dev"; return
  done
  return 0
}

# ── Schede wifi ──────────────────────────────────────────────────────────────
wifi_ifs() {
  local p
  for p in /sys/class/net/*; do
    [[ -e "$p/device" && ( -e "$p/wireless" || -e "$p/phy80211" ) ]] && basename "$p"
  done
  return 0
}

# Servizio che fa della scheda $1 un access point per altri dispositivi; vuoto se
# nessuno. Conta la configurazione, non il momento: col servizio fermo la scheda
# e' ferma, ma resta sua.
ap_service() {
  local dev=$1 u f
  for u in create_ap hostapd; do
    systemctl is-enabled --quiet "$u" 2>/dev/null || systemctl is-active --quiet "$u" 2>/dev/null || continue
    if [[ $u == create_ap ]]; then
      grep -qsE "^WIFI_IFACE=[\"']?${dev}[\"']?[[:space:]]*\$" /etc/create_ap.conf && { echo "$u"; return 0; }
    else
      for f in /etc/hostapd/*.conf /etc/hostapd.conf; do
        grep -qsE "^interface=${dev}[[:space:]]*\$" "$f" && { echo "$u"; return 0; }
      done
    fi
  done
  return 0
}

ap_on() { [[ "$(iw dev "$1" info 2>/dev/null | awk '$1 == "type" { print $2 }')" == AP ]]; }

# La scheda $1 fa da access point per altri dispositivi? L'access point di
# emergenza del controller (arfea-ap) non conta.
wifi_is_ap() {
  [[ -n "$(ap_service "$1")" ]] && return 0
  ap_on "$1" && [[ "$(nmcli -g GENERAL.CONNECTION device show "$1" 2>/dev/null)" != arfea-ap ]]
}

# File di wpa_supplicant con cui systemd-networkd tiene collegata la scheda $1
# al router; vuoto se il wifi non e' configurato cosi'.
wpa_conf() {
  local dev=$1
  if [[ -f "/run/netplan/wpa-$dev.conf" ]]; then
    echo "/run/netplan/wpa-$dev.conf"
  elif systemctl is-active --quiet "wpa_supplicant@$dev" 2>/dev/null \
       && [[ -f "/etc/wpa_supplicant/wpa_supplicant-$dev.conf" ]]; then
    echo "/etc/wpa_supplicant/wpa_supplicant-$dev.conf"
  fi
  return 0
}

# ── Config NetworkManager ────────────────────────────────────────────────────
# $1 = true: LAN e wifi restano ancora a systemd-networkd (fase transitoria/rollback)
write_nm_conf() {
  local keep_out=$1 extra="" dev
  if $keep_out; then
    [[ -n "$LAN_IF" ]] && extra+="interface-name:${LAN_IF};"
    [[ -n "$WIFI_IF" ]] && extra+="interface-name:${WIFI_IF};"
  fi
  # Le schede che fanno da access point non sono mai di NetworkManager.
  for dev in $AP_IFS; do extra+="interface-name:${dev};"; done
  mkdir -p "$(dirname "$NM_CONF")"
  cat > "$NM_CONF" <<EOF
# ARFEA — generato da arfea-network-nm.sh, non modificare a mano.
[main]
# Niente profili "Wired connection N" automatici: la LAN e' il profilo arfea-lan.
no-auto-default=*
# L'AP di emergenza serve solo a raggiungere la centralina: nessun NAT verso
# LAN/internet (e comunque la FORWARD di Docker e' DROP).
firewall-backend=none

[keyfile]
# Interfacce che non sono di NetworkManager: Docker e VPN.
unmanaged-devices=${extra}interface-name:docker*;interface-name:br-*;interface-name:veth*;interface-name:tun*;interface-name:wg*
EOF
  chmod 644 "$NM_CONF"
}

# Restart e non `nmcli general reload conf`: il reload non applica tutte le
# chiavi di [main] (firewall-backend restava quello vecchio fino al reboot, e
# l'AP provava a mettere regole NAT). Le connessioni attive NM le riprende.
#
# Ripartendo, NetworkManager spegne le schede che fino a quel momento credeva
# sue, anche se ci trasmette hostapd: il servizio resta attivo e l'access point
# non c'e' piu'. Si guarda, e se serve si fa ripartire il servizio.
nm_reload_conf() {
  local dev svc on=""
  for dev in $AP_IFS; do ap_on "$dev" && on+=" $dev"; done
  systemctl restart NetworkManager
  nm-online -s -q -t 30 2>/dev/null || true
  sleep 2
  for dev in $on; do
    ap_on "$dev" && continue
    svc=$(ap_service "$dev")
    [[ -n "$svc" ]] || { log "ATTENZIONE: l'access point su $dev si e' spento e non so chi lo accende"; continue; }
    systemctl restart "$svc" || true
    sleep 3
    if ap_on "$dev"; then
      log "Access point su $dev riacceso ($svc)"
    else
      log "ATTENZIONE: l'access point su $dev non riparte (journalctl -u $svc)"
    fi
  done
}

lan_managed_by_nm() {
  [[ -n "$LAN_IF" ]] || return 1
  command -v nmcli >/dev/null || return 1
  systemctl is-active --quiet NetworkManager || return 1
  local state
  state=$(nmcli -g GENERAL.STATE device show "$LAN_IF" 2>/dev/null || true)
  [[ "$state" != *unmanaged* && -n "$state" ]] && nmcli -g NAME connection show | grep -qx "$LAN_CON"
}

# ── Fotografia della configurazione in uso ───────────────────────────────────
# Valori di una chiave nel file .network di systemd-networkd della scheda ($1),
# separati da virgole: serve quando la scheda e' ferma (cavo scollegato).
networkd_conf() {
  local dev=$1 key=$2 file
  file=$(networkctl status "$dev" --no-pager 2>/dev/null | sed -n 's/^ *Network File: *//p' | head -1)
  [[ -n "$file" && -r "$file" ]] || return 0
  sed -n "s/^${key}=//p" "$file" | { grep -v ':' || true; } | paste -sd, -
}

# IPv4 della scheda $1 → IP_METHOD (dhcp|static|vuoto), IP_CID, IP_ADDRS, IP_GW, IP_DNS
capture_ipv4() {
  local dev=$1 idx lease
  idx=$(cat "/sys/class/net/$dev/ifindex")
  lease="/run/systemd/netif/leases/$idx"
  IP_METHOD="" IP_CID="" IP_GW="" IP_DNS=""
  IP_ADDRS=$(ip -4 -o addr show dev "$dev" scope global | awk '{print $4}' | paste -sd, -)
  if [[ -f "$lease" ]]; then
    IP_METHOD=dhcp
    # client-id usato da networkd (DUID+IAID): con lo stesso il router ridà lo stesso IP
    IP_CID=$(sed -n 's/^CLIENTID=//p' "$lease" | sed 's/../&:/g; s/:$//')
  elif ip -4 -o addr show dev "$dev" | grep -q dynamic; then
    IP_METHOD=dhcp
  elif [[ -n "$IP_ADDRS" ]]; then
    IP_METHOD=static
  fi
  if [[ -n "$IP_METHOD" ]]; then
    IP_GW=$(ip -4 route show default dev "$dev" 2>/dev/null | awk '{print $3; exit}')
    IP_DNS=$(resolvectl dns "$dev" 2>/dev/null | sed 's/^[^:]*: *//' | tr ' ' '\n' \
             | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | paste -sd, - || true)
    return 0
  fi
  # Scheda senza indirizzo (cavo scollegato): vale quello che ha scritto networkd.
  case "$(networkd_conf "$dev" DHCP)" in
    yes|true|ipv4|v4|both) IP_METHOD=dhcp ;;
    *)
      IP_ADDRS=$(networkd_conf "$dev" Address)
      if [[ -n "$IP_ADDRS" ]]; then
        IP_METHOD=static
        IP_GW=$(networkd_conf "$dev" Gateway | cut -d, -f1)
        IP_DNS=$(networkd_conf "$dev" DNS)
      fi ;;
  esac
  return 0
}

capture_lan() {
  LAN_MAC="" LAN_METHOD="" LAN_CID="" LAN_ADDRS="" LAN_GW="" LAN_DNS=""
  [[ -n "$LAN_IF" ]] || return 0
  LAN_MAC=$(cat "/sys/class/net/$LAN_IF/address")
  capture_ipv4 "$LAN_IF"
  LAN_METHOD=$IP_METHOD LAN_CID=$IP_CID LAN_ADDRS=$IP_ADDRS LAN_GW=$IP_GW LAN_DNS=$IP_DNS
  [[ -n "$LAN_METHOD" ]] && return 0
  # Una LAN mai configurata va in DHCP, ma solo se la centralina e' in rete col wifi.
  [[ -n "$WIFI_IF" ]] || die "$LAN_IF non ha indirizzi IPv4: non so che configurazione riprendere"
  LAN_METHOD=dhcp
}

# Reti wifi del file di wpa_supplicant $1: una riga per rete, tre campi in base64
# separati da spazi (nome, tipo di chiave, password). Esce con 3 se trova una
# rete che non sa portare (aziendale, chiavi diverse). Le password non passano
# mai dalla riga di comando di un programma, che si vede con ps.
wifi_networks() {
  python3 -I - "$1" <<'PY'
import base64, re, sys
def value(v):
    v = v.strip()
    if v.startswith('P"') and v.endswith('"'):          # stringa con sequenze \xNN, \", \\
        out, i, t = bytearray(), 0, v[2:-1].encode()
        while i < len(t):
            c = t[i:i+1]
            if c != b"\\": out += c; i += 1; continue
            e = t[i+1:i+2]
            if e == b"x": out.append(int(t[i+2:i+4], 16)); i += 4; continue
            out += {b"n": b"\n", b"r": b"\r", b"t": b"\t", b"e": b"\x1b"}.get(e, e); i += 2
        return bytes(out), True
    if v.startswith('"') and v.endswith('"') and len(v) >= 2:
        return v[1:-1].encode(), True
    return v.encode(), False
nets, cur = [], None
for line in open(sys.argv[1], encoding="utf-8", errors="surrogateescape"):
    t = line.strip()
    if t.startswith("#") or not t: continue
    if re.match(r"network\s*=\s*\{", t): cur = {}; continue
    if t == "}" and cur is not None: nets.append(cur); cur = None; continue
    if cur is not None and "=" in t:
        k, v = t.split("=", 1); cur[k.strip()] = v
ok = 0
for n in nets:
    ssid, quoted = value(n.get("ssid", ""))
    if not quoted and ssid: ssid = bytes.fromhex(ssid.decode())
    mgmt = n.get("key_mgmt", "WPA-PSK").split()
    if not ssid or n.get("mode", "0").strip() not in ("0", ""): sys.exit(3)
    if "NONE" in mgmt and "psk" not in n and "wep_key0" not in n: kind, key = "open", b""
    elif "psk" in n and ("WPA-PSK" in mgmt or "WPA-PSK-SHA256" in mgmt): kind, key = "wpa-psk", value(n["psk"])[0]
    elif "SAE" in mgmt and ("psk" in n or "sae_password" in n): kind, key = "sae", value(n.get("sae_password") or n["psk"])[0]
    else: sys.exit(3)
    hidden = b"yes" if n.get("scan_ssid", "0").strip() == "1" else b"no"
    print(*(base64.b64encode(x).decode() or "-" for x in (ssid, kind.encode(), key, hidden)))
    ok += 1
sys.exit(0 if ok else 3)
PY
}

capture_wifi() {
  WIFI_MAC="" WIFI_METHOD="" WIFI_CID="" WIFI_ADDRS="" WIFI_GW="" WIFI_DNS=""
  [[ -n "$WIFI_IF" ]] || return 0
  WIFI_MAC=$(cat "/sys/class/net/$WIFI_IF/address")
  capture_ipv4 "$WIFI_IF"
  WIFI_METHOD=${IP_METHOD:-dhcp} WIFI_CID=$IP_CID WIFI_ADDRS=$IP_ADDRS WIFI_GW=$IP_GW
  WIFI_DNS=$IP_DNS
  # In DHCP si riprendono solo i DNS scritti a mano: quelli del router arrivano da soli.
  [[ $WIFI_METHOD == dhcp ]] && WIFI_DNS=$(networkd_conf "$WIFI_IF" DNS)
  return 0
}

con_names() { nmcli -g NAME connection show 2>/dev/null; }

delete_wifi_profiles() {
  local n
  while read -r n; do
    [[ "$n" == "$WIFI_CON" || "$n" =~ ^${WIFI_CON}-[0-9]+$ ]] && nmcli connection delete "$n" >/dev/null 2>&1
  done < <(con_names)
  return 0
}

ip_args() {   # $1 = metodo, $2 = client-id, $3 = indirizzi, $4 = gateway, $5 = DNS → IP_ARGS
  if [[ "$1" == dhcp ]]; then
    IP_ARGS=(ipv4.method auto)
    [[ -n "$2" ]] && IP_ARGS+=(ipv4.dhcp-client-id "$2")
  else
    IP_ARGS=(ipv4.method manual ipv4.addresses "$3")
    [[ -n "$4" ]] && IP_ARGS+=(ipv4.gateway "$4")
  fi
  return 0
}

create_lan_profile() {
  [[ -n "$LAN_IF" ]] || return 0
  con_names | grep -qx "$LAN_CON" && nmcli connection delete "$LAN_CON" >/dev/null
  local args=(
    type ethernet con-name "$LAN_CON" ifname "$LAN_IF" autoconnect yes
    connection.autoconnect-priority 100
    ethernet.cloned-mac-address "$LAN_MAC"
    # La LAN vince sempre sul wifi: metrica piu' bassa per route e DNS.
    ipv4.route-metric 100 ipv6.route-metric 100
    ipv4.dns-priority 50 ipv6.dns-priority 50
    # IPv6 come prima (serve a Thread/Matter): link-local EUI-64 invariato.
    ipv6.method auto ipv6.addr-gen-mode eui64 ipv6.ip6-privacy 2
  )
  ip_args "$LAN_METHOD" "$LAN_CID" "$LAN_ADDRS" "$LAN_GW"
  args+=("${IP_ARGS[@]}")
  [[ "$LAN_METHOD" == static && -n "$LAN_DNS" ]] && args+=(ipv4.dns "$LAN_DNS")
  nmcli connection add "${args[@]}" >/dev/null
}

# Un profilo per ogni rete configurata, nello stesso ordine. Valori come quelli
# che scrive il controller (host_network.py): senza IPv4 il collegamento non e'
# riuscito e si rifa' (may-fail no), i tentativi non finiscono mai (retries 0),
# niente risparmio energia, che con le chiavette USB da' problemi.
# La scheda sa proteggere i pacchetti di servizio (802.11w)? Serve il cifrario CMAC.
# Senza, un collegamento che la chiede si aggancia e cade subito (Redmine #1364).
# Nel dubbio: si'.
pmf_supported() {
  local phy info
  phy=$(cat "/sys/class/net/$1/phy80211/name" 2>/dev/null) || return 0
  info=$(iw phy "$phy" info 2>/dev/null) || return 0
  [[ "$info" != *"Supported Ciphers"* || "$info" == *"(00-0f-ac:6)"* ]]
}

create_wifi_profiles() {
  [[ -n "$WIFI_IF" ]] || return 0
  local ssid kind key hidden name n=0 pmf=""
  pmf_supported "$WIFI_IF" || pmf=1      # 1 = spenta
  delete_wifi_profiles
  ip_args "$WIFI_METHOD" "$WIFI_CID" "$WIFI_ADDRS" "$WIFI_GW"
  while read -r ssid kind key hidden; do
    ssid=$(base64 -d <<<"$ssid"); kind=$(base64 -d <<<"$kind"); hidden=$(base64 -d <<<"$hidden")
    [[ "$key" == - ]] && key="" || key=$(base64 -d <<<"$key")
    n=$((n + 1)); name=$WIFI_CON; (( n > 1 )) && name="$WIFI_CON-$n"
    local args=(
      type wifi con-name "$name" ifname "$WIFI_IF" ssid "$ssid" autoconnect yes
      connection.autoconnect-priority $((51 - n))
      connection.autoconnect-retries 0
      802-11-wireless.cloned-mac-address "$WIFI_MAC"
      802-11-wireless.powersave 2
      802-11-wireless.hidden "$hidden"
      ipv4.route-metric 600 ipv6.route-metric 600
      ipv4.dns-priority 100 ipv6.dns-priority 100
      ipv4.may-fail no
      "${IP_ARGS[@]}"
    )
    [[ -n "$WIFI_DNS" ]] && args+=(ipv4.dns "$WIFI_DNS")
    [[ "$kind" != open ]] && args+=(wifi-sec.key-mgmt "$kind")
    [[ "$kind" == wpa-psk && -n "$pmf" ]] && args+=(wifi-sec.pmf "$pmf")
    nmcli connection add "${args[@]}" >/dev/null || return 1
    # La password da stdin: sulla riga di comando si vedrebbe con ps.
    if [[ "$kind" != open ]]; then
      printf 'set 802-11-wireless-security.psk %s\nsave persistent\nquit\n' "$key" \
        | nmcli connection edit "$name" >/dev/null 2>&1 || return 1
      [[ "$(nmcli -s -g 802-11-wireless-security.psk connection show "$name" 2>/dev/null)" == "$(nm_terse "$key")" ]] \
        || return 1
    fi
  done < <(wifi_networks "$BK/wpa.conf")
  (( n > 0 ))
}

# Come `nmcli -g` scrive un valore: ':' e '\' con la barra davanti.
nm_terse() { sed 's/[\\:]/\\&/g' <<<"$1"; }

# Il router $2 risponde dalla scheda $1? Molti non rispondono al ping: basta che
# abbiano risposto alla richiesta ARP che il ping fa partire.
gw_ok() {
  local dev=$1 gw=$2
  ping -c1 -W2 -I "$dev" "$gw" >/dev/null 2>&1 && return 0
  ip -4 neigh show "$gw" dev "$dev" 2>/dev/null | grep -qE 'lladdr .*(REACHABLE|DELAY|STALE)'
}

# Schede che prima raggiungevano il router, e che devono raggiungerlo ancora.
net_ok() {
  local dev gw
  for dev in ${VERIFY_IFS}; do
    gw=$(ip -4 route show default dev "$dev" 2>/dev/null | awk '{print $3; exit}')
    [[ -n "$gw" ]] && gw_ok "$dev" "$gw" || return 1
  done
  return 0
}

net_wait() {   # $1 = secondi
  local deadline=$((SECONDS + $1))
  while (( SECONDS < deadline )); do
    net_ok && return 0
    sleep 3
  done
  return 1
}

net_summary() {
  local dev out=""
  for dev in $LAN_IF $WIFI_IF; do
    out+="${out:+, }$dev $(ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4}' | paste -sd' ' - | sed 's/^$/senza indirizzo/')"
  done
  echo "$out"
}

# I file di netplan che descrivono la rete di prima. I 90-NM-*.yaml no: da Ubuntu
# 23.10 NetworkManager salva li' i SUOI profili, e toglierli cancellava arfea-lan
# appena creato (la rete tornava indietro, o con --boot spariva: Redmine #1352).
old_netplan() { find /etc/netplan -maxdepth 1 -name '*.yaml' ! -name '90-NM-*' 2>/dev/null; }

# netplan segna in udev (NM_UNMANAGED) le schede che ha dato a networkd, e per
# NetworkManager restano non sue anche a file tolti: si fanno rileggere.
release_from_netplan() {
  local dev
  command -v netplan >/dev/null && netplan generate 2>/dev/null || true
  udevadm control --reload 2>/dev/null || true
  for dev in $LAN_IF $WIFI_IF; do
    udevadm trigger --action=change "/sys/class/net/$dev" 2>/dev/null || true
  done
  udevadm settle --timeout=10 2>/dev/null || true
}

# Il controller, quando ripristina il wifi di netplan, toglie la scheda a
# NetworkManager (nmcli device set ... managed no), che se lo ricorda anche se
# riparte, fino al riavvio della centralina: qui la scheda torna sua (Redmine #1364).
take_for_nm() {
  local dev
  for dev in $LAN_IF $WIFI_IF; do
    [[ "$(nmcli -g GENERAL.STATE device show "$dev" 2>/dev/null)" == 10* ]] || continue
    nmcli device set "$dev" managed yes >/dev/null 2>&1 || true
  done
  sleep 2
}

# Tornando a netplan: NetworkManager ha lasciato la scheda, ma il suo wpa_supplicant
# puo' tenerla ancora aperta, e quello di netplan trova il posto occupato ed esce
# (Redmine #1364). Su D-Bus c'e' solo quello di NetworkManager.
free_from_nm() {
  local bus="busctl --auto-start=no call fi.w1.wpa_supplicant1 /fi/w1/wpa_supplicant1 fi.w1.wpa_supplicant1" path
  [[ -n "$WIFI_IF" ]] || return 0
  path=$($bus GetInterface s "$WIFI_IF" 2>/dev/null | cut -d'"' -f2) || true
  [[ "$path" == /* ]] && $bus RemoveInterface o "$path" >/dev/null 2>&1
  return 0
}

leave_networkd() {   # $1 = --now o niente
  systemctl disable $1 systemd-networkd.socket systemd-networkd.service >/dev/null 2>&1 || true
  systemctl disable systemd-networkd-wait-online.service >/dev/null 2>&1 || true
  [[ -n "$WIFI_IF" ]] || return 0
  systemctl disable $1 "wpa_supplicant@$WIFI_IF.service" >/dev/null 2>&1 || true
  [[ -n "$1" ]] && systemctl stop "netplan-wpa-$WIFI_IF.service" >/dev/null 2>&1
  return 0
}

# ── Passaggio (dentro l'unità transitoria) ──────────────────────────────────
apply_switch() {
  log "Passaggio a NetworkManager: ${LAN_IF:+LAN $LAN_IF}${WIFI_IF:+${LAN_IF:+, }wifi $WIFI_IF}..."
  # Da qui la rete e' senza gestore per qualche secondo: networkd lascia gli
  # indirizzi dove sono, NM li riprende coi profili arfea-lan e arfea-wifi.
  leave_networkd --now
  release_from_netplan
  write_nm_conf false
  nm_reload_conf
  take_for_nm
  if [[ -n "$LAN_IF" && "$(cat "/sys/class/net/$LAN_IF/carrier" 2>/dev/null)" == 1 ]]; then
    nmcli --wait 45 connection up "$LAN_CON" >/dev/null 2>&1 || true
  fi
  [[ -n "$WIFI_IF" ]] && { nmcli --wait 45 connection up "$WIFI_CON" ifname "$WIFI_IF" >/dev/null 2>&1 || true; }

  if net_wait "$VERIFY_SECONDS"; then
    log "OK: rete gestita da NetworkManager ($(net_summary)), router raggiungibile"
    echo ok > "$BK/result"
    return 0
  fi
  log "Il router non risponde dopo ${VERIFY_SECONDS}s ($(net_summary)): ROLLBACK"
  restore_from "$BK"
  echo rollback > "$BK/result"
  return 1
}

restore_from() {
  local bk=$1
  log "Ripristino netplan/systemd-networkd da $bk"
  # shellcheck disable=SC1091
  source "$bk/state"
  systemctl disable "$BOOT_UNIT.service" >/dev/null 2>&1 || true
  nmcli connection delete "$LAN_CON" >/dev/null 2>&1 || true
  delete_wifi_profiles
  cp -a "$bk/netplan/." /etc/netplan/ 2>/dev/null || true
  write_nm_conf true
  nm_reload_conf
  free_from_nm
  systemctl enable systemd-networkd-wait-online.service >/dev/null 2>&1 || true
  systemctl enable --now systemd-networkd.socket systemd-networkd.service >/dev/null 2>&1 || true
  if [[ -n "$WIFI_IF" && "${WPA_AT:-}" == 1 ]]; then
    systemctl enable --now "wpa_supplicant@$WIFI_IF.service" >/dev/null 2>&1 || true
  fi
  netplan apply 2>/dev/null || true
  local dev
  for dev in $LAN_IF $WIFI_IF; do networkctl reconfigure "$dev" 2>/dev/null || true; done
  # netplan apply riconfigura le schede: gli indirizzi tornano dopo qualche secondo
  if net_wait 60; then
    log "Ripristino completato: la rete e' di nuovo di systemd-networkd ($(net_summary))"
  else
    log "Ripristino completato, ma il router non risponde ancora ($(net_summary))"
  fi
}

# ═════════════════════════════════════════════════════════════════════════════

if [[ "$MODE" == apply || "$MODE" == restore || "$MODE" == verifica ]]; then
  BK=${2:?}
  LAN_IF="" WIFI_IF="" AP_IFS="" VERIFY_IFS=""
  # shellcheck disable=SC1091
  source "$BK/state"
  VERIFY_IFS=${VERIFY_IFS:-$LAN_IF}      # un backup di prima del wifi ha solo la LAN
fi

if [[ "$MODE" == apply ]]; then
  apply_switch
  exit $?
fi

if [[ "$MODE" == restore ]]; then
  restore_from "$BK"
  exit 0
fi

# Primo avvio dopo --boot: se il router non risponde si torna indietro da soli.
if [[ "$MODE" == verifica ]]; then
  systemctl disable "$BOOT_UNIT.service" >/dev/null 2>&1 || true
  if net_wait "$BOOT_VERIFY_SECONDS"; then
    log "OK dopo il riavvio: rete gestita da NetworkManager ($(net_summary)), router raggiungibile"
    echo ok > "$BK/result"
    exit 0
  fi
  log "Dopo il riavvio il router non risponde da ${BOOT_VERIFY_SECONDS}s ($(net_summary)): ROLLBACK"
  restore_from "$BK"
  echo rollback > "$BK/result"
  exit 1
fi

# Lancia "$@" di questo script in un'unità transitoria e ne aspetta la fine: la
# rete si riconfigura sotto i piedi della sessione SSH, che può cadere. Gira la
# copia nel backup: un aggiornamento del controller non la cambia a meta'.
run_detached() {
  systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
  cp "$(readlink -f "$0")" "$BK/arfea-network-nm.sh"
  systemd-run --unit="$UNIT" --collect --quiet /bin/bash "$BK/arfea-network-nm.sh" "$@"
  log "Avviato nell'unita' $UNIT. Se la sessione cade, riconnettersi: l'IP resta lo stesso."
  while systemctl is-active --quiet "$UNIT"; do sleep 2; done
}

if [[ "$MODE" == rollback ]]; then
  BK=$(find "$BACKUP_ROOT" -mindepth 2 -maxdepth 2 -name state 2>/dev/null | sort | tail -1)
  [[ -n "$BK" ]] || die "nessun backup in $BACKUP_ROOT"
  BK=${BK%/state}
  run_detached --restore "$BK"
  exit 0
fi

LAN_IF=$(detect_lan_if)
WIFI_IF="" AP_IFS="" WPA_AT=0
for dev in $(wifi_ifs); do
  if wifi_is_ap "$dev"; then
    AP_IFS+="${AP_IFS:+ }$dev"
  elif [[ -z "$WIFI_IF" && -n "$(wpa_conf "$dev")" ]]; then
    WIFI_IF=$dev
  fi
done
[[ -n "$LAN_IF" || -n "$WIFI_IF" ]] || die "nessuna scheda di rete cablata trovata"
[[ -n "$AP_IFS" ]] && log "$AP_IFS fa da access point per altri dispositivi: resta fuori da NetworkManager"

if [[ -z "$WIFI_IF" ]] && lan_managed_by_nm; then
  log "La LAN ($LAN_IF) e' gia' gestita da NetworkManager (profilo $LAN_CON): niente da fare"
  exit 0
fi

# Spegnendo systemd-networkd una scheda sua che non sappiamo portare resterebbe
# senza indirizzo: ci si ferma prima di toccare qualcosa.
if systemctl is-active --quiet systemd-networkd; then
  while read -r dev setup; do
    [[ "$dev" == "$LAN_IF" || "$dev" == "$WIFI_IF" || "$setup" == unmanaged || "$setup" == linger ]] && continue
    die "systemd-networkd gestisce anche $dev: il passaggio lo lascerebbe senza indirizzo, la rete resta com'e'"
  done < <(networkctl list --no-legend --no-pager 2>/dev/null | awk '{print $2, $NF}')
fi
# Un wifi gia' di NetworkManager ma scritto in netplan (renderer: NetworkManager)
# sparirebbe coi file di netplan.
if [[ -n "$(old_netplan)" ]] && command -v nmcli >/dev/null; then
  while IFS=: read -r name type; do
    [[ "$type" == 802-11-wireless && "$name" == netplan-* ]] \
      && die "il wifi '$name' e' di NetworkManager ma scritto in /etc/netplan: passaggio non previsto, la rete resta com'e'"
  done < <(nmcli -t -f NAME,TYPE connection show 2>/dev/null)
fi

[[ -n "$LAN_IF" ]] && log "Scheda cablata: $LAN_IF"
if [[ -n "$WIFI_IF" ]]; then
  log "Wifi collegato al router, gestito da systemd-networkd: $WIFI_IF"
  command -v python3 >/dev/null || die "manca python3: serve a leggere la configurazione del wifi"
  wifi_networks "$(wpa_conf "$WIFI_IF")" >/dev/null \
    || die "la rete wifi di $WIFI_IF usa un accesso che lo script non sa portare (aziendale?): la rete resta com'e'"
fi

# 1. Pacchetti. Prima dell'installazione LAN e wifi vanno esclusi da NM, che
#    altrimenti appena partito se li contenderebbe con systemd-networkd.
write_nm_conf true
missing=()
for p in network-manager dnsmasq-base iw; do
  dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
done
if (( ${#missing[@]} )); then
  log "Installazione ${missing[*]}..."
  DEBIAN_FRONTEND=noninteractive apt-get -y install "${missing[@]}" >>"$LOG" 2>&1 \
    || die "installazione pacchetti fallita (vedi $LOG)"
fi
systemctl enable --now NetworkManager >/dev/null 2>&1
nm_reload_conf

# 2. Fotografia della configurazione in uso + backup (con le password: solo root)
capture_lan
capture_wifi
VERIFY_IFS=""
for dev in $LAN_IF $WIFI_IF; do
  gw=$(ip -4 route show default dev "$dev" 2>/dev/null | awk '{print $3; exit}')
  [[ -n "$gw" ]] && gw_ok "$dev" "$gw" && VERIFY_IFS+="${VERIFY_IFS:+ }$dev"
done
[[ -n "$VERIFY_IFS" ]] || die "nessun router raggiungibile adesso: senza un riscontro non cambio la rete"
BK="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
umask 077
mkdir -p "$BK/netplan"
cp -a /etc/netplan/. "$BK/netplan/" 2>/dev/null || true
[[ -n "$WIFI_IF" ]] && cp "$(wpa_conf "$WIFI_IF")" "$BK/wpa.conf"
[[ -n "$WIFI_IF" && ! -f "/run/netplan/wpa-$WIFI_IF.conf" ]] && WPA_AT=1
for v in LAN_IF LAN_MAC LAN_METHOD LAN_CID LAN_ADDRS LAN_GW LAN_DNS \
         WIFI_IF WIFI_MAC WIFI_METHOD WIFI_CID WIFI_ADDRS WIFI_GW WIFI_DNS \
         WPA_AT AP_IFS VERIFY_IFS; do
  printf "%s='%s'\n" "$v" "${!v}"
done > "$BK/state"
cp "$(readlink -f "$0")" "$BK/arfea-network-nm.sh"
[[ -n "$LAN_IF" ]] && log "LAN in uso: $LAN_METHOD, MAC $LAN_MAC, IP ${LAN_ADDRS:-nessuno (cavo scollegato?)}, gw ${LAN_GW:-?}${LAN_CID:+, client-id $LAN_CID}"
[[ -n "$WIFI_IF" ]] && log "Wifi in uso: $WIFI_METHOD, MAC $WIFI_MAC, IP ${WIFI_ADDRS:-nessuno}, gw ${WIFI_GW:-?}"
log "Backup in $BK"

# 3. Via i file di netplan, poi i profili (salvati, non ancora attivi: la rete e'
#    ancora di networkd, che tiene in memoria la configurazione). In quest'ordine:
#    con due descrizioni della stessa scheda netplan rifiuta il profilo nuovo.
undo_profiles() {
  log "$1: rimetto i file di netplan, la rete non e' cambiata"
  nmcli connection delete "$LAN_CON" >/dev/null 2>&1 || true
  delete_wifi_profiles
  cp -a "$BK/netplan/." /etc/netplan/ 2>/dev/null || true
  command -v netplan >/dev/null && netplan generate 2>/dev/null || true
  exit 1
}
old_netplan | while read -r f; do rm -f "$f"; done
create_lan_profile || undo_profiles "Profilo $LAN_CON non creato"
create_wifi_profiles || undo_profiles "Profilo $WIFI_CON non creato"
for n in ${LAN_IF:+$LAN_CON} ${WIFI_IF:+$WIFI_CON}; do
  con_names | grep -qx "$n" || undo_profiles "Profilo $n non salvato"
done
log "Profili creati: $(con_names | grep -E "^($LAN_CON|$WIFI_CON(-[0-9]+)?)\$" | paste -sd' ' -)"

if [[ "$MODE" == boot ]]; then
  # Attivo al prossimo riavvio: networkd resta vivo fino ad allora, NM rilegge
  # la config (con LAN e wifi non piu' esclusi) solo quando riparte. Al riavvio
  # un servizio controlla che il router risponda, se no rimette tutto com'era.
  leave_networkd ""
  write_nm_conf false
  cat > "/etc/systemd/system/$BOOT_UNIT.service" <<EOF
[Unit]
Description=ARFEA: controllo della rete dopo il passaggio a NetworkManager
After=NetworkManager.service
[Service]
Type=oneshot
ExecStart=/bin/bash $BK/arfea-network-nm.sh --verifica $BK
[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "/etc/systemd/system/$BOOT_UNIT.service"
  systemctl daemon-reload
  systemctl enable "$BOOT_UNIT.service" >/dev/null 2>&1
  log "Pronto: al prossimo riavvio la rete sara' gestita da NetworkManager, con ritorno automatico se il router non risponde"
  exit 0
fi

# 4. Passaggio immediato in un'unità transitoria (sopravvive alla caduta di SSH)
run_detached --apply "$BK"
case "$(cat "$BK/result" 2>/dev/null)" in
  ok)       log "Fatto."; exit 0 ;;
  rollback) die "passaggio annullato: la rete e' tornata com'era (dettagli in $LOG)" ;;
  *)        die "esito sconosciuto, controllare $LOG e 'journalctl -u $UNIT'" ;;
esac
