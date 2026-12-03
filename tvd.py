"""tvd: stays connected to one Chromecast and talks JSON lines over stdin/stdout.

Run with catt's Python (it has pychromecast):
    ~/.local/share/pipx/venvs/catt/bin/python -u tvd.py <tv-ip>

stdout events:
    {"type": "status", "online": true, "name": ..., "state": "PLAYING", "title": ..., "position": 12.3,
     "duration": 3600, "volume": 10, "muted": false, "subs": true}
    {"type": "offline"}            the TV can't be reached (it keeps retrying)
stdin commands:
    {"cmd": "play" | "pause" | "stop" | "refresh"}
    {"cmd": "seek", "to": 123.4}
    {"cmd": "volume", "level": 10}     0-100
    {"cmd": "mute", "on": true}
    {"cmd": "subs", "on": true}
"""
import json
import sys
import threading
import time

import pychromecast
from pychromecast.controllers.media import MediaStatusListener
from pychromecast.controllers.receiver import CastStatusListener
from pychromecast.discovery import get_device_info
from pychromecast.socket_client import ConnectionStatusListener

IP = sys.argv[1]
out_lock = threading.Lock()
cast = None
name = None
online = False


def emit(obj):
    with out_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()


def snapshot():
    if cast is None or not online:
        return
    cs = cast.status
    ms = cast.media_controller.status
    state = (ms.player_state if ms else None) or "UNKNOWN"
    active = bool(ms and ms.content_id) and state not in ("IDLE", "UNKNOWN")
    emit({
        "type": "status",
        "online": True,
        "name": name,
        "state": state if active else "IDLE",
        "title": (ms.title or "") if active else None,
        "position": (ms.adjusted_current_time or 0) if active else 0,
        "duration": (ms.duration or 0) if active else 0,
        "volume": round((cs.volume_level or 0) * 100) if cs else None,
        "muted": bool(cs.volume_muted) if cs else False,
        "subs": bool(ms.current_subtitle_tracks) if active else False,
    })


class Listener(MediaStatusListener, CastStatusListener, ConnectionStatusListener):
    def new_media_status(self, status):
        snapshot()

    def load_media_failed(self, queue_item_id, error_code):
        emit({"type": "error", "msg": f"TV couldn't load the video (error {error_code})"})

    def new_cast_status(self, status):
        # another sender (catt) may have started a new player session: ask it for media status
        try:
            cast.media_controller.update_status()
        except Exception:
            pass
        snapshot()

    def new_connection_status(self, status):
        global online
        if status.status == "CONNECTING":
            return
        online = status.status == "CONNECTED"
        if online:
            snapshot()
        else:
            emit({"type": "offline"})


def connect():
    global cast, name, online
    while True:
        try:
            info = get_device_info(IP)
            if info:
                c = pychromecast.get_chromecast_from_host(
                    (IP, 8009, info.uuid, info.model_name, info.friendly_name), tries=None, retry_wait=3)
                listener = Listener()
                c.register_connection_listener(listener)
                c.register_status_listener(listener)
                c.media_controller.register_status_listener(listener)
                c.wait(timeout=10)
                cast, name, online = c, info.friendly_name, True
                try:
                    c.media_controller.update_status()
                except Exception:
                    pass
                snapshot()
                return
        except Exception as e:
            emit({"type": "error", "msg": str(e)})
        emit({"type": "offline"})
        time.sleep(3)


def ticker():
    # position moves on its own while playing; report it once a second
    while True:
        time.sleep(1)
        try:
            ms = cast.media_controller.status if cast else None
            if online and ms and ms.player_state == "PLAYING":
                snapshot()
        except Exception:
            pass


def handle(cmd):
    mc = cast.media_controller
    c = cmd.get("cmd")
    if c == "play":
        mc.play()
    elif c == "pause":
        mc.pause()
    elif c == "stop":
        mc.stop()
    elif c == "seek":
        mc.seek(float(cmd["to"]))
    elif c == "volume":
        cast.set_volume(max(0, min(100, float(cmd["level"]))) / 100)
    elif c == "mute":
        cast.set_volume_muted(bool(cmd["on"]))
    elif c == "subs":
        if cmd.get("on"):
            mc.enable_subtitle(1)
        else:
            mc.disable_subtitle()
    elif c == "refresh":
        mc.update_status()
    snapshot()


def main():
    connect()
    threading.Thread(target=ticker, daemon=True).start()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            handle(json.loads(line))
        except Exception as e:
            emit({"type": "error", "msg": f"{type(e).__name__}: {e}"})


if __name__ == "__main__":
    main()
