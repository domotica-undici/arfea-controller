import logging
log = logging.getLogger('HABApp')

import HABApp
from HABApp.core.events import ValueChangeEventFilter

"""
This class represents a load. for an item to be managed here it must be into the group named as "gLoads"
"""
class Load(HABApp.Rule):
    def __init__(self, load):
        super().__init__()

        self.name = load['name']

        self.label = self.name
        if 'label' in load:
            self.label = load['label']

#Create item for load
        itemName = self.name
        self.openhab.create_item("Switch", itemName, label=self.label, tags=['WhiteGood'], groups=["gLoads"])
        self.openhab.send_command(itemName, "ON")

        #NC si tratta come NO (Redmine #303). Il carico vale "ON = collegato": un contatto
        #davvero normalmente chiuso si inverte verso il rele' (profilo sul link o item a parte),
        #non rispondendo agli eventi dell'item stesso. L'inversione qui rispondeva al proprio
        #cambio di stato col comando opposto, e il rele' commutava all'infinito.
        self._type = str(load['type']).strip().upper()
        if self._type == "NC":
            log.warning(f"Carico {self.name}: type NC trattato come NO (ON = carico collegato). "
                        "Se il contatto e' davvero NC, inverti sul link dell'item (Redmine #303)")
            self._type = "NO"
        self._status = "ON"
        self._priority = None #load['priority']
        self._consumptionWhenDisconnected = 0.0
        self._theoricalConsumption = 0.0

        self.listen_event(itemName, self.load_status_changed, ValueChangeEventFilter())

    def load_status_changed(self, event):
        status = str(event.value)
        self.nonc(status)

#manda al carico lo stato che ha preso: con NO e' lo stesso valore, quindi nessun nuovo
#cambio di stato e nessun ciclo. L'inversione per NC non c'e' piu' (Redmine #303).
    def nonc(self, status):
        self.openhab.send_command(self.name, status)
