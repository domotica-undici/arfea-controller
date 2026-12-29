"""Prova dei mestieri della scheda wifi (arfea-controller/app/wifi_guard.py), senza
centralina: file, servizi e profili sono finti. Redmine #1352.

USO: python3 scripts/prove-rete/ruoli.py"""
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../arfea-controller"))
from app import wifi_guard as g
ok=0
def eq(a,b,m):
    global ok
    assert a==b, f"{m}: {a!r} != {b!r}"; ok+=1
eq(g._wpa_ssid('"casa di prova"'),"casa di prova","ssid"); eq(g._wpa_ssid('"con "virgolette""'),'con "virgolette"',"ssid")
eq(g._wpa_ssid('P"caff\\xc3\\xa8 \\"x\\" \\\\"'),'caffè "x" \\',"ssid P"); eq(g._wpa_ssid("6361736120"),"casa ","ssid hex")
eq(g._wpa_networks('ctrl_interface=/run/wpa_supplicant\n\nnetwork={\n  ssid="a}b"\n  scan_ssid=1\n  psk="x"\n}\nnetwork={\n  ssid="due"\n}\n'),[{"ssid":"a}b","name":"","hidden":True},{"ssid":"due","name":"","hidden":False}],"reti")
W='ctrl_interface=/run/wpa_supplicant\n\nnetwork={\n  ssid=P"c}a"\n  key_mgmt=%s\n  ieee80211w=%s\n  psk="ieee80211w=1"\n}\n'
eq(g._without_pmf(W%("WPA-PSK WPA-PSK-SHA256 SAE","1")),W%("WPA-PSK","0"),"802.11w tolto (#1364)")
for m,w in (("WPA-PSK","0"),("SAE","2"),("SAE","1"),("WPA-PSK-SHA256 SAE","1"),("WPA-PSK WPA-PSK-SHA256","2")): eq(g._without_pmf(W%(m,w)),W%(m,w),f"802.11w resta: {m} {w}")
eq(g._without_pmf(W%("WPA-EAP WPA-EAP-SHA256","1")+W%("SAE","1")),W%("WPA-EAP","0")+W%("SAE","1"),"802.11w: rete per rete")
_read,_host=g._read,g._host; g._read=lambda p: "phy0\n"
def cifrari(t): g._host=lambda c,timeout=0: type("R",(),{"stdout":t}); return g.pmf_supported("wlan0")
eq((cifrari("Supported Ciphers:\n * CCMP-128 (00-0f-ac:4)\n"),cifrari("Supported Ciphers:\n * CCMP-128 (00-0f-ac:4)\n * CMAC (00-0f-ac:6)\n"),cifrari("")),(False,True,True),"cifrari della scheda")
g._read,g._host=_read,_host
files,units,active,types_,ips,oper={},set(),{},{},{},{}
g._read=lambda p: files.get(p,oper.get(p.split("/")[4],"") if p.endswith("operstate") else ""); g._exists=lambda p: p in files
g._unit_in_use=lambda u: u in units; g._nm_connection=lambda d: active.get(d,""); g._iw_type=lambda d: types_.get(d,"managed")
g.kernel_ipv4=lambda d: ips.get(d,[])
def role(profiles=(),dev="wlan0"):
    c=g._read_role(dev,list(profiles)); return c.role,c.manager
def prof(name,mode="infrastructure",auto=True,dev=""): return dict(name=name,device=dev,autoconnect=auto,mode=mode,ssid=name,hidden=False)
E=prof("arfea-ap","ap",False,"wlan0")
eq(role([E]),("free",""),"solo ap di emergenza")
types_["wlan0"]="AP"; active["wlan0"]="arfea-ap"; eq(role([E]),("free",""),"ap di emergenza acceso")
eq(role([E,prof("arfea-wifi")]),("client","nm"),"ap di emergenza acceso, rete configurata")
active.clear(); eq(role([E]),("ap","other"),"AP di un altro programma"); types_.clear()
files["/etc/create_ap.conf"]="X=1\nWIFI_IFACE=wlan0\n"; eq(role(),("free",""),"create_ap configurato ma spento")
units.add("create_ap"); eq(role([prof("casa")]),("ap","create_ap"),"create_ap"); eq(role(dev="wlan1"),("free",""),"create_ap su un'altra scheda"); units.clear(); files.clear()
eq(role([prof("mio-ap","ap")]),("ap","nm"),"AP fatto a mano in NM"); eq(role([prof("mio-ap","ap",False)]),("free",""),"AP di NM spento")
eq(role([prof("casa",auto=False)]),("free",""),"profilo spento apposta"); active["wlan0"]="casa"; eq(role([prof("casa",auto=False)]),("client","nm"),"lo stesso, in uso"); active.clear()
eq(role([prof("casa",dev="wlan1")]),("free",""),"profilo di un'altra scheda")
files["/run/netplan/wpa-wlan0.conf"]='network={\n ssid="c"\n}\n'; eq(role([E,prof("casa")]),("client","networkd"),"netplan, senza indirizzo"); files.clear()
files["/etc/network/interfaces"]="auto lo\niface lo inet loopback\nallow-hotplug wlan0\niface wlan0 inet dhcp\n"; eq(role(),("client","other"),"ifupdown"); files.clear()
oper["wlan0"]="up"; ips["wlan0"]=["1.2.3.4/24"]; eq(role(),("client","other"),"in rete per mano d'altri"); ips.clear(); eq(role(),("client","other"),"resta suo anche senza indirizzo")
print("ok", ok)
