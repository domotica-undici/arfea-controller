#!/bin/bash

###############################################################################
# Genera arfea-controller.tar.xz per il self-update delle centraline
#
# Contenuto del tarball:
#   arfea-controller/
#     app/                    # Codice Python FastAPI
#     Dockerfile
#     docker-compose.yml
#     requirements.txt
#     docs/MANUALE.md
#     MANUALE.md              # rimando a docs/ (i controller installati ne hanno uno vecchio)
#     config/                 # arfea.yml template (solo prima installazione)
#     skeleton-openhab/       # File OpenHAB
#       conf/                   # items, regole JS, sitemap classica,
#         html/semantic/        #   sfondi delle card per tag (da openhab-semantic-icons/svg)
#       cont-init.d/
#       ui/                     # widget + page YAML da importare via REST API
#     templates/              # Config predefinite per servizi opzionali
#       zigbee2mqtt/
#       zwave-js-ui/
#     habapp/<ver>/           # Regole + librerie HABApp (config.yml, logging.yml,
#                             # lib/, rules/): il controller ne deploya le sole
#                             # funzioni scelte quando si abilita HABApp
#     migrations/             # Script di migrazione versione (release certificate)
#     scripts/                # Script utili (fallback manuali)
#       update.sh                 # aggiornamento del controller a mano
#       import-ui-components.sh
#       arfea-controller-guard.sh # guardiano sull'host (lo installa il controller)
#       pulizia-post-migrazione.sh # pulizia del disco a fine aggiornamento
#     script/                 # copia di scripts/, per i controller fino alla 1.9.14
#     MANIFEST.sha256         # sha256 di ogni file (config/ esclusa)
#
# Accanto al tarball scrive la firma arfea-controller.tar.xz.minisig (Redmine
# #772): minisign chiede la passphrase della chiave (ARFEA_OTA_KEY, default
# ~/.arfea/ota-principale.key). Senza firma valida le centraline non lo
# installano. Si rifiuta se app/keys ha chiavi di prova (ARFEA_OTA_PROVA=1 solo
# per le prove); ARFEA_OTA_SENZA_FIRMA=1 costruisce senza firmare (non pubblicabile).
#
# Uso:
#   ./scripts/build-update-tarball.sh
#   ./scripts/build-update-tarball.sh /percorso/output/
###############################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/ota-firma.sh
source "$SCRIPT_DIR/ota-firma.sh"
KEYS_DIR="$REPO_DIR/arfea-controller/app/keys"
ota_keys_check "$KEYS_DIR" || exit 1
if [[ "${ARFEA_OTA_SENZA_FIRMA:-}" != 1 ]]; then
  ota_need_minisign || exit 1
  [[ -f "$OTA_KEY" ]] || { echo "ERRORE: chiave privata $OTA_KEY non trovata (ARFEA_OTA_KEY)" >&2; exit 1; }
fi
OUTPUT_DIR="${1:-$REPO_DIR/ota}"
TARBALL_NAME="arfea-controller.tar.xz"

STAGING_DIR=$(mktemp -d)
STAGING="$STAGING_DIR/arfea-controller"

echo "Preparazione tarball aggiornamento..."

mkdir -p "$STAGING"

# ── Controller files ──
cp "$REPO_DIR/arfea-controller/Dockerfile" "$STAGING/"
cp "$REPO_DIR/arfea-controller/docker-compose.yml" "$STAGING/"
cp "$REPO_DIR/arfea-controller/requirements.txt" "$STAGING/"
mkdir -p "$STAGING/docs"
cp "$REPO_DIR/docs/MANUALE.md" "$STAGING/docs/"
# Il self-update sostituisce i file ma non toglie quelli spariti: senza questo, sulla
# centralina resterebbe per sempre il manuale della versione vecchia.
echo "Il manuale è in docs/MANUALE.md" > "$STAGING/MANUALE.md"
cp -r "$REPO_DIR/arfea-controller/app" "$STAGING/app"
# config/ serve solo per la prima installazione (install.sh).
# Il self-update del controller salta volutamente config/ per non sovrascrivere
# arfea.yml con le impostazioni dell'utente — vedi _extract_and_install in main.py.
cp -r "$REPO_DIR/arfea-controller/config" "$STAGING/config"

# ── Skeleton OpenHAB ──
mkdir -p "$STAGING/skeleton-openhab"
cp -r "$REPO_DIR/skeleton-openhab/conf" "$STAGING/skeleton-openhab/conf"
cp -r "$REPO_DIR/skeleton-openhab/cont-init.d" "$STAGING/skeleton-openhab/cont-init.d"
cp -r "$REPO_DIR/skeleton-openhab/ui" "$STAGING/skeleton-openhab/ui"
# Sfondi delle card della Main UI, uno per tag semantico: OpenHAB li serve da
# conf/html come /static/semantic/<tag>.svg e il controller li assegna alle card
# della Home (app/semantic_cards.py). Sorgenti in openhab-semantic-icons/.
mkdir -p "$STAGING/skeleton-openhab/conf/html/semantic"
cp "$REPO_DIR/openhab-semantic-icons/svg/"*.svg "$STAGING/skeleton-openhab/conf/html/semantic/"

# ── Template config (zigbee2mqtt, zwave-js-ui) ──
if [[ -d "$REPO_DIR/templates" ]]; then
  cp -r "$REPO_DIR/templates" "$STAGING/templates"
fi

# ── Sorgenti HABApp (regole + librerie) ──
# Viaggiano nell'OTA come skeleton-openhab/ e templates/: sull'impianto finiscono
# in $DATA_PATH/arfea-controller/habapp/<ver>/ e il controller ne deploya in
# openhab/conf/habapp SOLO le funzioni scelte (habapp_manager.py). Cosi'
# abilitare HABApp non richiede rete e la versione dei sorgenti e' sempre quella
# del controller in esecuzione. Il sottoinsieme e' definito in habapp-subset.sh.
# shellcheck source=scripts/habapp-subset.sh
source "$SCRIPT_DIR/habapp-subset.sh"
HABAPP_SRC="$REPO_DIR/$HABAPP_SRC_REL"
if [[ -d "$HABAPP_SRC" ]]; then
  HABAPP_DST="$STAGING/habapp/$HABAPP_VER"
  mkdir -p "$HABAPP_DST/lib" "$HABAPP_DST/rules"
  for f in "${HABAPP_ROOT_FILES[@]}"; do
    cp "$HABAPP_SRC/$f" "$HABAPP_DST/"
  done
  for d in "${HABAPP_LIB_DIRS[@]}"; do
    cp -r "$HABAPP_SRC/lib/$d" "$HABAPP_DST/lib/$d"
  done
  for d in "${HABAPP_RULE_DIRS[@]}"; do
    cp -r "$HABAPP_SRC/rules/$d" "$HABAPP_DST/rules/$d"
  done
  for f in "${HABAPP_RULE_FILES[@]}"; do
    mkdir -p "$HABAPP_DST/rules/$(dirname "$f")"
    cp "$HABAPP_SRC/rules/$f" "$HABAPP_DST/rules/$f"
  done
  echo "  HABApp $HABAPP_VER: incluse regole [${HABAPP_RULE_DIRS[*]}] + base [${HABAPP_RULE_FILES[*]}]"
else
  echo "  ATTENZIONE: sorgenti HABApp assenti ($HABAPP_SRC), tarball senza HABApp" >&2
fi

# ── Migrazioni di versione (release certificate) ──
# Finiscono in $DATA_PATH/arfea-controller/migrations/ e sono eseguite dal
# release_manager durante l'apply di un upgrade (pre.sh/post.sh per versione).
if [[ -d "$REPO_DIR/migrations" ]]; then
  cp -r "$REPO_DIR/migrations" "$STAGING/migrations"
fi

# ── Script utili (fallback manuali, migrazione, ecc.) ──
mkdir -p "$STAGING/scripts"
cp "$REPO_DIR/scripts/import-ui-components.sh" "$STAGING/scripts/"
cp "$REPO_DIR/scripts/migrate-to-controller.sh" "$STAGING/scripts/"
# Passaggio della rete a NetworkManager (gestione LAN/wifi/AP dalla Web UI):
# sugli impianti gia' installati arriva con l'OTA e si lancia a mano.
cp "$REPO_DIR/scripts/arfea-network-nm.sh" "$STAGING/scripts/"
# Guardiano sull'host (Redmine #355): il controller lo installa in
# /usr/local/sbin con un timer, e lo usa per il rebuild del self-update.
cp "$REPO_DIR/scripts/arfea-controller-guard.sh" "$STAGING/scripts/"
# Pulizia del disco: il controller la lancia sull'host a fine aggiornamento di
# versione (--dopo-aggiornamento, Redmine #542) e a fine aggiornamento suo (#1363).
cp "$REPO_DIR/scripts/pulizia-post-migrazione.sh" "$STAGING/scripts/"
# Aggiornamento del controller a mano, col nome che ha in ogni progetto (Redmine #1330).
cp "$REPO_DIR/scripts/update.sh" "$STAGING/scripts/"
# Il posto di prima: fino alla 1.9.14 il controller, e chi lavora sulla centralina,
# cercano questi file in script/ (Redmine #1330). Si toglie quando la flotta e' tutta
# dalla 1.9.15 in su. Copie e non un link: l'installazione del controller salta i link.
cp -r "$STAGING/scripts" "$STAGING/script"

# ── Pulizia file non necessari ──
find "$STAGING" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
find "$STAGING" -name "*.pyc" -delete 2>/dev/null || true

# ── MANIFEST.sha256 (Redmine #355) ──
# sha256 di ogni file, config/ esclusa (l'aggiornamento non la tocca). Il
# controller controlla con questo i file estratti prima di installarli, e i suoi
# file a ogni avvio; il guardiano sull'host prima di ogni build.
( cd "$STAGING" && find . -type f ! -path './config/*' -printf '%P\n' | LC_ALL=C sort \
    | xargs -d '\n' sha256sum ) > "$STAGING_DIR/MANIFEST.sha256"
mv "$STAGING_DIR/MANIFEST.sha256" "$STAGING/MANIFEST.sha256"
echo "  MANIFEST.sha256: $(wc -l < "$STAGING/MANIFEST.sha256") file"

# ── Creazione tarball ──
tar -cJf "$OUTPUT_DIR/$TARBALL_NAME" -C "$STAGING_DIR" arfea-controller

rm -rf "$STAGING_DIR"

TARBALL_SIZE=$(du -h "$OUTPUT_DIR/$TARBALL_NAME" | cut -f1)
echo "Tarball creato: $OUTPUT_DIR/$TARBALL_NAME ($TARBALL_SIZE)"

# ── Firma (Redmine #772) ──
VERSION=$(grep -m1 '^VERSION = ' "$REPO_DIR/arfea-controller/app/main.py" | cut -d'"' -f2)
rm -f "$OUTPUT_DIR/$TARBALL_NAME.minisig"
if [[ "${ARFEA_OTA_SENZA_FIRMA:-}" == 1 ]]; then
  echo "ATTENZIONE: tarball NON firmato (ARFEA_OTA_SENZA_FIRMA=1): le centraline non lo installano" >&2
else
  ota_sign "$OUTPUT_DIR/$TARBALL_NAME" arfea-controller "$VERSION"
  # La chiave che firma deve essere fra quelle del controller: se no, dalla
  # prossima volta le centraline con questa versione rifiuterebbero le sue firme.
  if out=$(ota_verify "$OUTPUT_DIR/$TARBALL_NAME" arfea-controller "$VERSION" "$KEYS_DIR"); then
    echo "  $out"
  else
    echo "ATTENZIONE: $out: la chiave usata non e' fra quelle di app/keys (va bene solo durante una rotazione)" >&2
  fi
fi
