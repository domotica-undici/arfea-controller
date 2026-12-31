#!/bin/bash
###############################################################################
# Definizione UNICA del sottoinsieme HABApp distribuibile.
#
# Sorgente di verita': habapp/26.10.5/habapp/ nella repo privata. Da li' i
# sorgenti vengono presi COSI' COME SONO da:
#   - scripts/build-update-tarball.sh -> dentro arfea-controller.tar.xz (OTA),
#     da cui il controller deploya le sole funzioni scelte sull'impianto;
#   - scripts/export-public.sh        -> nella repo pubblica.
# Nessuna copia intermedia: si modifica la repo e i due canali seguono.
#
# Cosa NON e' distribuibile e perche':
#   rules/aasystem/      arfea.py e time.py sono stati rimossi: il loro lavoro
#                        lo fanno skeleton (arfea_system.js) e controller, che
#                        li toglie anche dagli impianti (_OBSOLETE_RULE_FILES,
#                        Redmine #241, #519). ECCEZIONE: tools.py, vedi
#                        HABAPP_RULE_FILES.
#   params/              configurazione DELL'IMPIANTO, non un template: thermo.yml
#                        e' un impianto reale. Sull'impianto i params li crea il
#                        controller vuoti ({}) e li si edita dalla Web UI.
#   config/              thing_*.yml non servono alle tre funzioni
#   log/                 runtime
###############################################################################

HABAPP_VER="26.10.5"
HABAPP_SRC_REL="habapp/${HABAPP_VER}/habapp"

# lib/ deployabili. system/ e' la base comune (utils.py), le altre sono per-funzione.
HABAPP_LIB_DIRS=(system thermostats irrigation loads)

# rules/ deployabili: una per funzione attivabile dalla Web UI.
# Deve restare allineato a _FUNCTIONS in arfea-controller/app/habapp_manager.py,
# che decide cosa copiare sull'impianto in base alle funzioni scelte.
HABAPP_RULE_DIRS=(thermostats irrigation loads)

# rules/ deployabili file per file: la BASE COMUNE, che serve a tutte le funzioni
# e non appartiene a nessuna. aasystem/tools.py definisce la regola 'Tools' (i
# timer), che termostati, carichi e irrigazione prendono con get_rule('Tools').
# Senza, get_rule solleva KeyError e la funzione muore al primo termostato/carico
# /zona: l'impianto resta con i soli item globali e nessuno se ne accorge, perche'
# l'errore finisce solo in HABApp.log. Il resto di aasystem/ resta escluso.
HABAPP_RULE_FILES=(aasystem/tools.py)

# File singoli alla radice di habapp/
HABAPP_ROOT_FILES=(config.yml logging.yml)

# Path (relativi alla radice della repo) esclusi dalla repo pubblica.
# Usata da export-public.sh, che filtra l'output di `git ls-files`.
# NB: rules/aasystem/ non si esclude: tools.py e' in HABAPP_RULE_FILES e deve
# uscire anche nel pubblico.
HABAPP_EXCLUDE_REGEX="^habapp/${HABAPP_VER//./\\.}/habapp/(params/|config/|log/)"
