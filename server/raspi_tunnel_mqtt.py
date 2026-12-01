"""
SemaiKu - Raspberry Pi Cloudflare Tunnel + MQTT Publisher
=========================================================
Menjalankan `cloudflared tunnel --url http://localhost:5000` di Raspberry Pi
dan mem-publish URL publiknya (<url>/capture) ke MQTT EMQX Cloud
(topik `semaiku/config/raspi_url`, retain=True, qos=1) agar Server Laptop
tetap bisa mengambil gambar Raspi meskipun beda WiFi/jaringan.

Persyaratan di Raspberry Pi:
  - cloudflared terpasang di /usr/local/bin/cloudflared
  - paho-mqtt terpasang (pip3 install paho-mqtt --break-system-packages atau apt install python3-paho-mqtt)
"""

import os
import re
import signal
import subprocess
import sys
import threading
import time

import paho.mqtt.client as mqtt

MQTT_HOST = "z101725a.ala.asia-southeast1.emqxsl.com"
MQTT_PORT = 8883
MQTT_USER = "Semaiku"
MQTT_PASS = "semaiku123"
MQTT_TOPIC_RASPI_URL = "semaiku/config/raspi_url"

LOCAL_CAMERA_URL = os.environ.get("LOCAL_CAMERA_URL", "http://127.0.0.1:5000")
CLOUDFLARED_BIN = os.environ.get("CLOUDFLARED_BIN", "cloudflared")
_CF_URL_RE = re.compile(r"https://(?!api\.)[a-zA-Z0-9-]+\.trycloudflare\.com")

_stop_event = threading.Event()


def publish_raspi_url(capture_url: str) -> None:
    print(f"📡 [MQTT] Mengirim URL Raspi ke {MQTT_TOPIC_RASPI_URL}: {capture_url}")
    client = mqtt.Client(client_id="semaiku_raspi_tunnel", protocol=mqtt.MQTTv311)
    client.tls_set()
    client.username_pw_set(MQTT_USER, MQTT_PASS)

    connected = threading.Event()
    published = threading.Event()

    def on_connect(_c, _u, _f, rc):
        if rc == 0:
            connected.set()
        else:
            print(f"⚠️  [MQTT] Gagal konek, rc={rc}")

    def on_publish(_c, _u, _mid):
        print(f"✅ [MQTT] URL Raspi tersimpan (retain=True): {capture_url}")
        published.set()

    client.on_connect = on_connect
    client.on_publish = on_publish

    try:
        client.connect(MQTT_HOST, MQTT_PORT, keepalive=30)
        client.loop_start()
        if not connected.wait(timeout=12):
            print("⚠️  [MQTT] Timeout koneksi ke broker.")
            return
        client.publish(MQTT_TOPIC_RASPI_URL, payload=capture_url, qos=1, retain=True)
        published.wait(timeout=10)
        time.sleep(0.5)
    except Exception as exc:
        print(f"⚠️  [MQTT] Error publish: {exc}")
    finally:
        client.loop_stop()
        client.disconnect()


def run_tunnel_loop() -> None:
    while not _stop_event.is_set():
        cmd = [CLOUDFLARED_BIN, "tunnel", "--no-autoupdate", "--url", LOCAL_CAMERA_URL]
        print(f"🌐 [Tunnel] Menjalankan: {' '.join(cmd)}")
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        sent_url = False
        try:
            assert proc.stdout is not None
            for line in proc.stdout:
                if _stop_event.is_set():
                    break
                line_s = line.strip()
                if not line_s:
                    continue
                if not sent_url:
                    m = _CF_URL_RE.search(line_s)
                    if m:
                        sent_url = True
                        capture_url = f"{m.group(0)}/capture"
                        threading.Thread(
                            target=publish_raspi_url, args=(capture_url,), daemon=True
                        ).start()
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()

        if not _stop_event.is_set():
            print("⚠️  [Tunnel] cloudflared berhenti, mengulang dalam 5 detik...")
            _stop_event.wait(5)


def main() -> None:
    def _handle_sig(_s, _f):
        print("\n[!] Menghentikan Raspi Tunnel Publisher...")
        _stop_event.set()

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)
    run_tunnel_loop()


if __name__ == "__main__":
    main()
