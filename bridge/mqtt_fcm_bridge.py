import json
import os
import ssl
import time
from typing import Any, Dict, Optional

import firebase_admin
from firebase_admin import credentials, firestore, messaging
import paho.mqtt.client as mqtt

# ================= KONFIGURASI BROKER MQTT (SESUAI MqttService) =================
BROKER_HOST = "z101725a.ala.asia-southeast1.emqxsl.com"
BROKER_PORT = 8883
BROKER_USER = "Semaiku"
BROKER_PASS = "semaiku123"

INCUBATOR_ID = "inkubator_1"
TOPIC_PREFIX = f"buncop/incubator/{INCUBATOR_ID}"
TOPIC_TELEMETRY = f"{TOPIC_PREFIX}/telemetry"
TOPIC_ALERT = f"{TOPIC_PREFIX}/alert"
TOPIC_STATUS = f"{TOPIC_PREFIX}/status"

# ================= KONFIGURASI FIREBASE ADMIN =================
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SERVICE_ACCOUNT_PATH = os.path.join(BASE_DIR, "service-account.json")


def init_firebase() -> firestore.Client:
    if not os.path.exists(SERVICE_ACCOUNT_PATH):
        raise FileNotFoundError(
            f"File '{SERVICE_ACCOUNT_PATH}' tidak ditemukan.\n"
            "Unduh dari Firebase Console -> Project settings -> Service accounts -> Generate new private key,\n"
            "lalu simpan sebagai 'bridge/service-account.json'."
        )
    cred = credentials.Certificate(SERVICE_ACCOUNT_PATH)
    firebase_admin.initialize_app(cred)
    return firestore.client()


def parse_bool(val: Any) -> Optional[bool]:
    if val is None:
        return None
    if isinstance(val, bool):
        return val
    if isinstance(val, (int, float)):
        return val != 0
    s = str(val).strip().lower()
    if s in ("true", "1", "on"):
        return True
    if s in ("false", "0", "off"):
        return False
    return None


class BridgeState:
    def __init__(self, db: firestore.Client) -> None:
        self.db = db
        self.last_relays: Dict[str, Optional[bool]] = {
            "fan": None,
            "sprayer": None,
            "lamp1": None,
            "lamp2": None,
        }
        self.last_online: Optional[str] = None

    def send_fcm_and_log(self, alert_type: str, title: str, body: str) -> None:
        msg = messaging.Message(
            notification=messaging.Notification(title=title, body=body),
            data={"type": alert_type, "title": title, "body": body},
            topic=INCUBATOR_ID,
            android=messaging.AndroidConfig(priority="high"),
        )
        try:
            response = messaging.send(msg)
            print(f"[FCM SENT] {title} | {body} (id={response})")
        except Exception as exc:
            print(f"[FCM ERROR] {exc}")

        try:
            self.db.collection("incubators").document(INCUBATOR_ID).collection(
                "alerts"
            ).add(
                {
                    "type": alert_type,
                    "title": title,
                    "body": body,
                    "isRead": False,
                    "createdAt": firestore.SERVER_TIMESTAMP,
                }
            )
        except Exception as exc:
            print(f"[FIRESTORE ALERT ERROR] {exc}")

    def handle_telemetry(self, payload: Dict[str, Any]) -> None:
        relay_map = payload.get("relay") if isinstance(payload.get("relay"), dict) else payload

        mapping = {
            "fan": ("Kipas", "kipas"),
            "sprayer": ("Sprayer", "sprayer"),
            "lamp1": ("Lampu 1", "lampu 1"),
            "lamp2": ("Lampu 2", "lampu 2"),
        }

        for key, (label_cap, label_low) in mapping.items():
            val = parse_bool(relay_map.get(key))
            if val is None:
                continue
            prev = self.last_relays[key]
            self.last_relays[key] = val

            # Skip pesan pertama saat bridge baru nyala agar tidak spam.
            if prev is None or prev == val:
                continue

            status_txt = "Menyala" if val else "Mati"
            self.send_fcm_and_log(
                alert_type="actuator_change",
                title=f"{label_cap} {status_txt}",
                body=f"Status {label_low} pada {INCUBATOR_ID} berubah menjadi {status_txt.lower()}.",
            )


def main() -> None:
    db = init_firebase()
    state = BridgeState(db)

    client = mqtt.Client(
        mqtt.CallbackAPIVersion.VERSION2,
        client_id=f"semaiku_bridge_{int(time.time())}",
    )
    client.username_pw_set(BROKER_USER, BROKER_PASS)
    client.tls_set(cert_reqs=ssl.CERT_REQUIRED)

    def on_connect(c: mqtt.Client, _userdata: Any, _flags: Any, rc: Any, _props: Any = None) -> None:
        print(f"[MQTT] Terhubung ke {BROKER_HOST}:{BROKER_PORT} (rc={rc})")
        c.subscribe([(TOPIC_TELEMETRY, 1), (TOPIC_ALERT, 1), (TOPIC_STATUS, 1)])

    def on_message(_c: mqtt.Client, _userdata: Any, msg: mqtt.MQTTMessage) -> None:
        raw = msg.payload.decode("utf-8", errors="replace").strip()
        if msg.topic == TOPIC_TELEMETRY:
            try:
                data = json.loads(raw)
                if isinstance(data, dict):
                    state.handle_telemetry(data)
            except json.JSONDecodeError:
                pass
        elif msg.topic == TOPIC_ALERT:
            try:
                data = json.loads(raw)
                title = str(data.get("title") or "Peringatan Inkubator")
                body = str(data.get("message") or data.get("body") or raw)
            except json.JSONDecodeError:
                title = "Peringatan Inkubator"
                body = raw
            state.send_fcm_and_log("mqtt_alert", title, body)
        elif msg.topic == TOPIC_STATUS:
            if state.last_online is not None and state.last_online != raw:
                state.send_fcm_and_log(
                    "device_status",
                    "Status Perangkat",
                    f"Perangkat {INCUBATOR_ID} sekarang {raw}.",
                )
            state.last_online = raw

    client.on_connect = on_connect
    client.on_message = on_message

    print("[BRIDGE] Memulai koneksi ke broker MQTT...")
    client.connect(BROKER_HOST, BROKER_PORT, keepalive=60)
    client.loop_forever()


if __name__ == "__main__":
    main()
