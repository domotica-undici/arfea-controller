"""Software installato sulla centralina (Redmine #1186).

Per ogni servizio: l'immagine scritta in arfea.yml, quella con cui e' nato il
container e la versione vera. La versione si legge dall'etichetta OCI
dell'immagine in uso (``org.opencontainers.image.version``: la portano
OpenHAB, mosquitto, zwave-js-ui e zigbee2mqtt), e senza etichetta dal tag; un
tag come ``latest`` non dice la versione, e allora resta vuota. Poi il codice
HABApp, il controller e l'host (sistema operativo, modello, kernel, Docker).

Solo lettura: niente si scarica e niente si avvia.
"""
from __future__ import annotations

import logging
import os
import platform
import re
from pathlib import Path
from typing import TYPE_CHECKING

from docker.errors import DockerException

from .models import ServiceVersion, VersionsInfo

if TYPE_CHECKING:
    from .config import ConfigManager
    from .docker_manager import DockerManager
    from .habapp_manager import HABAppManager

logger = logging.getLogger(__name__)

_VERSION_LABELS = (
    "org.opencontainers.image.version",
    "org.label-schema.version",
    "version",
)
_TAG_VERSION = re.compile(r"^v?(\d+(?:\.\d+)+)")


def _image_version(labels: dict | None, ref: str) -> str:
    """Versione di un'immagine: etichetta, se no il tag (``5.2.5``,
    ``2.1.2-alpine`` -> ``2.1.2``), se no vuota."""
    for key in _VERSION_LABELS:
        value = (labels or {}).get(key, "").strip()
        if value:
            return value
    tag = ref.rsplit("/", 1)[-1]
    tag = tag.split("@", 1)[0]
    tag = tag.rsplit(":", 1)[1] if ":" in tag else ""
    match = _TAG_VERSION.match(tag)
    return match.group(1) if match else ""


def _read(path: Path) -> str:
    try:
        return path.read_text(errors="replace")
    except OSError:
        return ""


def _host_os(root: Path) -> str:
    """PRETTY_NAME di /etc/os-release dell'host."""
    for line in _read(root / "etc" / "os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            return line.split("=", 1)[1].strip().strip('"').strip("'")
    return ""


def _host_model(root: Path) -> str:
    """Modello della scheda (device tree: ODROID, Raspberry) o del PC (DMI)."""
    model = _read(root / "sys" / "firmware" / "devicetree" / "base" / "model")
    model = model.replace("\0", "").strip()
    if model:
        return model
    dmi = root / "sys" / "class" / "dmi" / "id"
    parts = [_read(dmi / "sys_vendor").strip(), _read(dmi / "product_name").strip()]
    return " ".join(p for p in parts if p)


def _service(name: str, svc, enabled: bool, docker: "DockerManager") -> ServiceVersion:
    out = ServiceVersion(name=name, enabled=enabled, image=svc.image)
    client = docker.client
    container = docker._get_container(svc.container_name)
    if container is None:
        return out
    out.state = container.status
    attrs = container.attrs or {}
    out.running_image = (attrs.get("Config") or {}).get("Image", "")
    running_id = attrs.get("Image", "")
    labels: dict = {}
    try:
        image = client.images.get(running_id) if running_id else None
        labels = (image.labels if image is not None else {}) or {}
    except DockerException:
        pass  # immagine del container tolta: resta il tag
    out.version = _image_version(labels, out.running_image or svc.image)
    # Il tag di arfea.yml punta a un'altra immagine: aggiornata e non ricreata,
    # o il servizio nato da un tag diverso
    if out.running_image and out.running_image != svc.image:
        out.to_recreate = True
    else:
        try:
            out.to_recreate = bool(running_id) and client.images.get(svc.image).id != running_id
        except DockerException:
            pass  # tag non scaricato: lo dice gia' running_image
    return out


def collect(
    cfg: "ConfigManager",
    docker: "DockerManager",
    habapp: "HABAppManager",
    controller_version: str,
    root: Path,
) -> VersionsInfo:
    info = VersionsInfo(
        controller=controller_version,
        python=platform.python_version(),
        release=cfg.config.controller.release or "",
        host_os=_host_os(root),
        host_model=_host_model(root),
        kernel=os.uname().release,
    )
    try:
        info.habapp_code = habapp.deployed_version()
        info.habapp_code_on_board = habapp.source_version()
    except OSError as exc:
        logger.warning("Versioni: codice HABApp non letto: %s", exc)
    try:
        ver = docker.client.version()
        info.docker = ver.get("Version", "")
        info.architecture = ver.get("Arch", "")
    except DockerException as exc:
        logger.warning("Versioni: Docker non risponde: %s", exc)
        return info

    effective = cfg.resolve_effective_enabled()
    order = cfg.get_startup_order()      # accesi nell'ordine di avvio, poi gli spenti
    for name in order + sorted(n for n in cfg.config.services if n not in order):
        svc = cfg.config.services[name]
        try:
            info.services.append(_service(name, svc, bool(effective.get(name)), docker))
        except DockerException as exc:
            logger.warning("Versioni: %s non letto: %s", name, exc)
            info.services.append(ServiceVersion(name=name, enabled=bool(effective.get(name)),
                                                image=svc.image))
    return info
