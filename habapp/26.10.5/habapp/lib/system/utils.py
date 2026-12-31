import functools
import json
import logging
import time
log = logging.getLogger('HABApp')

import HABApp
from HABApp.openhab.items import GroupItem


def _same_value(a, b):
    if a == b:
        return True
    try:
        return float(a) == float(b)
    except (TypeError, ValueError):
        return str(a) == str(b)


def skip_own_default(function, default):
    '''
    Gestore per bindItem quando l'item e' NULL e gli si scrive il valore di
    default. L'evento di quella scrittura (NULL -> default) arriva in un altro
    thread, a volte prima che il __init__ di chi chiama abbia assegnato il
    valore: il gestore trovava l'oggetto a meta' (AttributeError al primo
    avvio, Redmine #1155). Il __init__ assegna comunque lo stesso valore,
    quindi quel primo evento si salta; tutti gli altri passano.
    '''
    first = [True]

    @functools.wraps(function)
    def handler(event):
        if first[0]:
            first[0] = False
            if getattr(event, 'old_value', None) is None and _same_value(event.value, default):
                return None
        return function(event)
    return handler


#Il servizio che salva i valori di gPersistence e li ripristina all'avvio di OpenHAB
SAVED_SERVICE = 'mapdb'
#Quanto si aspetta che parta, in secondi
SAVED_WAIT = 900


def _is_null(value):
    return value is None or str(value) in ('NULL', 'UNDEF', '')


def _same_kind(value, default):
    '''Il valore salvato si puo' usare al posto di quel default? Un numero resta un numero e un
    JSON resta un JSON: chi chiama bindItem converte subito, e un errore li' fermerebbe tutto'''
    try:
        if isinstance(default, (int, float)):
            float(value)
        elif str(default)[:1] in ('[', '{'):
            return type(json.loads(str(value))) is type(json.loads(default))
    except (TypeError, ValueError):
        return False
    return True


def first_value(openhab, itemName, default):
    '''
    Valore da dare a un item ancora vuoto: quello salvato dalla persistenza, se c'e', se no il
    default. Dopo un aggiornamento di OpenHAB la persistenza puo' partire dopo HABApp, e OpenHAB non
    ripristina un item che ha gia' un valore: il default scritto qui cancellava i programmi dei
    termostati e dell'irrigazione (Redmine #1366)
    '''
    try:
        data = openhab.get_persistence_data(itemName, SAVED_SERVICE, None, None).data
    except Exception as e:
        log.debug(f'{itemName}: nessun valore salvato ({e!r})')
        return default
    saved = data[max(data)] if data else None
    if _is_null(saved):
        return default
    if not _same_kind(saved, default):
        log.warning(f'{itemName}: valore salvato non utilizzabile ({saved}), uso {default}')
        return default
    return saved


class Utils(HABApp.Rule):
    def __init__(self):
        super().__init__()
        self._waitingSavedSince = None

    '''
    True quando si possono leggere i valori salvati. Chi crea termostati, zone o carichi lo chiede
    prima e, se e' False, riprova dopo 10 secondi (load_when_ready nelle regole)
    '''
    def saved_values_ready(self):
        try:
            if SAVED_SERVICE in [service.id for service in self.openhab.get_persistence_services()]:
                return True
        except Exception as e:
            log.debug(f'elenco delle persistenze non letto: {e!r}')

        #nessun item da riempire: HABApp e' ripartito da solo, o l'impianto non ha la persistenza
        try:
            if not any(_is_null(item.value) for item in GroupItem.get_item('gPersistence').members):
                return True
        except Exception:
            #il gruppo non c'e': installazione nuova, niente di salvato
            return True

        now = time.monotonic()
        if self._waitingSavedSince is None:
            self._waitingSavedSince = now
            log.warning(f'aspetto che OpenHAB carichi i valori salvati ({SAVED_SERVICE})')
        if now - self._waitingSavedSince < SAVED_WAIT:
            return False
        log.error(f'{SAVED_SERVICE} non e\' partito in {SAVED_WAIT // 60} minuti: gli item vuoti prendono i valori di fabbrica')
        return True

    '''
    Get openHAB item and binds it to a function triggered on state change
    based on variable createIfNotExist:
        if true = create item and set default value
        if false do not create item and return None
    '''
    def bindItem(self, itemName, function=None, event=None, defaultValue=None):
        if self.openhab.item_exists(itemName):
            myItem = self.openhab.get_item(itemName)
            ret = None
            if (myItem.state == None or myItem.state == 'NULL') and defaultValue != None:
                ret = first_value(self.openhab, itemName, defaultValue)
                self.listen_event(itemName, skip_own_default(function, ret), event)
                self.sendUpdateToItem(itemName, ret)
            else:
                self.listen_event(itemName, function, event)
                ret = myItem.state
        else:
            ret = defaultValue

        return ret
    '''
    Send a command to an item
    '''
    """ def sendUpdateToItem(th, itemName, itemValue):
        self.openhab.post_update(f'{th.name}_{itemName}', itemValue)
        th.__dict__[f'{th.name}_{itemName}'] = itemValue """

    def sendUpdateToItem(self, itemName, itemValue):
        self.openhab.post_update(itemName, itemValue)

    def sendCommandToItem(self, itemName, itemValue):
        self.openhab.send_command(itemName, itemValue)
    '''
    Convert on/off from switch to number
    '''
    def convertSwitchToNumber(self, type, status):
        if type == 'switch':
            return status
        if type == 'number':
            if status == "ON":
                return 1
            else:
                return 0
    '''
    Convert a state read back from an item into ON/OFF, based on the item type.
    Returns None when the state carries no usable value (NULL/UNDEF, wrong type)
    '''
    def convertNumberToSwitch(self, type, status):
        if status is None or status == 'NULL' or status == 'UNDEF':
            return None
        if type == 'switch':
            return str(status)
        if type == 'number':
            try:
                return "ON" if float(status) != 0 else "OFF"
            except (TypeError, ValueError):
                return None

    def set_stateDescription_metadata(self, itemName, pattern):
        self.openhab.set_metadata(itemName, "stateDescription", "displayState", {"pattern": str(pattern)} )


    def create_group(self, itemName, **kwargs):
        create_group(self.openhab, itemName, **kwargs)


def create_group(openhab, itemName, label=None, category=None, tags=None, groups=None,
                 group_type=None, group_function=None, group_function_params=None):
    """create_item di un gruppo, ma solo se manca o e' diverso da come lo si vuole.

    OpenHAB 5 manda l'evento di un gruppo con funzione senza parametri (SUM, MAX)
    senza il campo params, e HABApp lo scarta con un errore nel log a ogni avvio
    (Redmine #518, #829). Un gruppo gia' com'e' non si riscrive: niente evento,
    niente errore. Se qualcosa e' diverso, o non si riesce a leggerlo, si crea
    come prima."""
    try:
        cur = openhab.get_item(itemName) if openhab.item_exists(itemName) else None
    except Exception:
        cur = None
    if cur is not None and cur.type == 'Group':
        fn = cur.group_function
        same = (cur.group_type == group_type
                and (fn.name if fn else None) == group_function
                and tuple(fn.params if fn else ()) == tuple(group_function_params or ())
                and (cur.label or None) == (label or None)
                and (cur.category or None) == (category or None)
                and set(cur.tags or ()) == set(tags or ())
                and set(cur.groups or ()) == set(groups or ()))
        if same:
            return
    openhab.create_item("Group", itemName, label=label, category=category, tags=tags,
                        groups=groups, group_type=group_type, group_function=group_function,
                        group_function_params=group_function_params)
