#!/bin/bash
###############################################################################
# sicurezza-host.sh: gira SULLA centralina, da root (Redmine #776, #779).
#
#   sicurezza-host.sh aggiornamenti rilievo     # cosa c'e' oggi, cosa si installerebbe
#   sicurezza-host.sh aggiornamenti applica     # aggiornamenti automatici solo di sicurezza
#   sicurezza-host.sh aggiornamenti rollback-rilievo | rollback
#   sicurezza-host.sh rilievo                   # sola lettura: problemi rimasti dal vecchio stack
#   sicurezza-host.sh cestini rilievo|cancella  # cartelle .deleted nei dati (Redmine #797)
#   sicurezza-host.sh password-openhab rilievo|applica  # password banali di OpenHAB (#799)
#   sicurezza-host.sh servizi-vecchi rilievo|togli [forza]  # Samba e ser2net (#807)
#   sicurezza-host.sh chiavi-vpn rilievo|applica  # chiavi della VPN leggibili da tutti (#1239)
#
# La copia sull'host sicurezza-centraline.sh (dal PC, per la flotta); la lanciano
# anche install.sh e preparaArfea-raspberry.sh nelle installazioni
# nuove. La config degli aggiornamenti sta solo qui.
#
# AGGIORNAMENTI. Si installa unattended-upgrades e lo si limita agli archivi di
# sicurezza della distribuzione (Ubuntu -security ed ESM, Debian-Security), con
# un file in /etc/apt/apt.conf.d che azzera le origini di serie (#clear) e mette
# le nostre. Restano fuori, anche se arriva un aggiornamento di sicurezza:
#   - Docker (docker-ce, docker.io, containerd, runc, buildx, compose): un
#     aggiornamento riavvia il demone e con lui tutti i container; col docker.io
#     di Ubuntu il client nuovo non parla col demone vecchio finche' qualcuno non
#     lo riavvia a mano;
#   - kernel, firmware, dtb, u-boot, initramfs, busybox, grub, pacchetti di
#     Armbian e della Raspberry: un kernel o un initrd sbagliato non fa ripartire
#     la centralina (sulle C4 col kernel 4.9 l'initrd va in lz4, Redmine #397);
#   - openvpn: la VPN e' l'unica strada per arrivare alla centralina;
#   - NetworkManager, wpasupplicant, hostapd, dnsmasq, netplan, ufw, nftables,
#     apparmor, cloud-init: riavviati, possono far cadere rete, access point,
#     firewall o le regole di Docker;
#   - Java, MariaDB/MySQL, lighttpd, PHP, mosquitto nativi (Undici e OpenHAB
#     nativi): un servizio di produzione non si riavvia da solo.
# Mai riavvii automatici; needrestart, se c'e', durante gli aggiornamenti
# automatici elenca soltanto (NEEDRESTART_MODE=l). Cadenza: ogni giorno; sulle
# Raspberry ogni settimana (i timer di apt erano spenti per le scritture sulla
# microSD: le liste di apt sono decine di MB, una volta alla settimana bastano
# per gli aggiornamenti di sicurezza).
#
# L'ultima riga e' sempre "ESITO|<stato>|<nota>" (la legge sicurezza-centraline.sh).
###############################################################################
set -u
CMD=${1:-}; MODE=${2:-}
DATA=/opt/docker_store
CONF=/etc/apt/apt.conf.d/52arfea-aggiornamenti-sicurezza
DROPIN=/etc/systemd/system/apt-daily-upgrade.service.d/52-arfea.conf
STATO=/var/lib/arfea/aggiornamenti-sicurezza.stato
TIMERS=(apt-daily.timer apt-daily-upgrade.timer)

# Pacchetti esclusi (espressioni regolari, come le usa unattended-upgrades:
# confronto dall'inizio del nome). Il perche' e' nell'intestazione.
ESCLUSI=(
  'linux-' 'armbian-' 'firmware-' 'raspberrypi-' 'raspi-' 'rpi-' 'libraspberrypi'
  'u-boot' 'flash-kernel' 'initramfs-tools' 'busybox' 'dracut' 'grub' 'shim' 'odroid'
  'docker' 'containerd' 'runc'
  'openvpn' 'network-manager' 'netplan' 'wpasupplicant' 'hostapd' 'dnsmasq'
  'ufw' 'nftables' 'netfilter-persistent' 'iptables-persistent' 'apparmor' 'cloud-init'
  'openjdk' 'zulu' 'temurin' 'mariadb' 'mysql' 'galera' 'lighttpd' 'php' 'mosquitto'
)

log() { echo "   $*"; }
esito() { echo "ESITO|$1|$2"; exit 0; }
[[ $EUID -eq 0 ]] || esito "errore" "serve root"
command -v python3 >/dev/null 2>&1 || esito "errore" "manca python3"

. /etc/os-release 2>/dev/null
OS_ID=${ID:-?}; OS_VER=${VERSION_ID:-}; OS_CODE=${VERSION_CODENAME:-}
OS_NOME=${PRETTY_NAME:-?}
raspberry() {
  [[ ${ARFEA_FINTA_RASPBERRY:-} == 1 ]] && return 0      # solo per le prove in container
  grep -qi 'raspberry pi' /proc/device-tree/model 2>/dev/null
}
con_systemd() { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

# "stato|testo": supportato | lts | esm | fuori | sconosciuto
supporto() {
  python3 - "$OS_ID" "$OS_VER" "$OS_CODE" <<'PY'
import sys, datetime
i, v, c = sys.argv[1], sys.argv[2], sys.argv[3]
D = datetime.date
oggi = D.today()
cod = {'stretch': '9', 'buster': '10', 'bullseye': '11', 'bookworm': '12', 'trixie': '13'}
if i in ('debian', 'raspbian'):
    v = v or cod.get(c, '')
    v = v.split('.')[0]
# (fine del supporto normale, fine di LTS/ESM)
tab = {
    ('ubuntu', '18.04'): (D(2023, 5, 31), D(2028, 4, 30)),
    ('ubuntu', '20.04'): (D(2025, 5, 31), D(2030, 4, 30)),
    ('ubuntu', '22.04'): (D(2027, 6, 1), D(2032, 4, 30)),
    ('ubuntu', '24.04'): (D(2029, 5, 31), D(2034, 4, 30)),
    ('ubuntu', '26.04'): (D(2031, 5, 31), D(2036, 4, 30)),
    ('debian', '9'): (D(2020, 7, 6), D(2022, 6, 30)),
    ('debian', '10'): (D(2022, 9, 10), D(2024, 6, 30)),
    ('debian', '11'): (D(2024, 8, 14), D(2026, 8, 31)),
    ('debian', '12'): (D(2026, 6, 10), D(2028, 6, 30)),
    ('debian', '13'): (D(2028, 8, 9), D(2030, 6, 30)),
}
k = ('debian' if i == 'raspbian' else i, v)
if k not in tab:
    print('sconosciuto|non so fino a quando e\' supportato')
    sys.exit()
fine, lts = tab[k]
m = lambda d: '{:02d}/{}'.format(d.month, d.year)
if oggi <= fine:
    print('supportato|supportato fino al {}'.format(m(fine)))
elif oggi <= lts and k[0] == 'debian':
    print('lts|in LTS fino al {}: aggiornamenti di sicurezza solo per una parte dei pacchetti'.format(m(lts)))
elif oggi <= lts:
    print('esm|FUORI dal supporto standard dal {}: aggiornamenti di sicurezza solo con Ubuntu Pro (ESM), fino al {}'.format(m(fine), m(lts)))
else:
    print('fuori|FUORI SUPPORTO dal {}: nessun aggiornamento di sicurezza'.format(m(lts)))
PY
}

uu_versione() { dpkg-query -W -f='${Status} ${Version}\n' unattended-upgrades 2>/dev/null | awk '$3=="installed" {print $4}'; }
# 0 se la versione di unattended-upgrades capisce le espressioni regolari nelle esclusioni
uu_recente() { dpkg --compare-versions "${1:-0}" ge 1.0; }

testo_conf() {
  local per=1 e
  raspberry && per=7
  echo "// ARFEA (Redmine #776): aggiornamenti automatici SOLO di sicurezza."
  echo "// Scritto da sicurezza-host.sh: non modificare a mano, si toglie con"
  echo "// sicurezza-centraline.sh aggiornamenti --rollback. Il perche' delle"
  echo "// esclusioni e' nell'intestazione di scripts/sicurezza-host.sh."
  echo '#clear Unattended-Upgrade::Allowed-Origins;'
  echo '#clear Unattended-Upgrade::Origins-Pattern;'
  echo 'Unattended-Upgrade::Origins-Pattern {'
  echo '    "origin=Ubuntu,archive=${distro_codename}-security,label=Ubuntu";'
  echo '    "origin=UbuntuESM,archive=${distro_codename}-infra-security";'
  echo '    "origin=UbuntuESMApps,archive=${distro_codename}-apps-security";'
  echo '    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";'
  echo '    "origin=Debian,codename=${distro_codename},label=Debian-Security";'
  echo '};'
  echo 'Unattended-Upgrade::Package-Blacklist {'
  for e in "${ESCLUSI[@]}"; do echo "    \"$e\";"; done
  echo '};'
  echo 'Unattended-Upgrade::Automatic-Reboot "false";'
  echo 'Unattended-Upgrade::Automatic-Reboot-WithUsers "false";'
  echo 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";'
  echo 'Unattended-Upgrade::Remove-New-Unused-Dependencies "false";'
  echo 'Unattended-Upgrade::Remove-Unused-Dependencies "false";'
  echo 'Unattended-Upgrade::MinimalSteps "true";'
  echo 'Unattended-Upgrade::SyslogEnable "true";'
  echo "APT::Periodic::Update-Package-Lists \"$per\";"
  echo "APT::Periodic::Unattended-Upgrade \"$per\";"
  echo 'APT::Periodic::Download-Upgradeable-Packages "0";'
  echo 'APT::Periodic::AutocleanInterval "7";'
}

# enabled | disabled | masked | static | assente (is-enabled esce con errore anche per "masked")
timer_stato() { local s; s=$(systemctl is-enabled "$1" 2>/dev/null | head -1); echo "${s:-assente}"; }

# Simulazione: aggiornamenti di sicurezza pronti oggi, divisi in "si installerebbero"
# ed "esclusi". Usa le liste di apt che ci sono (non le aggiorna: e' un rilievo).
simula() {
  local lists eta
  lists=$(ls -t /var/lib/apt/lists/*Release 2>/dev/null | head -1)
  if [[ -n $lists ]]; then
    eta=$(( ( $(date +%s) - $(stat -c %Y "$lists") ) / 86400 ))
    log "liste di apt aggiornate $eta giorni fa (la simulazione usa quelle)"
  fi
  LANG=C apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | python3 -c '
import re, sys
esclusi = sys.argv[1:]
si, no = [], []
for l in sys.stdin:
    m = re.match(r"Inst (\S+) (?:\[[^\]]*\] )?\((\S+) (.*)\)", l)
    if not m or "-security" not in m.group(3).lower():
        continue
    nome = m.group(1)
    (no if any(re.match(e, nome) for e in esclusi) else si).append(nome)
def elenco(x):
    return ", ".join(x[:12]) + (" e altri {}".format(len(x) - 12) if len(x) > 12 else "")
print("   aggiornamenti di sicurezza in attesa: {} si installerebbero, {} esclusi".format(len(si), len(no)))
if si: print("     si installerebbero: " + elenco(si))
if no: print("     esclusi: " + elenco(no))
print("SIMULA|{}|{}".format(len(si), len(no)))
' "${ESCLUSI[@]}"
}

# --------------------------------------------------------------------------- aggiornamenti
aggiornamenti() {
  local sup sup_stato uuv per atteso
  sup=$(supporto); sup_stato=${sup%%|*}
  log "$OS_NOME: ${sup#*|}"
  if [[ $OS_ID == raspbian ]]; then
    log "Raspbian non ha un archivio di sicurezza separato: gli aggiornamenti automatici non troverebbero niente"
  fi
  uuv=$(uu_versione)
  per="ogni giorno"; raspberry && per="ogni settimana (Raspberry: meno scritture sulla microSD)"

  case "$MODE" in
    rollback-rilievo|rollback)
      local cosa=()
      [[ -f $CONF ]] && cosa+=("config $CONF")
      [[ -f $DROPIN ]] && cosa+=("drop-in di apt-daily-upgrade")
      [[ -f $STATO ]] && cosa+=("stato di prima ($STATO)")
      [[ ${#cosa[@]} -gt 0 ]] || esito "niente da togliere" "nessuna config di sicurezza-host.sh"
      [[ $MODE == rollback-rilievo ]] && esito "da togliere" "${cosa[*]}"
      local prima_uu="" t s
      if [[ -f $STATO ]]; then
        prima_uu=$(sed -n 's/^UU_INSTALLATO_DA_ARFEA=//p' "$STATO")
        if con_systemd; then
          for t in "${TIMERS[@]}"; do
            s=$(sed -n "s/^TIMER_${t//[.-]/_}=//p" "$STATO")
            case "$s" in
              disabled) systemctl disable --now "$t" >/dev/null 2>&1; log "$t rimesso spento" ;;
              masked)   systemctl mask --now "$t" >/dev/null 2>&1;    log "$t rimesso mascherato" ;;
            esac
          done
        fi
      fi
      rm -f "$CONF" "$DROPIN"
      con_systemd && systemctl daemon-reload 2>/dev/null
      if [[ $prima_uu == si ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get -y -qq -o DPkg::Lock::Timeout=300 purge unattended-upgrades >/dev/null 2>&1 \
          && log "unattended-upgrades tolto (l'aveva installato ARFEA)"
      fi
      rm -f "$STATO"
      esito "tolto" "${cosa[*]}"
      ;;
  esac

  # ---- rilievo
  if [[ -n $uuv ]]; then log "unattended-upgrades $uuv installato"; else log "unattended-upgrades non installato"; fi
  local attivo
  attivo=$(apt-config dump 2>/dev/null | sed -n 's/^APT::Periodic::Unattended-Upgrade "\(.*\)";/\1/p' | tail -1)
  if [[ -f $CONF ]]; then
    log "config ARFEA presente ($CONF)"
  elif [[ -n $uuv && ${attivo:-0} != 0 ]]; then
    log "ATTENZIONE: aggiornamenti automatici attivi con la config di serie, senza esclusioni (possono aggiornare docker.io o il kernel)"
  fi
  if con_systemd; then
    local t; for t in "${TIMERS[@]}"; do log "$t: $(timer_stato "$t")"; done
  else
    log "senza systemd: i timer di apt non ci sono, nessun aggiornamento automatico partirebbe"
  fi
  local sim; sim=$(simula); grep -v '^SIMULA|' <<<"$sim"
  local n_si n_no; IFS='|' read -r _ n_si n_no <<<"$(grep '^SIMULA|' <<<"$sim")"

  atteso=$(testo_conf)
  if [[ $MODE == rilievo ]]; then
    if [[ $OS_ID == raspbian ]]; then esito "saltato" "Raspbian senza archivio di sicurezza (${sup#*|})"; fi
    if [[ $sup_stato == fuori ]]; then esito "saltato" "${sup#*|}: niente da attivare, va aggiornato il sistema"; fi
    if [[ -n $uuv ]] && ! uu_recente "$uuv"; then esito "saltato" "unattended-upgrades $uuv troppo vecchio (${sup#*|})"; fi
    if [[ -f $CONF && $(cat "$CONF") == "$atteso" && ${attivo:-0} != 0 ]]; then
      if ! con_systemd || { systemctl is-enabled -q apt-daily.timer && systemctl is-enabled -q apt-daily-upgrade.timer; }; then
        esito "gia' a posto" "solo sicurezza, $per; in attesa: ${n_si:-?} da installare, ${n_no:-?} esclusi"
      fi
    fi
    log "scriverebbe $CONF ($per, ${#ESCLUSI[@]} esclusioni)"
    [[ $sup_stato == supportato ]] || log "nota: ${sup#*|}"
    esito "da attivare" "in attesa: ${n_si:-?} da installare, ${n_no:-?} esclusi; ${sup#*|}"
  fi

  [[ $MODE == applica ]] || esito "errore" "modo sconosciuto: $MODE"

  # ---- applica
  [[ $OS_ID == raspbian ]] && esito "saltato" "Raspbian senza archivio di sicurezza (${sup#*|})"
  # Fuori supporto: l'archivio di sicurezza non riceve piu' niente (bullseye dal
  # 09/2026 e' stato tolto da deb.debian.org, apt da' 404): c'e' solo da segnalarlo.
  [[ $sup_stato == fuori ]] && esito "saltato" "${sup#*|}: niente da attivare, va aggiornato il sistema"
  if [[ -n $uuv ]] && ! uu_recente "$uuv"; then esito "saltato" "unattended-upgrades $uuv troppo vecchio (${sup#*|})"; fi
  mkdir -p "$(dirname "$STATO")"
  local stato_nuovo=no
  if [[ ! -f $STATO ]]; then     # lo stato di prima si scrive una volta sola: serve al rollback
    stato_nuovo=si
    {
      echo "# stato prima di sicurezza-host.sh aggiornamenti applica ($(date +%F_%T))"
      echo "UU_INSTALLATO_DA_ARFEA=$([[ -n $uuv ]] && echo no || echo si)"
      if con_systemd; then
        local t; for t in "${TIMERS[@]}"; do echo "TIMER_${t//[.-]/_}=$(timer_stato "$t")"; done
      fi
    } >"$STATO"
  fi
  if [[ -z $uuv ]]; then
    log "installo unattended-upgrades..."
    if ! { apt-get -qq -o DPkg::Lock::Timeout=300 update >/dev/null 2>&1 \
           && DEBIAN_FRONTEND=noninteractive apt-get -y -qq -o DPkg::Lock::Timeout=300 \
                install --no-install-recommends unattended-upgrades >/dev/null 2>&1; }; then
      [[ $stato_nuovo == si ]] && rm -f "$STATO"
      esito "errore" "unattended-upgrades non si installa (rete? apt bloccato?): niente cambiato"
    fi
    uuv=$(uu_versione)
    if ! uu_recente "$uuv"; then
      DEBIAN_FRONTEND=noninteractive apt-get -y -qq purge unattended-upgrades >/dev/null 2>&1
      rm -f "$STATO"
      esito "saltato" "unattended-upgrades $uuv troppo vecchio (${sup#*|})"
    fi
  fi
  local tmp; tmp=$(mktemp "$CONF.XXXXXX")
  echo "$atteso" >"$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$CONF"
  if ! apt-config dump >/dev/null 2>&1; then
    rm -f "$CONF"; esito "errore" "apt non legge la config nuova: tolta"
  fi
  if con_systemd; then
    mkdir -p "$(dirname "$DROPIN")"
    printf '%s\n' "# ARFEA (Redmine #776): negli aggiornamenti automatici needrestart elenca soltanto," \
                  "# non riavvia servizi. Si toglie con sicurezza-centraline.sh aggiornamenti --rollback." \
                  "[Service]" "Environment=NEEDRESTART_MODE=l" >"$DROPIN"
    systemctl daemon-reload
    local t
    for t in "${TIMERS[@]}"; do
      [[ $(timer_stato "$t") == masked ]] && systemctl unmask "$t" >/dev/null 2>&1
      systemctl enable --now "$t" >/dev/null 2>&1 || log "ATTENZIONE: $t non si accende"
    done
  fi
  # Verifica: unattended-upgrades legge la config e vede solo le nostre origini.
  local verifica rc
  verifica=$(timeout 900 unattended-upgrade --dry-run --debug 2>&1); rc=$?
  if [[ $rc -ne 0 ]] || ! grep -q 'Allowed origins are' <<<"$verifica"; then
    log "$(grep -iE 'error|traceback|lock' <<<"$verifica" | head -3)"
    esito "errore" "unattended-upgrade --dry-run non va (uscita $rc): config scritta, controllare a mano"
  fi
  local orig pk
  orig=$(grep -m1 'Allowed origins are' <<<"$verifica" | sed 's/.*Allowed origins are: //')
  pk=$(grep -m1 -E 'Packages that will be upgraded|No packages found that can be upgraded' <<<"$verifica" | sed 's/.*INFO //')
  [[ -n $orig ]] && log "origini ammesse: $orig"
  [[ -n $pk ]] && log "prova: ${pk:0:200}"
  esito "fatto" "solo sicurezza, $per, mai riavvii; in attesa: ${n_si:-?} da installare, ${n_no:-?} esclusi"
}

# --------------------------------------------------------------------------- rilievo (sola lettura)
# Le righe attive del cron che entrano nelle cartelle dell'OpenHAB nativo, come le cerca
# pulizia-post-migrazione.sh (Redmine #846): crontab degli utenti, /etc/crontab e
# /etc/cron.d (non i file col punto nel nome: cron li salta); le assegnazioni (PATH=...) no.
CRON_LINE=$'^[[:space:]]*[^#[:space:]].*[[:space:]=:;"\'(`<>|&]/(etc|var/lib|usr/share|var/log)/openhab'
CRON_DIR=$'/(etc|var/lib|usr/share|var/log)/openhab[^[:space:]/;&|"\')]*'
cron_nativo() {
  local f l dove p
  for f in /var/spool/cron/crontabs/* /etc/crontab /etc/cron.d/*; do
    [[ -f $f ]] || continue
    [[ $f == /etc/cron.d/* && ${f##*/} == *.* ]] && continue
    if [[ $f == /var/spool/cron/crontabs/* ]]; then dove="crontab di ${f##*/}"; else dove=$f; fi
    while IFS= read -r l; do
      p=$(grep -oE "$CRON_DIR" <<<"$l" | head -n1)
      if [[ -n $p && ! -e $p ]]; then p=" ($p non c'e' piu': fallisce)"; else p=""; fi
      echo "$dove: ${l:0:140}$p"
    done < <(grep -E "$CRON_LINE" "$f" 2>/dev/null | grep -vE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=')
  done
  return 0
}
# Gli avanzi di frontail che toglie pulizia-post-migrazione.sh --nativo (Redmine #608),
# una voce per riga: il clone di openHABian in /opt/frontail, i link di npm,
# /usr/lib/node_modules senza nodejs, l'utente e il gruppo, il riquadro "openHAB Log
# Viewer" nella UI di OpenHAB (righe di runtime.cfg e proprieta' salvate)
frontail_avanzi() {
  local p n rt=$DATA/openhab/conf/services/runtime.cfg
  for p in /opt/frontail /usr/lib/node_modules/frontail /usr/bin/frontail /usr/local/bin/frontail; do
    [[ -e $p || -L $p ]] || continue
    [[ $p == */bin/frontail && ! -L $p ]] && continue
    if [[ -L $p ]]; then echo "$p -> $(readlink "$p")"; else echo "$p ($(du -sh "$p" 2>/dev/null | cut -f1))"; fi
  done
  if [[ -d /usr/lib/node_modules ]] && ! dpkg-query -W -f='${Status}' nodejs 2>/dev/null | grep -q 'install ok installed' \
     && ! dpkg -S '/usr/lib/node_modules*' >/dev/null 2>&1; then
    echo "/usr/lib/node_modules senza nodejs ($(du -sh /usr/lib/node_modules 2>/dev/null | cut -f1))"
  fi
  getent passwd frontail >/dev/null && echo "utente frontail"
  getent group frontail >/dev/null && echo "gruppo frontail"
  n=$(grep -csE '^[[:space:]]*[A-Za-z0-9_.-]+:frontail-link-' "$rt" 2>/dev/null)
  [[ ${n:-0} -gt 0 ]] && echo "riquadro \"openHAB Log Viewer\" nella UI di OpenHAB: $n righe in $rt"
  grep -rlsE '^frontail-link-' "$DATA/openhab/userdata/config" --include='*.config' | grep -q . \
    && echo "riquadro \"openHAB Log Viewer\" nella configurazione salvata di OpenHAB (userdata/config)"
  return 0
}
# Il comando che toglie righe del cron e avanzi di frontail: sulla centralina, se il
# controller vi ha gia' portato una pulizia che lo fa; se no dal PC
cmd_pulizia() {
  local s=$DATA/arfea-controller/scripts/pulizia-post-migrazione.sh
  [[ -f "$s" ]] || s=$DATA/arfea-controller/script/pulizia-post-migrazione.sh   # controller fino alla 1.9.14
  if grep -qs 'Redmine #846' "$s"; then
    echo "sudo bash $s --nativo (prova a vuoto), poi sudo bash $s --apply --nativo"
  else
    echo "dal PC ./scripts/pulizia-post-migrazione.sh --centralina <alias ssh della centralina> --nativo (prova a vuoto), poi ./scripts/pulizia-post-migrazione.sh --centralina <alias ssh della centralina> --apply --nativo"
  fi
}
rilievo() {
  local prob=() sup
  sup=$(supporto)
  log "$OS_NOME: ${sup#*|}"
  case ${sup%%|*} in esm|fuori) prob+=("sistema ${sup#*|}") ;; esac

  # Aggiornamenti automatici
  local uuv attivo
  uuv=$(uu_versione)
  attivo=$(apt-config dump 2>/dev/null | sed -n 's/^APT::Periodic::Unattended-Upgrade "\(.*\)";/\1/p' | tail -1)
  if [[ -f $CONF ]]; then log "aggiornamenti di sicurezza: config ARFEA"
  elif [[ -n $uuv && ${attivo:-0} != 0 ]]; then
    log "PROBLEMA: aggiornamenti automatici di serie, senza esclusioni (docker.io, kernel)"
    prob+=("unattended-upgrades di serie senza esclusioni")
  else
    log "aggiornamenti di sicurezza automatici: spenti"
    prob+=("niente aggiornamenti di sicurezza automatici")
  fi

  # OpenHAB: utenti con una password banale (uguale al nome, admin, openhab, ...).
  local f deboli
  f=$(oh_users_json)
  if [[ -n $f ]]; then
    deboli=$(oh_password deboli "$f")
    if [[ -n $deboli ]]; then
      log "PROBLEMA: utenti OpenHAB con password banale ($f): $deboli (sicurezza-centraline.sh password-openhab)"
      prob+=("OpenHAB: password banale per $deboli")
    else
      log "OpenHAB: nessun utente con password banale ($f)"
    fi
  fi

  # Regole che passano il valore di un item a una shell (Redmine #1242)
  local cf rs
  for cf in /etc/openhab2 /etc/openhab "$DATA/openhab/conf"; do
    rs=$(regole_shell "$cf" | sort -u | head -10 | tr '\n' ' ')
    if [[ -n $rs ]]; then
      log "PROBLEMA: regole che mettono il valore di un item in un comando di sistema senza controllarlo ($cf): ${rs% } (MANUALE 9.3)"
      prob+=("regole con valori di item in una shell")
    fi
  done

  # Item con dentro la chiave del cloud o una password, regole con una password (Redmine #1243)
  local seg
  seg=$(item_segreti | sort -u | tr '\n' ' ')
  if [[ -n $seg ]]; then
    log "PROBLEMA: item di OpenHAB con dentro un segreto, li legge chi ha l'account cloud dell'impianto: ${seg% } (MANUALE 9.3)"
    prob+=("segreti negli item: ${seg% }")
  fi
  seg=$(regole_sshpass | sort -u | tr '\n' ' ')
  if [[ -n $seg ]]; then
    log "PROBLEMA: regole di OpenHAB con una password di accesso in chiaro (sshpass): ${seg% } (MANUALE 9.3)"
    prob+=("password in chiaro in una regola")
  fi

  # Samba
  local yml=$DATA/arfea-controller/config/arfea.yml samba_on=no guest=no
  if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx samba; then
    samba_on=si
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' samba 2>/dev/null | grep -qiE 'guest ok *= *yes' && guest=si
  elif systemctl is-active -q smbd 2>/dev/null; then
    samba_on=si
    grep -qiE '^\s*(guest ok|public)\s*=\s*yes' /etc/samba/smb.conf 2>/dev/null && guest=si
  fi
  if [[ $samba_on == si && $guest == si ]]; then
    log "PROBLEMA: Samba acceso con accesso guest: dalla LAN si scrive in openhab/conf"
    prob+=("Samba acceso con guest")
  elif [[ $samba_on == si ]]; then
    log "Samba acceso (senza guest)"
  fi

  # mosquitto
  local anon=no prima_pw=no c
  for c in "$DATA"/mosquitto/config/*.conf; do
    [[ -f $c ]] || continue
    grep -qE '^\s*allow_anonymous\s+true' "$c" && ! grep -qE '^\s*password_file\s' "$c" && anon=si
  done
  grep -qsE '^\s*password_file\s' /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/*.conf 2>/dev/null && prima_pw=si
  if [[ $anon == si && $prima_pw == si ]]; then
    log "PROBLEMA: mosquitto del controller anonimo, ma il mosquitto nativo di prima aveva la password (/etc/mosquitto)"
    prob+=("mosquitto anonimo, prima con password")
  elif [[ $anon == si ]]; then
    log "mosquitto anonimo sulla 1883 (da vedere con #769)"
  fi

  # docker-socket-proxy del vecchio compose
  local sp
  if command -v docker >/dev/null 2>&1; then
    sp=$(docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -i 'socket-proxy' | awk '{print $1}' | tr '\n' ' ')
    if [[ -n $sp ]]; then
      log "PROBLEMA: container docker-socket-proxy ancora presenti: $sp"
      prob+=("docker-socket-proxy presente")
    fi
  fi

  # Chiavi private dentro openhab/conf (Redmine #763): su un impianto c'era una
  # copia della config OpenVPN con la chiave, letta da OpenHAB e fino al 1.9.4
  # condivisa da Samba. Solo i nomi dei file, mai il contenuto.
  local conf=$DATA/openhab/conf kf
  if [[ -d $conf ]]; then
    kf=$(grep -rlE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|^<key>' "$conf" \
           --exclude-dir=log --exclude-dir=logs --exclude='*.log' --exclude='*.log.*' 2>/dev/null \
         | sed "s|^$conf/||" | head -10 | tr '\n' ' ')
    if [[ -n $kf ]]; then
      log "PROBLEMA: chiavi private dentro openhab/conf: ${kf% }"
      prob+=("chiavi private in openhab/conf")
    fi
  fi

  # Servizi openvpn@<nome> abilitati senza il loro file di config: ripartono
  # all'infinito e riempiono il journal (su un impianto 253316 riavvii, #763).
  if con_systemd; then
    local u nome rotti=()
    for u in $( { systemctl list-units --all --no-legend --plain 'openvpn@*' 2>/dev/null | awk '{print $1}'
                  ls -1 /etc/systemd/system/*.wants/openvpn@*.service 2>/dev/null | xargs -r -n1 basename; } | sort -u ); do
      nome=${u#openvpn@}; nome=${nome%.service}
      [[ -n $nome ]] || continue
      [[ -f /etc/openvpn/$nome.conf || -f /etc/openvpn/client/$nome.conf ]] || rotti+=("$u")
    done
    if [[ ${#rotti[@]} -gt 0 ]]; then
      log "PROBLEMA: servizi VPN senza config, ripartono di continuo: ${rotti[*]} (systemctl disable --now <nome>)"
      prob+=("servizi openvpn senza config")
    fi
  fi

  # Chiavi della VPN leggibili da chi non e' root (Redmine #1239)
  local kv; kv=$(chiavi_vpn_py breve 2>/dev/null)
  if [[ -n $kv ]]; then
    log "PROBLEMA: chiavi della VPN leggibili da altri utenti: $kv. Si chiudono dal PC con: ./scripts/sicurezza-centraline.sh chiavi-vpn --centralina <nome> --apply"
    prob+=("chiavi della VPN leggibili da tutti")
  fi

  # Inode di / (Redmine #845): su un impianto li aveva finiti la posta di cron mai
  # consegnata (809.818 file in /var/spool/exim4, con 4,7 GB liberi). Senza inode apt
  # si ferma a meta' e dpkg resta interrotto.
  local iu ifree
  read -r iu ifree < <(df -Pi / 2>/dev/null | awk 'NR == 2 {sub(/%$/, "", $5); print $5, $4}')
  if [[ ${iu:-} =~ ^[0-9]+$ ]] && (( iu >= 80 )); then
    log "PROBLEMA: inode di / in uso al $iu% ($ifree liberi). Dove sono: sudo du --inodes -x -d 3 / 2>/dev/null | sort -n | tail -15"
    prob+=("inode di / al $iu%")
  elif [[ ${iu:-} =~ ^[0-9]+$ ]]; then
    log "inode di /: $iu% in uso"
  fi

  # Posta in coda di exim4: cron manda per posta ogni errore, e se non si consegna resta li'
  local ex=/var/spool/exim4 en ekb
  if [[ -d $ex/input || -d $ex/msglog ]]; then
    en=$(timeout 300 find "$ex/input" "$ex/msglog" -type f 2>/dev/null | wc -l)
    ekb=$(timeout 300 du -sk "$ex/input" "$ex/msglog" 2>/dev/null | awk '{s += $1} END {print s + 0}')
    if (( en > 1000 || ekb > 102400 )); then
      log "PROBLEMA: posta in coda di exim4: $en file, $(dim "$ekb") in $ex/input e $ex/msglog (di solito errori di cron mai consegnati)"
      # exim4 da solo: exiqgrep vuole moduli perl che sulle installazioni minime mancano
      if command -v exim4 >/dev/null 2>&1; then
        log "     quanti messaggi e quanti congelati: sudo exim4 -bpc; sudo exim4 -bp | grep -c frozen"
        log "     per togliere i congelati: sudo exim4 -bp | awk '/frozen/ {print \$3}' | sudo xargs -r exim4 -Mrm"
      else
        log "     exim4 non c'e' piu', la coda si toglie con: sudo rm -rf $ex/input $ex/msglog"
      fi
      prob+=("posta di exim4 in coda ($en file)")
    elif (( en > 0 )); then
      log "posta in coda di exim4: $en file, $(dim "$ekb")"
    fi
  fi

  # dpkg lasciato a meta' (Redmine #845): senza inode un apt install si e' fermato a meta',
  # e da li' ogni apt (aggiornamenti di sicurezza compresi) si ferma su "dpkg e' stato
  # interrotto". Due segni: pacchetti non configurati (dpkg --audit) e i file di
  # /var/lib/dpkg/updates, che apt guarda per dire che dpkg e' stato interrotto
  local da dp
  da=$(timeout 60 dpkg --audit 2>/dev/null)
  dp=$(grep -E '^ [^ ]' <<<"$da" | awk '{print $1}' | sort -u | paste -sd ' ')
  if [[ -n $da ]] || compgen -G '/var/lib/dpkg/updates/[0-9]*' >/dev/null; then
    log "PROBLEMA: dpkg lasciato a meta': ogni apt, aggiornamenti di sicurezza compresi, si ferma${dp:+ (pacchetti: $dp)}"
    log "     prima spazio e inode liberi (sopra), poi: sudo dpkg --configure -a && sudo dpkg --audit"
    prob+=("dpkg lasciato a meta'")
  fi

  # Righe del cron che entrano nelle cartelle dell'OpenHAB nativo (Redmine #846): tolto il
  # nativo falliscono a ogni giro, e la posta dell'errore va in coda (sopra)
  local cr l
  cr=$(cron_nativo)
  if [[ -n $cr ]]; then
    log "PROBLEMA: righe del cron che usano l'OpenHAB nativo (senza il nativo falliscono a ogni giro e cron manda la posta dell'errore):"
    while IFS= read -r l; do log "     $l"; done <<<"$cr"
    log "     si tolgono con: $(cmd_pulizia)"
    prob+=("righe del cron dell'OpenHAB nativo")
  fi

  # frontail, il Log Viewer di openHABian (Redmine #608): acceso mostra i log di OpenHAB
  # sulla 9001 senza password; spento ne restano gli avanzi
  local fa fp="" p
  # frontail gira con node (o col suo nome); non uno zombie (riga di comando vuota) ne' un grep
  for p in $(pgrep -f frontail 2>/dev/null); do
    grep -qxE 'node|nodejs|frontail' "/proc/$p/comm" 2>/dev/null || continue
    [[ -n $(tr -d '\0' <"/proc/$p/cmdline" 2>/dev/null) ]] && fp+="$p "
  done
  if systemctl is-active -q frontail 2>/dev/null; then
    log "PROBLEMA: frontail acceso: mostra i log di OpenHAB sulla 9001 senza password. Si spegne con: sudo systemctl stop frontail && sudo systemctl disable frontail"
    prob+=("frontail acceso, log senza password")
  elif [[ -n $fp ]]; then
    log "PROBLEMA: un processo frontail gira: mostra i log di OpenHAB sulla 9001 senza password ($(ps -o pid=,args= -p "${fp% }" 2>/dev/null | head -n2 | cut -c1-100 | tr '\n' ' '))"
    prob+=("frontail acceso, log senza password")
  fi
  fa=$(frontail_avanzi)
  if [[ -n $fa ]]; then
    log "PROBLEMA: avanzi di frontail: $(paste -sd ';' <<<"$fa" | sed 's/;/; /g')"
    log "     si tolgono con: $(cmd_pulizia)"
    prob+=("avanzi di frontail")
  fi

  # SSH (solo informazione: lo sistema ssh-solo-chiave.sh)
  if command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | grep -qx 'passwordauthentication yes'; then
    log "SSH accetta la password (ssh-solo-chiave.sh, Redmine #770)"
  fi

  if [[ ${#prob[@]} -eq 0 ]]; then esito "a posto" "nessun problema trovato"; fi
  local j; j=$(printf '%s; ' "${prob[@]}"); esito "${#prob[@]} da vedere" "${j%; }"
}

# --------------------------------------------------------------------------- password di OpenHAB
# Regole di OpenHAB che mettono il valore di un item in un comando di shell senza
# controllarlo (Redmine #1242): gli item si scrivono dal cloud e, con OpenHAB 2,
# dalla LAN senza password. Sola lettura: stampa file e righe, mai il contenuto.
# Le righe con `@@` contano solo per OpenHAB 2: da OpenHAB 3 quel comando non parte.
regole_shell() { # <cartella conf>
  [[ -d $1 ]] || return 0
  python3 -I - "$1" <<'PY' 2>/dev/null
import os, re, sys
conf = sys.argv[1]
oh2 = os.path.basename(conf) == 'openhab2'
VALORE = re.compile(r'\.state\b|\bitemState\b|\breceivedCommand\b|\bnewState\b|\bitems\[')
SHELL = re.compile(r'sh@@-c@@' if oh2 else r"""["'](/usr/bin/|/bin/)?(ba|da)?sh["'], *["']-c["']""")
CONTROLLO = re.compile(r'\.matches\(|\bre\.match\(|\.test\(')
LIVELLO = re.compile(r'executeCommandLine.*change_(habapp_|zwave_)?log_level')
script = ''
try:
    with open(os.path.join(conf, 'scripts/system_operations.sh'), encoding='utf-8', errors='replace') as f:
        script = f.read()
except OSError:
    pass
for base in ('rules', 'automation'):
    for d, dd, ff in os.walk(os.path.join(conf, base)):
        dd[:] = [x for x in dd if x not in ('node_modules', '.deleted', 'jython', 'lib')]
        for n in sorted(ff):
            if not n.endswith(('.rules', '.py', '.js')):
                continue
            p = os.path.join(d, n)
            try:
                with open(p, encoding='utf-8', errors='replace') as f:
                    righe = f.read().splitlines()
            except OSError:
                continue
            for i, r in enumerate(righe):
                if r.strip().startswith(('//', '#', '*')) or not VALORE.search(r):
                    continue
                if CONTROLLO.search('\n'.join(righe[max(0, i - 4):i + 1])):
                    continue
                if SHELL.search(r) or (LIVELLO.search(r) and 'valid_level' not in script):
                    print('%s:%d' % (os.path.relpath(p, conf), i + 1))
PY
}

# Item di OpenHAB che contengono la chiave del cloud o una password (Redmine #1243).
# Il valore di un item lo legge chiunque abbia l'account cloud dell'impianto e, con
# OpenHAB 2, anche chi e' in LAN. Si confrontano gli stati con i segreti che stanno
# sull'host (chiave del cloud, password del wifi) e si guardano i nomi che il vecchio
# pannello usava per questo. Sola lettura: stampa i nomi degli item, mai i valori.
item_segreti() {
  python3 -I - "$DATA" <<'PY' 2>/dev/null
import glob, json, re, sys, urllib.request
segreti = set()
for f in ('/var/lib/openhab2/openhabcloud/secret', '/var/lib/openhab/openhabcloud/secret',
          sys.argv[1] + '/openhab/userdata/openhabcloud/secret'):
    try:
        with open(f, errors='replace') as h:
            segreti.add(h.read().strip())
    except OSError:
        pass
for f in (glob.glob('/etc/NetworkManager/system-connections/*') + glob.glob('/etc/hostapd/*.conf')
          + glob.glob('/etc/netplan/*.yaml') + glob.glob('/etc/wpa_supplicant/*.conf') + ['/etc/create_ap.conf']):
    try:
        with open(f, errors='replace') as h:
            for v in re.findall(r'(?im)^\s*(?:psk|wpa_passphrase|passphrase|password)\s*[=:]\s*(.+)$', h.read()):
                segreti.add(v.strip().strip('"\''))
    except OSError:
        pass
segreti = [x for x in segreti if len(x) >= 8]
NOMI = re.compile(r'(?i)^(secret|wifi_password|wifi_wpapsk|sms_password)$')
with urllib.request.urlopen('http://127.0.0.1:8080/rest/items', timeout=25) as r:
    items = json.loads(r.read().decode('utf-8', 'replace'))
for i in items:
    v = str(i.get('state') or '')
    if v in ('NULL', 'UNDEF') or not v.strip('- '):
        continue
    if NOMI.match(i['name']) or any(x in v for x in segreti):
        print(i['name'])
PY
}

# Regole di OpenHAB che entrano da qualche parte con `sshpass`: la password sta li' in
# chiaro. Stampa solo i file (comprese le copie automatiche di jsondb).
regole_sshpass() {
  local d
  for d in /etc/openhab2 /etc/openhab "$DATA/openhab/conf"; do
    [[ -d $d ]] || continue
    grep -rlE 'sshpass +(-p|@@)|sshpass["'\'']' "$d/rules" "$d/automation" --include='*.rules' --include='*.js' --include='*.py' \
      --exclude-dir=node_modules 2>/dev/null
  done
  for d in /var/lib/openhab2 /var/lib/openhab "$DATA/openhab/userdata"; do
    [[ -d $d/jsondb ]] || continue
    grep -lE 'sshpass' "$d"/jsondb/automation_rules*.json "$d"/jsondb/backup/*automation_rules*.json 2>/dev/null
  done
  return 0
}

# users.json di OpenHAB (docker o nativo 3.x e oltre; OpenHAB 2 non ha utenti).
oh_users_json() {
  local f
  for f in "$DATA/openhab/userdata/jsondb/users.json" /var/lib/openhab/jsondb/users.json; do
    [[ -f $f ]] && { echo "$f"; return 0; }
  done
  return 0
}
# oh_password deboli <users.json>: nomi degli utenti con password banale.
# oh_password vale <users.json> <utente>: 0 se la password in $OH_PW e' la sua.
# L'hash si calcola come OpenHAB (UserRegistryImpl: PBKDF2WithHmacSHA512, 65536
# giri, 512 bit; il sale e' la stringa base64 usata come byte, non decodificata).
# La password passa dall'ambiente, non dagli argomenti (che si vedono con ps).
oh_password() {
  python3 - "$@" <<'PY'
import base64, hashlib, json, os, sys
modo, f = sys.argv[1], sys.argv[2]
d = json.load(open(f))
def h(pw, s):
    return base64.b64encode(hashlib.pbkdf2_hmac('sha512', pw.encode(), s.encode(), 65536, 64)).decode()
utenti = {}
for k, v in d.items():
    u = v.get('value', {}) if isinstance(v, dict) else {}
    if u.get('passwordHash') and u.get('passwordSalt'):
        utenti[u.get('name', k)] = (u['passwordHash'], u['passwordSalt'])
if modo == 'deboli':
    out = [n for n, (ph, s) in utenti.items()
           if any(h(c, s) == ph for c in dict.fromkeys([n, 'admin', 'openhab', 'habopen', 'password']))]
    print(' '.join(out))
elif modo == 'vale':
    ph, s = utenti.get(sys.argv[3], (None, None))
    sys.exit(0 if ph and h(os.environ.get('OH_PW', ''), s) == ph else 1)
elif modo == 'stato':
    # Una riga "nome banale|nota|ignota" per utente. nota = la password in
    # .credentials del controller (<K>_USER e <K>_PASS) e' quella giusta.
    cred = {}
    try:
        for r in open(sys.argv[3]):
            k, _, v = r.rstrip('\n').partition('=')
            if k and not k.startswith('#'):
                cred[k] = v
    except OSError:
        pass
    note = {cred[k]: cred[k[:-5] + '_PASS'] for k in cred
            if k.endswith('_USER') and cred.get(k[:-5] + '_PASS')}
    for n, (ph, s) in utenti.items():
        if any(h(c, s) == ph for c in dict.fromkeys([n, 'admin', 'openhab', 'habopen', 'password'])):
            print(n, 'banale')
        elif n in note and h(note[n], s) == ph:
            print(n, 'nota')
        else:
            print(n, 'ignota')
PY
}
# Richieste REST rifiutate per utente e password (AuthFilter: "Wrong password",
# basic auth spenta, ...), nel log di OpenHAB di adesso: "N da IP, ...". Dopo il
# cambio di una password dicono chi entrava ancora con quella vecchia (#826).
oh_rifiuti_password() {
  local l
  for l in "$DATA/openhab/userdata/logs/openhab.log" /var/log/openhab/openhab.log; do
    [[ -f $l ]] || continue
    grep -h 'Unauthorized API request from' "$l" 2>/dev/null | grep -iE 'password|basic|credential' \
      | sed -n 's/.*request from \([^:]*\):.*/\1/p' | sort | uniq -c | sort -rn | head -5 \
      | awk '{printf "%s%s da %s", (NR > 1 ? ", " : ""), $1, $2}'
    return 0
  done
}
# Basic auth del REST accesa? Allora utente e password servono anche ad app e
# script (di serie e' spenta: si entra col token). Dice dove, o niente.
oh_basic_auth() {
  local f
  for f in "$DATA/openhab/userdata/config/org/openhab/restauth.config" \
           /var/lib/openhab/config/org/openhab/restauth.config; do
    grep -qsE 'allowBasicAuth *= *B?"?true' "$f" && { echo "${f##*/}"; return 0; }
  done
  for f in "$DATA/openhab/conf/services/runtime.cfg" /etc/openhab/services/runtime.cfg; do
    grep -qsE '^[[:space:]]*org\.openhab\.restauth:allowBasicAuth[[:space:]]*=[[:space:]]*true' "$f" && { echo "${f##*/}"; return 0; }
  done
  return 0
}
# Console Karaf di OpenHAB in docker, con la password di serie (habopen; l'utente
# lo prende il client da users.properties). I comandi passano da stdin; Karaf esce
# sempre con 0: l'esito si controlla su users.json. Se la console ha un'altra
# password non entra, e non si cambia niente.
karaf() {
  timeout 60 docker exec -i "${OHC:-openhab}" /openhab/runtime/bin/client -p habopen 2>&1
}
# Container di OpenHAB: quello del controller (openhab) o del vecchio compose
# (<progetto>-openhab-1, <progetto>_openhab_1). Vuoto se non gira.
oh_container() {
  docker ps --format '{{.Names}}' 2>/dev/null | grep -xE 'openhab|[A-Za-z0-9_.-]+[-_]openhab[-_][0-9]+' | head -1
}
# Chi entra in OpenHAB con utente e password invece che col token: HABApp
# (config.yml, sezione openhab) e il nodo controller di Node-RED (flows.json),
# solo nei container accesi. Cambiando la password si fermerebbero: su un
# impianto il vecchio HABApp della termoregolazione, su due il ponte di Node-RED
# verso Undici (Redmine #826). Una riga "utente|dove" per ognuno. Un HABApp
# spento non conta: il controller, quando lo accende, gli scrive il token.
oh_chi_usa_password() {
  command -v docker >/dev/null 2>&1 || return 0
  local c img src m files=()
  while read -r c img; do
    [[ -n $c ]] || continue
    case "${img,,} ${c,,}" in
      *habapp*|*node-red*|*nodered*) ;;
      *) continue ;;
    esac
    for src in $(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" 2>/dev/null); do
      [[ -d $src ]] || continue
      [[ -f $src/config.yml && "${img,,} ${c,,}" == *habapp* ]] && files+=("$src/config.yml")
      for m in "$src"/flows*.json; do
        [[ -f $m && $m != *_cred* ]] && files+=("$m")
      done
    done
  done < <(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null)
  [[ ${#files[@]} -gt 0 ]] || return 0
  python3 - "${files[@]}" <<'PY'
import json, re, sys
for f in dict.fromkeys(sys.argv[1:]):
    try:
        if f.endswith('.yml'):
            sez = re.search(r'^openhab:[^\n]*\n((?:[ \t].*\n?|\n)*)', open(f).read(), re.M)
            if not sez:
                continue
            u = re.search(r'^\s+user:\s*["\']?([^"\'\s#]*)', sez.group(1), re.M)
            p = re.search(r'^\s+password:\s*["\']?([^"\'\s#]*)', sez.group(1), re.M)
            if u and u.group(1) and not u.group(1).startswith('oh.') and p and p.group(1):
                print(u.group(1) + '|HABApp (' + f + ')')
        else:
            for n in json.load(open(f)):
                t = n.get('type', '') if isinstance(n, dict) else ''
                if t.startswith('openhab') and 'controller' in t and n.get('username') and n.get('password'):
                    print(n['username'] + '|Node-RED (' + f + ')')
    except Exception:
        pass
PY
}
cred_salva() {  # cred_salva <utente> <password>: in .credentials del controller (0600)
  local f=$DATA/arfea-controller/.credentials k
  if [[ $1 == admin ]]; then k=OPENHAB_ADMIN; else k="OPENHAB_$(echo "$1" | tr -c 'A-Za-z0-9\n' '_' | tr 'a-z' 'A-Z')"; fi
  (
    umask 077
    { grep -vE "^${k}_(USER|PASS|STATE)=" "$f" 2>/dev/null || true
      echo "${k}_USER=$1"
      echo "${k}_PASS=$2"
      echo "${k}_STATE=cambiata il $(date +%F) da sicurezza-centraline.sh (era banale, Redmine #799)"
    } >"$f.nuovo" && mv -f "$f.nuovo" "$f"
  ) && chmod 600 "$f"
}

# Utenti OpenHAB con password banale (Redmine #799; li trova il rilievo, #779): con
# l'admin si scrivono regole, cioe' si esegue codice sulla centralina. Password
# nuova casuale dalla console Karaf (openhab:users changePassword), con OpenHAB
# acceso: niente riavvio. Poi si chiudono le sessioni di quell'utente
# (clearSessions): chi era entrato con la password vecchia deve rientrare. I token
# API restano: li usano HABApp, il controller e gli script. La password nuova va
# in .credentials del controller (0600), come per install.sh e la migrazione, e
# su stdout in una riga PASSWORD|utente|password: sicurezza-centraline.sh non la
# mostra e la salva sul PC.
password_openhab() {
  local f deboli u c pw out cosa=() errori=() stato basic note ignote riass usi uso bloccati=() resto="" rif
  f=$(oh_users_json)
  [[ -n $f ]] || esito "saltato" "nessun users.json di OpenHAB (OpenHAB 2 o assente)"
  stato=$(oh_password stato "$f" "$DATA/arfea-controller/.credentials")
  [[ -n $stato ]] || esito "saltato" "nessun utente OpenHAB con password"
  while read -r u c; do
    case $c in
      banale) log "utente $u: password banale" ;;
      nota)   log "utente $u: password nota (in .credentials, giusta)" ;;
      *)      log "utente $u: password non banale, ma non nota (non e' in .credentials o non e' quella)" ;;
    esac
  done <<<"$stato"
  deboli=$(awk '$2 == "banale" {printf "%s ", $1}' <<<"$stato"); deboli=${deboli% }
  note=$(awk '$2 == "nota" {printf "%s ", $1}' <<<"$stato"); note=${note% }
  ignote=$(awk '$2 == "ignota" {printf "%s ", $1}' <<<"$stato"); ignote=${ignote% }
  riass="${note:+nota per $note}"
  [[ -n $ignote ]] && riass+="${riass:+; }non nota per $ignote"
  basic=$(oh_basic_auth)
  if [[ -n $basic ]]; then
    log "ATTENZIONE: basic auth del REST accesa ($basic): app e script possono entrare con utente e password"
    riass+="${riass:+; }basic auth accesa"
  fi
  rif=$(oh_rifiuti_password)
  if [[ -n $rif ]]; then
    log "ATTENZIONE: richieste REST rifiutate per utente e password nel log di OpenHAB: $rif (un'app o uno script con la password vecchia?)"
    riass+="${riass:+; }rifiutate per password: $rif"
  fi
  [[ -n $deboli ]] || esito "a posto" "nessuna password banale${riass:+; $riass}"
  log "utenti con password banale: $deboli"
  OHC=$(oh_container)
  if [[ $f != "$DATA"/* || -z $OHC ]]; then
    esito "da fare a mano" "OpenHAB non e' in un container: password banale per $deboli, cambiarla dalla UI"
  fi
  # Chi entra con la password banale si fermerebbe: quell'utente si salta
  usi=$(oh_chi_usa_password)
  for u in $deboli; do
    uso=$(awk -F'|' -v u="$u" '$1 == u {print $2}' <<<"$usi" | paste -sd, -)
    if [[ -n $uso ]]; then
      log "$u: entra con la password $uso: cambiandola si ferma. Prima va messo il token, poi si cambia"
      bloccati+=("$u da $(sed -e 's/ ([^)]*)//g' <<<"$uso")")
    else
      resto+="${resto:+ }$u"
    fi
  done
  if [[ -z $resto ]]; then
    esito "da vedere" "password banale, ma con questa entra ${bloccati[*]}: prima il token, poi si cambia${riass:+; $riass}"
  fi
  deboli=$resto
  [[ ${#bloccati[@]} -gt 0 ]] && riass+="${riass:+; }saltato ${bloccati[*]} (entra con la password)"
  out=$(echo 'openhab:users list' | karaf)
  if ! grep -qE 'admin|user' <<<"$out" || grep -qiE 'command not found|authentication|failed|refused' <<<"$out"; then
    log "risposta della console: $(grep . <<<"$out" | tail -2 | tr '\n' ' ' | cut -c1-160)"
    esito "errore" "la console Karaf di OpenHAB non risponde: niente cambiato"
  fi
  if [[ $MODE != applica ]]; then
    log "console Karaf: risponde"
    esito "da cambiare" "password banale per $deboli (--apply: password nuova, sessioni chiuse, OpenHAB acceso)${riass:+; $riass}"
  fi
  for u in $deboli; do
    if [[ ! $u =~ ^[A-Za-z0-9._@-]+$ ]]; then errori+=("$u: nome con caratteri strani, da fare a mano"); continue; fi
    pw=$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | tr -d '0OIl1' | head -c 20)
    [[ ${#pw} -eq 20 ]] || { errori+=("$u: password casuale non generata"); continue; }
    out=$(printf 'openhab:users changePassword %s %s\n' "$u" "$pw" | karaf)
    local ok=no n
    for n in 1 2 3 4 5 6 7 8 9 10; do       # JsonDB scrive il file con un piccolo ritardo
      sleep 1
      OH_PW=$pw oh_password vale "$f" "$u" && { ok=si; break; }
    done
    if [[ $ok != si ]]; then
      log "risposta della console: $(grep . <<<"$out" | tail -2 | tr '\n' ' ' | cut -c1-160)"
      if oh_password deboli "$f" | tr ' ' '\n' | grep -qx -- "$u"; then
        errori+=("$u: password non cambiata (Karaf)")
      else  # cambiata, ma non torna: meglio non perderla
        echo "PASSWORD|$u|$pw"
        errori+=("$u: users.json cambiato ma la password nuova non torna: controllare")
      fi
      continue
    fi
    echo "PASSWORD|$u|$pw"
    if [[ -d $DATA/arfea-controller ]]; then
      cred_salva "$u" "$pw" || errori+=("$u: cambiata ma non salvata in .credentials (c'e' la copia sul PC)")
      log "$u: password cambiata, sessioni chiuse, salvata in $DATA/arfea-controller/.credentials"
    else  # vecchio compose, senza controller
      log "$u: password cambiata, sessioni chiuse; niente controller: la password sta solo sul PC"
    fi
    printf 'openhab:users clearSessions %s\n' "$u" | karaf >/dev/null
    command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "password OpenHAB di '$u' cambiata (era banale, Redmine #799)"
    cosa+=("$u")
  done
  if [[ ${#errori[@]} -gt 0 ]]; then
    local j; j=$(printf '%s; ' "${errori[@]}"); esito "errore" "${cosa[*]:+cambiata per ${cosa[*]}; }${j%; }"
  fi
  esito "cambiata" "password nuova per ${cosa[*]} ($([[ -d $DATA/arfea-controller ]] && echo 'in .credentials e sul PC' || echo 'solo sul PC'))${riass:+; $riass}"
}

# --------------------------------------------------------------------------- cestini
# Cartelle .deleted nei dati (Redmine #797): vecchi cestini. Niente le usa, ma
# OpenHAB legge quello che sta sotto conf/ e il backup se le porta dietro; su un
# impianto in openhab/conf/.deleted/scripts c'era una config OpenVPN con la chiave
# privata. "rilievo" le elenca (coi file piu' recenti), "cancella" le toglie.
CESTINO_RADICI=("$DATA" /etc/openhab /etc/openhab2 /var/lib/openhab /var/lib/openhab2 /srv)
dim() { if (( $1 < 1024 )); then echo "$1 kB"; else echo "$(( ($1 + 512) / 1024 )) MB"; fi; }
cestini() {
  local radici=() r d trovate=() visti="" id n kb tot=0 k
  for r in "${CESTINO_RADICI[@]}"; do [[ -d $r && ! -L $r ]] && radici+=("$r"); done
  [[ ${#radici[@]} -gt 0 ]] || esito "niente" "nessuna cartella di dati"
  while IFS= read -r d; do
    id=$(stat -c '%d:%i' "$d" 2>/dev/null) || continue
    [[ " $visti " == *" $id "* ]] && continue      # la stessa cartella da due strade (bind mount)
    visti+=" $id"; trovate+=("$d")
  done < <(timeout 300 find "${radici[@]}" -xdev -type d -name .deleted -prune -print 2>/dev/null | sort)
  [[ ${#trovate[@]} -gt 0 ]] || esito "niente" "nessuna cartella .deleted"
  for d in "${trovate[@]}"; do
    n=$(find "$d" -type f 2>/dev/null | wc -l)
    kb=$(du -sk "$d" 2>/dev/null | cut -f1); kb=${kb:-0}; tot=$((tot + kb))
    k=""
    grep -rqE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|^<key>' "$d" 2>/dev/null && k=", con chiavi private"
    log "$d: $n file, $(dim "$kb")$k"
    find "$d" -type f -printf '%TY-%Tm-%Td  %P\n' 2>/dev/null | sort -r | head -5 | sed 's/^/        /'
    (( n > 5 )) && log "     ... e altri $((n - 5)) file"
  done
  local mb; mb=$(dim "$tot")
  [[ $MODE == cancella ]] || esito "da togliere" "${#trovate[@]} cartelle .deleted, $mb"
  local fatte=0 errori=0
  for d in "${trovate[@]}"; do
    [[ -d $d && ! -L $d && ${d##*/} == .deleted ]] || continue
    if rm -rf --one-file-system -- "$d"; then
      fatte=$((fatte + 1)); log "tolta $d"
      command -v logger >/dev/null 2>&1 && logger -t arfea-sicurezza "tolta la cartella $d (Redmine #797)"
    else
      errori=$((errori + 1)); log "ERRORE: $d non si toglie"
    fi
  done
  (( errori == 0 )) || esito "errore" "$fatte tolte, $errori non tolte"
  esito "tolte" "$fatte cartelle .deleted, $mb"
}

# --------------------------------------------------------------------------- servizi vecchi
# Samba e ser2net (Redmine #807, decisione del 19/11/2026: via da tutte le
# centraline). Samba condivide in scrittura la cartella conf di OpenHAB (su una
# centralina anche guest): chi e' in LAN scrive regole, cioe' esegue codice, e
# con OpenHAB 2 l'utente openhab ha sudo su tutto. ser2net mette la porta seriale
# (Z-Wave, Modbus, XBee) in rete sulla 1470, senza password.
# rilievo: cosa c'e', acceso o no, chi lo usa adesso. togli: config salvate in
# /var/backups/arfea-servizi-<data>/, servizi spenti e disabilitati, pacchetto
# tolto con purge (senza rete: dpkg); se apt non va, i servizi restano mascherati.
# Un servizio con un client collegato adesso non si toglie (si segnala), a meno
# di "forza". Il Samba del controller non si tocca: lo toglie la release
# 2026.11.02. Un container samba del vecchio compose si ferma e si cancella, ma
# resta nel docker-compose.yml: va tolto anche da li'.
pkg_ok() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }
# 0 se l'unita' esiste e puo' partire (una mascherata, rimasta dopo il purge, no)
unita_viva() { systemctl list-unit-files "$1.service" --no-legend 2>/dev/null | grep -q "^$1.service" && [[ $(systemctl is-enabled "$1" 2>/dev/null) != masked ]]; }
ser2net_porte() {
  { grep -hoE '^[[:space:]]*[0-9]+:' /etc/ser2net.conf 2>/dev/null | tr -dc '0-9\n'
    grep -hoE 'accepter:[^#]*,[[:space:]]*[0-9]+' /etc/ser2net.yaml 2>/dev/null | grep -oE '[0-9]+$'; } | sort -un
}
clienti_tcp() {  # clienti_tcp <porta...>: IP remoti collegati adesso
  local p f=""
  for p in "$@"; do f+="${f:+ or }sport = :$p"; done
  [[ -n $f ]] || return 0
  ss -Htn state established "( $f )" 2>/dev/null | awk '{print $4}' | sed 's/:[0-9]*$//; s/^\[//; s/\]$//; s/^::ffff://' | sort -u | tr '\n' ' '
}
servizi_vecchi() {
  local forza=${3:-} trovati=() fatti=() saltati=() errori=() cl porte c bk
  local yml=$DATA/arfea-controller/config/arfea.yml controller=no
  [[ -f $yml ]] && controller=si

  # --- Samba nativo
  local smb=no
  if pkg_ok samba || unita_viva smbd; then
    smb=si
    cl=$(clienti_tcp 445 139)
    log "Samba nativo: $(pkg_ok samba && echo installato || echo 'non installato (servizio rimasto)'), smbd $(systemctl is-active smbd 2>/dev/null), condivisioni: $(grep -E '^\s*\[' /etc/samba/smb.conf 2>/dev/null | grep -viE 'global|printers|print\$' | tr -d ' \n'), collegati adesso: ${cl:-nessuno}"
    trovati+=("samba")
  fi
  # --- Samba in docker (vecchio compose, non quello del controller)
  local smbc=""
  if command -v docker >/dev/null 2>&1; then
    smbc=$(docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | awk 'tolower($0) ~ /samba/ {print $1}' | tr '\n' ' ')
    if [[ -n $smbc && $controller == si ]]; then
      log "Samba del controller ($smbc): lo toglie la release 2026.11.02, qui non lo tocco"; smbc=""
    elif [[ -n $smbc ]]; then
      log "Samba in docker (vecchio compose): $smbc"
      trovati+=("samba in docker")
    fi
  fi
  # --- ser2net
  local s2n=no
  if pkg_ok ser2net || unita_viva ser2net; then
    s2n=si
    mapfile -t porte < <(ser2net_porte)
    cl=$(clienti_tcp "${porte[@]}")
    log "ser2net: $(systemctl is-active ser2net 2>/dev/null), porte: ${porte[*]:-?} ($(grep -hvE '^\s*(#|$)' /etc/ser2net.conf 2>/dev/null | grep -oE '/dev/[^:[:space:]]+' | sort -u | tr '\n' ' ')), collegati adesso: ${cl:-nessuno}"
    trovati+=("ser2net")
  fi
  [[ ${#trovati[@]} -gt 0 ]] || esito "a posto" "niente Samba ne' ser2net"
  [[ $MODE == togli ]] || esito "da togliere" "${trovati[*]}"

  bk=/var/backups/arfea-servizi-$(date +%F)
  mkdir -p "$bk" && chmod 700 "$bk"
  # Samba nativo
  if [[ $smb == si ]]; then
    cl=$(clienti_tcp 445 139)
    if [[ -n $cl && $forza != forza ]]; then
      saltati+=("samba (collegati adesso: ${cl% })")
    else
      [[ -d /etc/samba ]] && cp -a /etc/samba "$bk/" 2>/dev/null
      # stop e disable separati, una unita' per volta: su Debian 9 (systemd 232)
      # "disable --now" di un servizio con lo script in /etc/init.d disabilita ma non
      # ferma (Redmine #831; su una centralina smbd e' rimasto acceso)
      for c in smbd nmbd samba-ad-dc; do systemctl stop "$c" >/dev/null 2>&1; systemctl disable "$c" >/dev/null 2>&1; done
      if pkg_ok samba && ! DEBIAN_FRONTEND=noninteractive apt-get -y -qq -o DPkg::Lock::Timeout=120 purge samba >/dev/null 2>&1; then
        systemctl mask smbd nmbd samba-ad-dc >/dev/null 2>&1
        errori+=("samba: apt non lo toglie, servizi spenti e mascherati")
      else
        fatti+=("samba")
      fi
    fi
  fi
  # Samba in docker
  if [[ -n $smbc ]]; then
    for c in $smbc; do
      docker update --restart=no "$c" >/dev/null 2>&1
      local wd
      wd=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c" 2>/dev/null)
      if docker stop "$c" >/dev/null 2>&1 && docker rm "$c" >/dev/null 2>&1; then
        fatti+=("container $c"); log "container $c fermato e cancellato: toglilo anche dal docker-compose.yml${wd:+ in $wd} (se no un up, o Portainer, lo ricrea)"
      else
        errori+=("container $c non si toglie")
      fi
    done
  fi
  # ser2net
  if [[ $s2n == si ]]; then
    mapfile -t porte < <(ser2net_porte)
    cl=$(clienti_tcp "${porte[@]}")
    if [[ -n $cl && $forza != forza ]]; then
      saltati+=("ser2net (collegati adesso: ${cl% })")
    else
      cp -a /etc/ser2net.conf /etc/ser2net.yaml "$bk/" 2>/dev/null
      systemctl stop ser2net >/dev/null 2>&1; systemctl disable ser2net >/dev/null 2>&1    # non "disable --now" (#831)
      if pkg_ok ser2net && ! DEBIAN_FRONTEND=noninteractive apt-get -y -qq -o DPkg::Lock::Timeout=120 purge ser2net >/dev/null 2>&1; then
        systemctl mask ser2net >/dev/null 2>&1
        errori+=("ser2net: apt non lo toglie, servizio spento e mascherato")
      else
        fatti+=("ser2net")
      fi
    fi
  fi
  # Controllo: niente piu' in ascolto su 139, 445 e sulle porte di ser2net
  local ancora
  ancora=$(ss -Hltn 2>/dev/null | awk '{print $4}' | grep -E ':(139|445|1470)$' | tr '\n' ' ')
  [[ -n $ancora ]] && errori+=("ancora in ascolto: $ancora")
  command -v logger >/dev/null 2>&1 && [[ ${#fatti[@]} -gt 0 ]] && logger -t arfea-sicurezza "tolti ${fatti[*]} (Redmine #807)"
  log "config salvate in $bk"
  local nota="${fatti[*]:+tolti: ${fatti[*]}}"
  [[ ${#saltati[@]} -gt 0 ]] && nota+="${nota:+; }NON tolti perche' in uso: ${saltati[*]} (forza per toglierli lo stesso)"
  if [[ ${#errori[@]} -gt 0 ]]; then local j; j=$(printf '%s; ' "${errori[@]}"); esito "errore" "${nota:+$nota; }${j%; }"; fi
  [[ ${#saltati[@]} -gt 0 ]] && esito "in parte" "$nota"
  esito "tolti" "$nota"
}

# --------------------------------------------------------------------------- chiavi della VPN
# Config del client OpenVPN leggibile da tutti (Redmine #1239). Dentro ci sono la
# chiave privata della centralina e la chiave tls-crypt, una sola per tutta la VPN:
# chi le legge entra nella VPN al posto della centralina. Copiata a mano, la config
# resta 644 e spesso di arfea, pi o openhab; e chi la puo' scrivere fa eseguire
# comandi da root al riavvio della VPN (up, script-security).
# rilievo: file con chiavi in /etc/openvpn e loro permessi, copie della config
# altrove (di solito in conf/scripts di OpenHAB, dove la lascia il rinnovo del
# certificato). applica: SOLO i file di /etc/openvpn, a root:root 600. Le copie non
# si toccano: si elencano, dicendo se la chiave e' quella in uso.
# La VPN non si ferma e non si riavvia: openvpn legge la config da root quando parte,
# e la ripartenza da solo (SIGUSR1, ping-restart) non la rilegge. Non si tocca niente
# dove dopo non la potrebbe piu' leggere: servizio con User=, oppure chiavi in un file
# a parte con "user" e senza "persist-key". breve: una riga per il rilievo generale.
chiavi_vpn_py() {
  nice -n 19 python3 - "$1" "$DATA" <<'PY'
import grp, hashlib, os, pwd, re, stat, subprocess, sys, time

MODO, DATA = sys.argv[1], sys.argv[2]
VPN = "/etc/openvpn"
# Dove si cercano le copie. Fuori le cartelle grandi o rifatte di continuo.
RADICI = [DATA, "/etc/openhab", "/etc/openhab2", "/var/lib/openhab", "/var/lib/openhab2", "/srv",
          "/home", "/root", "/opt", "/tmp", "/var/tmp", "/var/backups", "/var/lib/arfea", "/boot", "/media/boot"]
SALTA = {"cache", ".cache", "tmp", "addons", "persistence", "logs", "node_modules", ".git", "__pycache__"}
SALTA_EST = (".rrd", ".jpg", ".jpeg", ".png", ".gif", ".svg", ".ico", ".woff", ".woff2", ".ttf", ".css", ".map",
             ".jar", ".kar", ".class", ".so", ".gz", ".xz", ".bz2", ".zip", ".tar", ".age", ".mp3", ".mp4", ".wav")
MAX_BYTE, MAX_SECONDI = 3 * 1024 * 1024, 240
PRIVATA = re.compile(rb"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----(.*?)-----END", re.S)
STATICA = re.compile(rb"-----BEGIN OpenVPN [^-]*-----(.*?)-----END", re.S)


def log(t):
    print("   " + t)


def fine(stato, nota):
    print("ESITO|%s|%s" % (stato, nota))
    sys.exit(0)


def leggi(percorso):
    """Contenuto di un file normale, senza seguire un link; None se non si puo'."""
    try:
        fd = os.open(percorso, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_BYTE:
            return None
        try:
            return f.read()
        except OSError:
            return None


def impronte(dati):
    """(chiavi private, chiavi tls-crypt/tls-auth) come impronte: le chiavi non si stampano mai.
    In una regola salvata nel jsondb gli a capo sono scritti \\n, o \\\\n in uno script."""
    dati = re.sub(rb"\\+n", b"\n", re.sub(rb"\\+r", b"", dati))
    return tuple({hashlib.sha256(b"".join(m.split())).hexdigest() for m in r.findall(dati)} for r in (PRIVATA, STATICA))


def nomi(st):
    try:
        u = pwd.getpwuid(st.st_uid).pw_name
    except KeyError:
        u = str(st.st_uid)
    try:
        g = grp.getgrgid(st.st_gid).gr_name
    except KeyError:
        g = str(st.st_gid)
    return "%o %s:%s" % (stat.S_IMODE(st.st_mode), u, g)


def aperto(st):
    return st.st_uid != 0 or bool(stat.S_IMODE(st.st_mode) & 0o077)


def opzioni(conf):
    """Righe di una config OpenVPN come liste di parole, senza commenti e senza blocchi <...>."""
    righe, blocco = [], None
    for r in (leggi(conf) or b"").decode("utf-8", "replace").splitlines():
        r = r.strip()
        if blocco:
            if r == "</%s>" % blocco:
                blocco = None
            continue
        m = re.match(r"<([a-z0-9-]+)>$", r)
        if m:
            blocco = m.group(1)
        elif r and r[0] not in "#;":
            righe.append([p.strip("\"'") for p in r.split()])
    return righe


def file_di_chiave(conf):
    """File a parte con chiavi nominati da una config."""
    righe = opzioni(conf)
    base = os.path.dirname(conf)
    for o in righe:
        if o[0] == "cd" and len(o) > 1:
            base = os.path.join(base, o[1])
    return {os.path.normpath(os.path.join(base, o[1])) for o in righe
            if len(o) > 1 and o[1] != "[inline]"
            and o[0] in ("key", "secret", "pkcs12", "tls-auth", "tls-crypt", "tls-crypt-v2")}


def config_in_uso():
    """Config degli openvpn accesi sull'host (non quelli dentro un container)."""
    trovate, radice = set(), os.stat("/")
    for pid in filter(str.isdigit, os.listdir("/proc")):
        p = "/proc/" + pid
        try:
            with open(p + "/comm") as f:
                if f.read().strip() != "openvpn":
                    continue
            r = os.stat(p + "/root/")
            if (r.st_dev, r.st_ino) != (radice.st_dev, radice.st_ino):
                continue
            with open(p + "/cmdline", "rb") as f:
                a = [x.decode("utf-8", "replace") for x in f.read().split(b"\0") if x]
            base = os.readlink(p + "/cwd")
        except OSError:
            continue
        if "--cd" in a[:-1]:
            base = os.path.join(base, a[a.index("--cd") + 1])
        if "--config" in a[:-1]:
            trovate.add(os.path.normpath(os.path.join(base, a[a.index("--config") + 1])))
        elif len(a) == 2 and not a[1].startswith("--"):
            trovate.add(os.path.normpath(os.path.join(base, a[1])))
    return trovate


if not os.path.isdir(VPN):
    fine("niente", "manca " + VPN)

# --- file con chiavi in /etc/openvpn
file_vpn, da_vedere, config = [], [], set()
for cartella, sotto, files in os.walk(VPN):
    st = os.lstat(cartella)
    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) & 0o022:
        da_vedere.append("%s (%s): nella cartella scrive anche chi non e' root" % (cartella, nomi(st)))
    for n in sorted(files):
        p = os.path.join(cartella, n)
        st = os.lstat(p)
        if stat.S_ISLNK(st.st_mode):
            vero = os.path.realpath(p)
            if not vero.startswith(VPN + "/") and any(impronte(leggi(vero) or b"")):
                da_vedere.append("%s e' un link a %s: i permessi vanno guardati li'" % (p, vero))
            continue
        if n.endswith((".conf", ".ovpn")):
            config.add(p)
        chiavi = impronte(leggi(p) or b"")
        if any(chiavi) or n.lower().endswith((".p12", ".pfx")):
            file_vpn.append((p, st, chiavi))

if MODO == "breve":
    brutti = ["%s (%s)" % (p, nomi(st)) for p, st, _ in file_vpn if aperto(st)]
    if brutti:
        print(", ".join(brutti))
    sys.exit(0)

accese = config_in_uso()
in_uso = accese or config
USO = "IN USO" if accese else "di una config di " + VPN     # a VPN spenta non si sa quale sia
private_uso, statiche_uso = set(), set()
for c in in_uso:
    for f in {c} | file_di_chiave(c):
        a, b = impronte(leggi(f) or b"")
        private_uso |= a
        statiche_uso |= b
log("VPN accesa con: %s" % ", ".join(sorted(accese)) if accese else "nessun openvpn acceso su questo host")


def che_chiave(chiavi):
    testo = []
    if chiavi[0]:
        testo.append("chiave privata " + USO if chiavi[0] & private_uso else "chiave privata vecchia o di altri")
    if chiavi[1]:
        testo.append("tls-crypt " + USO if chiavi[1] & statiche_uso else "tls-crypt vecchia o di altri")
    return ", ".join(testo) or "archivio di chiavi"


# --- dove con 600 la VPN non rileggerebbe piu' le chiavi
intoccabili = {}
for c in accese | config:
    o = opzioni(c)
    utente = [x[1] for x in o if x[0] == "user" and len(x) > 1]
    if utente and utente[-1] != "root" and not any(x[0] == "persist-key" for x in o):
        for f in file_di_chiave(c):
            intoccabili[f] = "%s passa all'utente %s senza persist-key e lo rilegge" % (c, utente[-1])
try:
    unita = subprocess.check_output(["systemctl", "show", "openvpn*", "-p", "Id", "-p", "User"],
                                    stderr=subprocess.DEVNULL, timeout=30).decode("utf-8", "replace")
except (OSError, subprocess.SubprocessError):
    unita = ""
for blocco in unita.split("\n\n"):
    v = dict(r.split("=", 1) for r in blocco.splitlines() if "=" in r)
    if v.get("User") not in (None, "", "root", "0"):
        for p, _, _ in file_vpn:
            intoccabili.setdefault(p, "%s gira come %s dall'inizio" % (v.get("Id"), v["User"]))

aperti, saltati = [], 0
for p, st, chiavi in file_vpn:
    if not aperto(st):
        log("a posto: %s (%s), %s" % (p, nomi(st), che_chiave(chiavi)))
    elif p in intoccabili:
        saltati += 1
        da_vedere.append("%s (%s): non lo tocco, %s" % (p, nomi(st), intoccabili[p]))
    else:
        aperti.append((p, st))
        log("DA CHIUDERE: %s (%s), %s" % (p, nomi(st), che_chiave(chiavi)))

# --- copie della config fuori da /etc/openvpn
copie, visti, inizio, interrotta = [], {(st.st_dev, st.st_ino) for _, st, _ in file_vpn}, time.time(), False
cartelle_viste = set()
for radice in RADICI:
    if interrotta or os.path.islink(radice) or not os.path.isdir(radice):
        continue
    disco = os.lstat(radice).st_dev
    for cartella, sotto, files in os.walk(radice):
        if time.time() - inizio > MAX_SECONDI:
            interrotta = True
            break
        try:
            st = os.lstat(cartella)
        except OSError:
            sotto[:] = []
            continue
        if st.st_dev != disco or (st.st_dev, st.st_ino) in cartelle_viste:
            sotto[:] = []       # un altro disco, o la stessa cartella da due strade (bind mount)
            continue
        cartelle_viste.add((st.st_dev, st.st_ino))
        sotto[:] = [d for d in sotto if d not in SALTA]
        for n in files:
            if n.lower().endswith(SALTA_EST):
                continue
            p = os.path.join(cartella, n)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode) or not 200 < st.st_size <= MAX_BYTE or (st.st_dev, st.st_ino) in visti:
                continue
            dati = leggi(p)
            if not dati or (b"PRIVATE KEY-----" not in dati and b"BEGIN OpenVPN " not in dati):
                continue
            chiavi = impronte(dati)
            if chiavi[1] or (chiavi[0] and (b"<key>" in dati or chiavi[0] & private_uso)):
                visti.add((st.st_dev, st.st_ino))
                copie.append((p, st, chiavi))
for p, st, chiavi in copie:
    log("copia fuori posto: %s (%s), %s" % (p, nomi(st), che_chiave(chiavi)))
if interrotta:
    log("ricerca delle copie fermata dopo %d secondi: l'elenco puo' non essere completo" % MAX_SECONDI)
for t in da_vedere:
    log("da vedere: " + t)

con_uso = sum(1 for _, _, c in copie if c[0] & private_uso or c[1] & statiche_uso)
coda = "; copie della config altrove: %d (%d con chiavi %s)" % (len(copie), con_uso, USO.lower() if accese else USO) if copie else ""
if saltati:
    coda += "; %d file leggibili da altri NON toccati" % saltati
if len(da_vedere) > saltati:
    coda += "; %d da vedere" % (len(da_vedere) - saltati)
if interrotta:
    coda += "; ricerca delle copie non completa"

if not file_vpn and not copie and not da_vedere:
    fine("niente", "nessuna chiave della VPN" + coda)
if not aperti:
    fine("da vedere" if copie or da_vedere else "a posto", "permessi giusti in %s: %d file%s" % (VPN, len(file_vpn) - saltati, coda))
if MODO != "applica":
    fine("da chiudere", "%d file con chiavi leggibili da altri in %s%s" % (len(aperti), VPN, coda))

# --- applica: solo i file di /etc/openvpn, sul file aperto (mai seguendo un link)
fatti, errori = 0, []
for p, prima in aperti:
    try:
        fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            st = os.fstat(fd)
            if (st.st_dev, st.st_ino) != (prima.st_dev, prima.st_ino):
                raise OSError("cambiato mentre lo guardavo")
            os.fchown(fd, 0, 0)
            os.fchmod(fd, 0o600)
            dopo = os.fstat(fd)
        finally:
            os.close(fd)
        if aperto(dopo):
            raise OSError("i permessi non cambiano (%s)" % nomi(dopo))
    except OSError as e:
        errori.append("%s: %s" % (p, e))
        log("ERRORE: %s: %s" % (p, e))
        continue
    fatti += 1
    testo = "%s: era %s, ora %s" % (p, nomi(prima), nomi(dopo))
    log("chiuso " + testo)
    try:
        subprocess.call(["logger", "-t", "arfea-sicurezza", "chiuso %s (Redmine #1239)" % testo])
    except OSError:
        pass
if accese - config_in_uso():
    errori.append("un openvpn che era acceso non lo e' piu': " + ", ".join(sorted(accese - config_in_uso())))
if errori:
    fine("errore", "%d chiusi; %s%s" % (fatti, "; ".join(errori), coda))
fine("chiusi", "%d file in %s ora solo di root%s" % (fatti, VPN, coda))
PY
}
chiavi_vpn() {
  case $MODE in rilievo|applica) ;; *) esito "errore" "chiavi-vpn vuole rilievo o applica" ;; esac
  chiavi_vpn_py "$MODE"
}

case "$CMD" in
  aggiornamenti) aggiornamenti ;;
  rilievo) rilievo ;;
  cestini) cestini ;;
  password-openhab) password_openhab ;;
  servizi-vecchi) servizi_vecchi "$@" ;;
  chiavi-vpn) chiavi_vpn ;;
  *) echo "uso: $0 aggiornamenti rilievo|applica|rollback-rilievo|rollback | rilievo | cestini rilievo|cancella | password-openhab rilievo|applica | servizi-vecchi rilievo|togli [forza] | chiavi-vpn rilievo|applica"; esito "errore" "comando sconosciuto" ;;
esac
