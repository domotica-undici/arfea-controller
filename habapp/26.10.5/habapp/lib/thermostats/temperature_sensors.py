'''
    Temperature sensor object
    This class manages a temperature sensor belonging to a thermostat
    Used with virtual thermosat

    About the items:
        1) physical devices with embedded Temperature sensor: do not add sensor in thermo.yml
        or
        2) physical devices without embedded Temperature sensor or virtual thermostat: add sensor in thermo.yml
            example thermo.yml: 
              - name: TermostatoMatrimoniale
                model: mh8
                ...
                temperature: temperaturaMatrimoniale

'''

import logging
log = logging.getLogger('HABApp')

import HABApp
from HABApp.core.events import ValueChangeEventFilter
from thermostats.utils import THUtils
from system.utils import Utils

class TemperatureSensor(HABApp.Rule):
    def __init__(self, thConfig=None, commons=None):
        super().__init__()

        self.utils = Utils()
        self.thutils = THUtils()

        self.name = str(thConfig['name'])

        if 'temperature_sensor' in thConfig:
            #if is defined in thermo.yml
            itemName = thConfig['temperature_sensor']
        else:
            #if is not defined in thermo.yml
            itemName = f'{str(self.name)}_temperature'

        #this will put the sensor under the thermostat's group
        self.thutils.create_item('temperature_sensor', itemName, [str(thConfig['ambient']), "gTemperatureSensors", self.name])

        self._itemName = itemName

        #senza valore di default: un item NULL deve restare NULL, non diventare 0 (Redmine #979)
        self._temperature = self.valid_temperature(self.utils.bindItem(
                            itemName, 
                            self.temperature_changed, 
                            ValueChangeEventFilter()))

    @property
    def get_name(self):
        return str(self._itemName)
        
    '''
    Temperatura in float, None se non si puo' credere a quella del sensore: NULL, UNDEF, lo 0 tondo
    di un sensore guasto o mai letto, i valori impossibili (-127 e 85 delle sonde 1-Wire).
    Presi per buoni farebbero partire l'antigelo, cioe' la caldaia (Redmine #979)
    '''
    def valid_temperature(self, value):
        try:
            value = float(value)
        except (TypeError, ValueError):
            return None

        return value if value != 0.0 and -30.0 <= value <= 60.0 else None

#_temperature. None = non si conosce
    @property
    def temperature(self):
        return self._temperature

    @temperature.setter
    def temperature(self, new_value):        
        self._temperature = self.valid_temperature(new_value)

    #Triggered by item value change
    def temperature_changed(self, event):
        #NULL e UNDEF nel corso del funzionamento (item ricaricati, binding riavviato): vale l'ultima letta
        if event.value is None or str(event.value) in ('NULL', 'UNDEF'):
            return

        self.temperature = event.value
