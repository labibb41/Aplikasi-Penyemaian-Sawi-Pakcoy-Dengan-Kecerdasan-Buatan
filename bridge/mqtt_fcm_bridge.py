import glob
import json
import os
import ssl
import time
from typing import Any, Dict, Optional, Tuple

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
ANDROID_CHANNEL_ID = "semaiku_actuator_channel"

# ================= KONFIGURASI FIREBASE ADMIN =================
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(BASE_DIR)
SERVICE_ACCOUNT_PATH = os.path.join(BASE_DIR, "service-account.json")


def find_service_account() -> str:
    env_path = os.environ.get("FIREBASE_SERVICE_ACCOUNT", "").strip()
    if env_path and os.path.isfile(env_path):
        return env_path
    if os.path.isfile(SERVICE_ACCOUNT_PATH):
        return SERVICE_ACCOUNT_PATH
    root_matches = sorted(glob.glob(os.path.join(ROOT_DIR, "*firebase-adminsdk*.json")))
    if root_matches:
        return root_matches[0]
    raise FileNotFoundError(
        f"File '{SERVICE_ACCOUNT_PATH}' tidak ditemukan.\n"
        "Unduh dari Firebase Console -> Project settings -> Service accounts -> Generate new private key,\n"
        "lalu simpan sebagai 'bridge/service-account.json'."
    )


def init_firebase() -> firestore.Client:
    sa_path = find_service_account()
    cred = credentials.Certificate(sa_path)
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


def resolve_alert_tag(alert_type: str) -> str:
    if "fan" in alert_type:
        return "fan"
    if "sprayer" in alert_type:
        return "sprayer"
    if "lamp1" in alert_type:
        return "lamp1"
    if "lamp2" in alert_type:
        return "lamp2"
    if "lamp" in alert_type:
        return "lamp"
    if "temp" in alert_type:
        return "temp_alert"
    if "humidity" in alert_type:
        return "humidity_alert"
    if "soil" in alert_type:
        return "soil_alert"
    return alert_type or "general"


def format_alert_notification(payload: Dict[str, Any]) -> Tuple[str, str, str]:
    alert_type = str(payload.get("type") or "").lower()
    temp = payload.get("temperature")
    hum = payload.get("humidity")
    soil = payload.get("soil_moisture")

    sensor_parts = []
    if temp is not None:
        sensor_parts.append(f"Suhu: {temp}°C")
    if hum is not None:
        sensor_parts.append(f"Lembab: {hum}%")
    if soil is not None:
        sensor_parts.append(f"Tanah: {soil}%")
    sensor_info = f" ({', '.join(sensor_parts)})" if sensor_parts else ""

    if payload.get("title") and (payload.get("message") or payload.get("body")):
        return (
            str(payload["title"]),
            str(payload.get("message") or payload.get("body")),
            resolve_alert_tag(alert_type or "general"),
        )

    templates = {
        "fuzzy_fan_on": ("Fuzzy Logic: Kipas Menyala", f"Kipas aktif mendinginkan inkubator.{sensor_info}"),
        "fuzzy_fan_off": ("Fuzzy Logic: Kipas Mati", f"Kipas dimatikan karena suhu sudah normal.{sensor_info}"),
        "sprayer_on": ("Sprayer Menyala", f"Sprayer penyiraman dinyalakan.{sensor_info}"),
        "sprayer_off": ("Sprayer Mati", f"Sprayer penyiraman dimatikan.{sensor_info}"),
        "temp_high": ("Peringatan: Suhu Tinggi", f"Suhu inkubator melebihi batas optimal.{sensor_info}"),
        "temp_low": ("Peringatan: Suhu Rendah", f"Suhu inkubator di bawah batas optimal.{sensor_info}"),
        "humidity_low": ("Peringatan: Kelembaban Rendah", f"Kelembaban udara inkubator di bawah batas optimal.{sensor_info}"),
        "soil_moisture_low": ("Kelembaban Tanah Rendah", f"Tanah kering, aturan fuzzy merekomendasikan penyiraman.{sensor_info}"),
        "soil_sensor_fault": ("Peringatan: Sensor Tanah Bermasalah", f"Sensor tanah tidak terbaca. Sprayer otomatis ditahan.{sensor_info}"),
        "soil_sensor_stuck": ("Peringatan: Pompa Dikunci", f"Batas penyiraman berturut-turut tercapai tanpa kenaikan kelembaban.{sensor_info}"),
        "rtc_synced": ("Sinkronisasi Waktu RTC", "Waktu RTC inkubator berhasil disinkronkan."),
    }

    if alert_type in templates:
        title, default_msg = templates[alert_type]
        raw_msg = payload.get("message") or payload.get("body")
        body = f"{raw_msg}{sensor_info}" if raw_msg else default_msg
        return title, body, resolve_alert_tag(alert_type)

    if payload.get("message") or payload.get("body"):
        return (
            "Peringatan Inkubator",
            str(payload.get("message") or payload.get("body")),
            resolve_alert_tag(alert_type or "general"),
        )

    return (
        f"Info Inkubator ({alert_type.replace('_', ' ')})" if alert_type else "Peringatan Inkubator",
        sensor_info.strip()[1:-1] if sensor_info else "Status inkubator diperbarui.",
        resolve_alert_tag(alert_type or "general"),
    )


class BridgeState:
    def __init__(self, db: firestore.Client) -> None:
        self.db = db
        self.last_relays: Dict[str, Optional[bool]] = {
            "fan": None,
            "sprayer": None,
            "lamp": None,
            "lamp1": None,
            "lamp2": None,
        }
        self.last_online: Optional[str] = None
        self.last_alert_at: Dict[str, float] = {}

    def send_fcm_and_log(
        self, alert_type: str, title: str, body: str, tag: Optional[str] = None
    ) -> None:
        notif_tag = tag or alert_type
        msg = messaging.Message(
            notification=messaging.Notification(title=title, body=body),
            data={"type": alert_type, "title": title, "body": body, "tag": notif_tag},
            topic=INCUBATOR_ID,
            android=messaging.AndroidConfig(
                priority="high",
                collapse_key=notif_tag,
                notification=messaging.AndroidNotification(
                    channel_id=ANDROID_CHANNEL_ID,
                    tag=notif_tag,
                    sound="default",
                ),
            ),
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

    def handle_status_and_relays(self, payload: Dict[str, Any]) -> None:
        online_val = payload.get("online")
        if isinstance(online_val, bool):
            status_text = "online" if online_val else "offline"
            if self.last_online is not None and self.last_online != status_text:
                self.send_fcm_and_log(
                    "device_status",
                    "Status Perangkat",
                    f"Perangkat {INCUBATOR_ID} sekarang {status_text}.",
                    tag="device_status",
                )
            self.last_online = status_text

        relay_map = (
            payload.get("relay") if isinstance(payload.get("relay"), dict) else payload
        )

        has_individual_lamps = (
            parse_bool(relay_map.get("lamp1")) is not None
            or parse_bool(relay_map.get("lamp2")) is not None
        )
        mode_prefix = (
            "Manual"
            if str(payload.get("mode") or "").strip().lower() == "manual"
            else "Fuzzy Logic"
        )

        mapping = {
            "fan": ("Kipas", "kipas"),
            "sprayer": ("Sprayer", "sprayer"),
            "lamp": ("Lampu", "lampu"),
            "lamp1": ("Lampu 1", "lampu 1"),
            "lamp2": ("Lampu 2", "lampu 2"),
        }

        now = time.time()
        for key, (label_cap, label_low) in mapping.items():
            val = parse_bool(relay_map.get(key))
            if val is None:
                continue
            prev = self.last_relays[key]
            self.last_relays[key] = val

            if key == "lamp" and has_individual_lamps:
                continue

            # Skip pesan pertama saat bridge baru nyala agar tidak spam.
            if prev is None or prev == val:
                continue

            recent_alert = now - self.last_alert_at.get(key, 0.0) < 10.0
            if recent_alert:
                continue

            status_txt = "Menyala" if val else "Mati"
            self.send_fcm_and_log(
                alert_type="actuator_change",
                title=f"{mode_prefix}: {label_cap} {status_txt}",
                body=f"Status {label_low} pada {INCUBATOR_ID} berubah menjadi {status_txt.lower()}.",
                tag=key,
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
        if msg.topic in (TOPIC_TELEMETRY, TOPIC_STATUS):
            try:
                data = json.loads(raw)
                if isinstance(data, dict):
                    state.handle_status_and_relays(data)
            except json.JSONDecodeError:
                if msg.topic == TOPIC_STATUS and raw:
                    if state.last_online is not None and state.last_online != raw:
                        state.send_fcm_and_log(
                            "device_status",
                            "Status Perangkat",
                            f"Perangkat {INCUBATOR_ID} sekarang {raw}.",
                            tag="device_status",
                        )
                    state.last_online = raw
        elif msg.topic == TOPIC_ALERT:
            try:
                data = json.loads(raw)
                if not isinstance(data, dict):
                    data = {"message": raw}
            except json.JSONDecodeError:
                data = {"message": raw}
            title, body, tag = format_alert_notification(data)
            now = time.time()
            alert_key = str(data.get("type") or tag or "alert").lower()
            if now - state.last_alert_at.get(alert_key, 0.0) < 120.0:
                return
            state.last_alert_at[alert_key] = now
            state.last_alert_at[tag] = now
            state.send_fcm_and_log("mqtt_alert", title, body, tag=tag)

    client.on_connect = on_connect
    client.on_message = on_message

    print("[BRIDGE] Memulai koneksi ke broker MQTT...")
    client.connect(BROKER_HOST, BROKER_PORT, keepalive=60)
    client.loop_forever()


if __name__ == "__main__":
    main()
