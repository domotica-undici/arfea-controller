'''
    Main class contains common support_tool
'''

import logging
log = logging.getLogger('HABApp')

import HABApp
import datetime

class Tools(HABApp.Rule):
    def __init__(self):
        super().__init__()
        self.object = None 
        self.timers = {}

    def startCountdown(self, name):
        log.debug(f'resetto il timer {name}')
        if name in self.timers:
            self.timers[name].reset()

    def createTimer(self, name, countdownTime, function):
        self.cancelTimer(name)
        self.timers[name]=self.run.countdown(countdownTime, function)

    #cancel the job
    def cancelTimer(self, name):
        timer = self.timers.pop(name, None)
        if timer is not None:
            timer.cancel()

    #Stops the countdown so it can be started again with a call to reset
    def pauseTimer(self, name):
        if name in self.timers:
            self.timers[name].stop()

    #Tempo che manca, come HH:MM. "0" se il timer non c'e' o e' fermo.
    #Non si usa remaining() di HABApp: dalla 26.11 va in errore (py_timedelta non esiste piu'), e un
    #termostato in manuale a tempo smetteva di regolare (Redmine #1368)
    def getRemainingTimer(self, name):
        nextRun = self.timers[name].next_run_datetime if name in self.timers else None
        if nextRun is None:
            return "0"
        minutes = max(0, int((nextRun - datetime.datetime.now()).total_seconds() // 60))
        return f"{minutes // 60:02}:{minutes % 60:02}"

Tools()
