import os
import base64
from datetime import datetime
import time
import warnings
warnings.filterwarnings("ignore")
os.environ['TF_CPP_MIN_LOG_LEVEL'] = '3'

import cv2
import numpy as np
import socket
import threading
import urllib.error
import urllib.parse
import urllib.request
from PIL import Image
from fastapi import FastAPI, File, UploadFile, HTTPException, Response
from fastapi.middleware.cors import CORSMiddleware
from starlette.concurrency import run_in_threadpool
import tensorflow as tf
from ultralytics import YOLO

try:
    import firebase_admin
    from firebase_admin import credentials, firestore
except ImportError:
    firebase_admin = None
    credentials = None
    firestore = None

try:
    import paho.mqtt.client as mqtt
except ImportError:
    mqtt = None

# ─────────────────────────────────────────────────────────────
#  UDP AUTO-DISCOVERY BEACON (DETEKSI OTOMATIS OLEH HP)
# ─────────────────────────────────────────────────────────────
def start_discovery_beacon(http_port: int = 8000, udp_port: int = 8888):
    """Mendengarkan broadcast dari HP dan menjawab dengan alamat/port server."""
    def listener():
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(('', udp_port))
            print(f"📡 UDP Auto-Discovery aktif di port {udp_port} (HP akan otomatis menemukan laptop)")
            while True:
                try:
                    data, addr = sock.recvfrom(1024)
                    msg = data.decode('utf-8', errors='ignore').strip()
                    if 'SEMAIKU_DISCOVER' in msg:
                        reply = f"SEMAIKU_OFFER:{http_port}".encode('utf-8')
                        sock.sendto(reply, addr)
                except Exception:
                    pass
        except Exception as e:
            print(f"⚠️ Warning UDP Discovery: {e}")

    t = threading.Thread(target=listener, daemon=True)
    t.start()

start_discovery_beacon(http_port=8000, udp_port=8888)

# ─────────────────────────────────────────────────────────────
#  INISIALISASI & KONFIGURASI PATH MODEL
# ─────────────────────────────────────────────────────────────
BASE_DIR = os.path.dirname(os.path.abspath(__file__))

YOLO_WEIGHTS = os.path.join(BASE_DIR, "exp_pakcoy_yolo26_seg_v4", "weights", "best.pt")

YOLO_SAMPING_CANDIDATES = [
    os.path.join(BASE_DIR, "best_samping_v2.pt"),
    os.path.join(BASE_DIR, "exp_pakcoy_samping_yolo26_seg_v2", "weights", "best.pt"),
    os.path.join(BASE_DIR, "exp_pakcoy_samping_yolo26_seg_v1", "weights", "best.pt"),
]
YOLO_SAMPING_WEIGHTS = next(
    (p for p in YOLO_SAMPING_CANDIDATES if os.path.exists(p)),
    YOLO_SAMPING_CANDIDATES[0],
)

MOBILENET_CANDIDATES = [
    os.path.join(BASE_DIR, "mobilenetv2_pakcoy_opt (1).h5"),
    os.path.join(BASE_DIR, "mobilenetv2_pakcoy_opt.h5"),
    os.path.join(BASE_DIR, "mobilenetv2_pakcoy_murni.h5"),
    os.path.join(BASE_DIR, "mobilenetv2_pakcoy_augmented.h5"),
]

MOB_WEIGHTS = None
for cand in MOBILENET_CANDIDATES:
    if os.path.exists(cand):
        MOB_WEIGHTS = cand
        break

print("⏳ Memuat model YOLO Pandangan Atas...")
yolo_model = YOLO(YOLO_WEIGHTS)
print("✅ YOLO Atas Model Loaded!")

yolo_samping_model = None
if os.path.exists(YOLO_SAMPING_WEIGHTS):
    print(f"⏳ Memuat model YOLO Pandangan Samping ({os.path.basename(YOLO_SAMPING_WEIGHTS)})...")
    yolo_samping_model = YOLO(YOLO_SAMPING_WEIGHTS)
    print(f"✅ YOLO Samping Model Loaded: {os.path.basename(YOLO_SAMPING_WEIGHTS)}!")
else:
    print(f"⚠️ Model Samping tidak ditemukan di: {YOLO_SAMPING_WEIGHTS}")

class CustomDense(tf.keras.layers.Dense):
    def __init__(self, *args, quantization_config=None, **kwargs):
        super().__init__(*args, **kwargs)

print(f"⏳ Memuat MobileNetV2: {os.path.basename(MOB_WEIGHTS)}...")
mob_model = tf.keras.models.load_model(MOB_WEIGHTS, custom_objects={'Dense': CustomDense}, compile=False)
print("✅ MobileNetV2 Model Loaded!")

# Konfigurasi
IMG_SIZE = (224, 224)
CLASS_NAMES = ["etiolasi_berat", "etiolasi_ringan", "normal"]

THRESH_NORMAL = 0.30
THRESH_ETIOLASI_RINGAN = 0.70
THRESH_ETIOLASI_BERAT = 0.65

CLASS_COLORS_RGB = {
    "normal": (46, 204, 113),       # Hijau segar
    "etiolasi_ringan": (243, 156, 18),# Oranye
    "etiolasi_berat": (231, 76, 60),  # Merah
}

CLASS_DISPLAY = {
    "normal": "Normal",
    "etiolasi_ringan": "Et. Ringan",
    "etiolasi_berat": "Et. Berat",
}

# ─────────────────────────────────────────────────────────────
#  FASTAPI APPLICATION
# ─────────────────────────────────────────────────────────────
app = FastAPI(
    title="SemaiKu AI Vision Service",
    description="Layanan Deteksi & Monitoring Etiolasi Bibit Pakcoy",
    version="1.0.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

def preprocess_crop(crop_bgr: np.ndarray) -> np.ndarray:
    crop_rgb = cv2.cvtColor(crop_bgr, cv2.COLOR_BGR2RGB)
    crop_pil = Image.fromarray(crop_rgb).resize(IMG_SIZE)
    arr = np.array(crop_pil, dtype=np.float32) / 255.0
    return np.expand_dims(arr, axis=0)

def classify_crop_physiological(crop_bgr: np.ndarray,
                                 p_berat: float, p_ringan: float, p_normal: float,
                                 bbox: tuple = None, kotak_box: tuple = None) -> tuple[str, float]:
    """
    Klasifikasi Fisiologis Tanaman Pakcoy:
    - Hijau dominan (>=35%) + tidak rebah/menjulang -> NORMAL (override model bias)
    - Batang rebah menyamping -> ETIOLASI BERAT
    - Menjulang tinggi -> ETIOLASI (ringan/berat)
    - Batang pucat/putih tanpa klorofil -> ETIOLASI
    - Hijau cukup + model p_normal >= 0.20 -> NORMAL
    """
    # 1. Analisis Warna (Batang Hijau vs Putih Pucat Kutilang)
    green_ratio = 0.0
    has_green = False
    is_pale = False
    if crop_bgr is not None and crop_bgr.size > 0:
        hsv_c = cv2.cvtColor(crop_bgr, cv2.COLOR_BGR2HSV)
        green_mask = cv2.inRange(hsv_c, (25, 45, 45), (85, 255, 255))
        green_ratio = float(np.mean(green_mask > 0))
        has_green = green_ratio >= 0.10
        is_pale = float(np.mean(cv2.inRange(hsv_c, (0, 0, 165), (180, 45, 255)) > 0)) >= 0.08

    # 2. Analisis Ukuran & Proporsi (Menjulang / Merebah)
    # Catatan: Pada bibit sehat umur 9-14 HSS, kanopi daun sejati wajar melebar
    # melebihi sekat lubang tray (1,05x), sehingga overflow tray hanya dianggap
    # rebah/menjulang apabila rasio bentuk memanjang ekstrem atau klorosis/pucat.
    is_menjulang = False
    is_merebah = False
    if bbox is not None:
        bw = max(1, bbox[2] - bbox[0])
        bh = max(1, bbox[3] - bbox[1])
        aspect = max(bw, bh) / max(1, min(bw, bh))
        healthy_rosette = (green_ratio >= 0.25) and (not is_pale) and (aspect < 1.85)

        if kotak_box is not None and not healthy_rosette:
            kw = max(1, kotak_box[2] - kotak_box[0])
            kh = max(1, kotak_box[3] - kotak_box[1])
            if bw >= 1.05 * kw:
                is_merebah = True
            elif bh >= 1.05 * kh:
                is_menjulang = True

        if aspect >= 1.85 and bh >= 50:
            is_menjulang = True
        elif aspect >= 1.85 and bw >= 45:
            is_merebah = True

    # 3. KEPUTUSAN KELAS FISIOLOGIS
    # A. HIJAU DOMINAN (>= 28%) + TIDAK REBAH/MENJULANG -> NORMAL
    if green_ratio >= 0.28 and not is_merebah and not is_menjulang:
        return "normal", max(p_normal, 0.80)

    # B. JIKA SUDAH MEREBAH -> ETIOLASI BERAT
    elif is_merebah:
        return "etiolasi_berat", max(p_berat, 0.75)

    # C. JIKA MENJULANG TINGGI -> ETIOLASI RINGAN / BERAT
    elif is_menjulang:
        if p_berat >= 0.50:
            return "etiolasi_berat", p_berat
        else:
            return "etiolasi_ringan", max(p_ringan, 0.70)

    # D. JIKA BATANG PUTIH PUCAT -> ETIOLASI
    elif is_pale and green_ratio < 0.30:
        lbl = "etiolasi_berat" if p_berat >= p_ringan else "etiolasi_ringan"
        return lbl, max(p_berat, p_ringan)

    # E. HIJAU CUKUP + MODEL SETUJU NORMAL -> NORMAL
    elif has_green and p_normal >= 0.20:
        return "normal", max(p_normal, 0.75)

    # F. MODEL SANGAT YAKIN ETIOLASI DAN TIDAK TERLALU HIJAU -> ETIOLASI
    elif p_berat >= 0.80 and green_ratio < 0.40:
        return "etiolasi_berat", p_berat
    elif p_ringan >= 0.80 and green_ratio < 0.40:
        return "etiolasi_ringan", p_ringan

    # G. DEFAULT ARGMAX
    else:
        max_idx = int(np.argmax([p_berat, p_ringan, p_normal]))
        return CLASS_NAMES[max_idx], float([p_berat, p_ringan, p_normal][max_idx])

def predict_single_crop(crop_bgr: np.ndarray, bbox: tuple = None, kotak_box: tuple = None) -> tuple[str, float]:
    """Prediksi satu potongan bibit dengan MobileNetV2 + Fisiologi Tanaman."""
    x = preprocess_crop(crop_bgr)
    preds = mob_model.predict(x, verbose=0)[0]
    p_berat, p_ringan, p_normal = float(preds[0]), float(preds[1]), float(preds[2])
    return classify_crop_physiological(crop_bgr, p_berat, p_ringan, p_normal, bbox=bbox, kotak_box=kotak_box)

def select_best_leaf_boxes(orig_bgr, bibit_boxes):
    """Filter kanopi daun agar tidak tumpang tindih."""
    if not bibit_boxes:
        return []
    scored_boxes = []
    for b in bibit_boxes:
        x1, y1, x2, y2, yconf, ycls = b
        crop = orig_bgr[y1:y2, x1:x2]
        if crop.size == 0:
            continue
        hsv = cv2.cvtColor(crop, cv2.COLOR_BGR2HSV)
        mask = cv2.inRange(hsv, (25, 35, 35), (85, 255, 255))
        green_ratio = np.mean(mask > 0)
        w_b = max(1, x2 - x1)
        h_b = max(1, y2 - y1)
        aspect = min(w_b, h_b) / max(w_b, h_b)
        score = green_ratio * 1.5 + aspect * 0.5
        scored_boxes.append((b, score))

    scored_boxes.sort(key=lambda x: x[1], reverse=True)
    kept = []
    for box_a, _ in scored_boxes:
        ax1, ay1, ax2, ay2, _, _ = box_a
        area_a = (ax2 - ax1) * (ay2 - ay1)
        overlap = False
        for box_b in kept:
            bx1, by1, bx2, by2, _, _ = box_b
            area_b = (bx2 - bx1) * (by2 - by1)
            ix1, iy1 = max(ax1, bx1), max(ay1, by1)
            ix2, iy2 = min(ax2, bx2), min(ay2, by2)
            iw, ih = max(0, ix2 - ix1), max(0, iy2 - iy1)
            inter = iw * ih
            iou = inter / float(area_a + area_b - inter + 1e-6)
            if iou > 0.30:
                overlap = True
                break
        if not overlap:
            kept.append(box_a)
    return kept

@app.get("/")
@app.get("/api/health")
def health_check():
    return {
        "status": "online",
        "app": "SemaiKu AI Server",
        "model_yolo_top": "exp_pakcoy_yolo26_seg_v4",
        "model_yolo_side": os.path.basename(YOLO_SAMPING_WEIGHTS) if yolo_samping_model else None,
        "model_mobilenet": os.path.basename(MOB_WEIGHTS) if MOB_WEIGHTS else None,
        "mode": "flexible_framing (Full Tray, Partial, or Close-Up)",
        "supports": ["top_view", "side_view"]
    }

def _decode_and_resize(contents: bytes, max_dim: int = 1280) -> np.ndarray:
    """Decode bytes gambar dan perkecil jika resolusi terlalu besar agar inferensi cepat & ringan."""
    nparr = np.frombuffer(contents, np.uint8)
    img_bgr = cv2.imdecode(nparr, cv2.IMREAD_COLOR)
    if img_bgr is None:
        raise HTTPException(status_code=400, detail="Format gambar tidak valid")
    h, w = img_bgr.shape[:2]
    longest = max(h, w)
    if longest > max_dim:
        scale = max_dim / float(longest)
        img_bgr = cv2.resize(img_bgr, (int(w * scale), int(h * scale)), interpolation=cv2.INTER_AREA)
    return img_bgr


def _run_top_inference(contents: bytes) -> dict:
    img_bgr = _decode_and_resize(contents)
    h, w = img_bgr.shape[:2]

    # ── 1. INFERENSI YOLO ──
    yolo_results = yolo_model(img_bgr, conf=0.40, iou=0.45, verbose=False)[0]
    boxes = yolo_results.boxes

    detections = []
    if boxes is not None and len(boxes) > 0:
        for box in boxes:
            x1, y1, x2, y2 = map(int, box.xyxy[0].tolist())
            x1, y1 = max(0, x1), max(0, y1)
            x2, y2 = min(w, x2), min(h, y2)
            yconf = float(box.conf[0])
            ycls = int(box.cls[0]) if box.cls is not None else 0
            detections.append((x1, y1, x2, y2, yconf, ycls))

    bibit_dets = [d for d in detections if d[5] == 0]
    kotak_dets = [d for d in detections if d[5] == 1]

    # Jika terdeteksi tray (>= 2 kotak) tapi label bibit terpisah belum terbaca, gunakan deteksi kotak
    if len(kotak_dets) >= 2 and not bibit_dets:
        bibit_dets = kotak_dets

    # Saring box bibit kanopi daun (hilangkan duplikasi tumpang tindih)
    if bibit_dets:
        bibit_dets = select_best_leaf_boxes(img_bgr, bibit_dets)

    # ── 2. ANALISIS KOTAK TRAY & BIJI TERDETEKSI ──
    vis_bgr = img_bgr.copy()
    COLOR_KOTAK_ISI   = (255, 180, 0)    # Cyan / Biru Muda untuk slot terisi (sesuai referensi)
    COLOR_KOTAK_EMPTY = (120, 120, 120)  # Abu-abu untuk slot kosong
    COLOR_EMPTY_TXT   = (180, 180, 180)  # Abu-abu terang untuk teks EMPTY

    is_tray = len(kotak_dets) >= 2
    valid_bibit = []
    is_fallback_closeup = False

    if is_tray:
        # Urutkan slot kisi tray dari atas ke bawah, kiri ke kanan
        kotak_dets = sorted(kotak_dets, key=lambda b: (b[1] // 40, b[0]))
        tray_slots = []
        used_bibit = set()

        for s_idx, k_box in enumerate(kotak_dets):
            kx1, ky1, kx2, ky2 = k_box[:4]
            found_bibit = None

            for b_idx, b_box in enumerate(bibit_dets):
                if b_idx in used_bibit:
                    continue
                bx1, by1, bx2, by2 = b_box[:4]
                bcx, bcy = (bx1 + bx2) / 2, (by1 + by2) / 2

                if kx1 <= bcx <= kx2 and ky1 <= bcy <= ky2:
                    found_bibit = b_box
                    used_bibit.add(b_idx)
                    break

            slot_info = {
                "slot_idx": s_idx + 1,
                "kotak_box": (kx1, ky1, kx2, ky2),
                "has_bibit": found_bibit is not None,
                "bibit_box": found_bibit
            }
            tray_slots.append(slot_info)

            if found_bibit is not None:
                valid_bibit.append(found_bibit)
                # Gambar kotak kisi tray terisi (Cyan)
                cv2.rectangle(vis_bgr, (kx1, ky1), (kx2, ky2), COLOR_KOTAK_ISI, 1)
                cv2.putText(vis_bgr, f"#{s_idx + 1}", (kx1 + 2, ky1 + 10),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.28, COLOR_KOTAK_ISI, 1, cv2.LINE_AA)
            else:
                # Gambar kotak kisi tray kosong (Abu-abu + Label EMPTY)
                cv2.rectangle(vis_bgr, (kx1, ky1), (kx2, ky2), COLOR_KOTAK_EMPTY, 1)
                cv2.putText(vis_bgr, f"#{s_idx + 1}", (kx1 + 2, ky1 + 10),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.28, COLOR_KOTAK_EMPTY, 1, cv2.LINE_AA)
                cx, cy = (kx1 + kx2) // 2, (ky1 + ky2) // 2
                cv2.putText(vis_bgr, "EMPTY", (cx - 16, cy + 4),
                            cv2.FONT_HERSHEY_SIMPLEX, 0.30, COLOR_EMPTY_TXT, 1, cv2.LINE_AA)

        # Tambahkan juga bibit di luar slot kisi tray jika ada
        for b_idx, b_box in enumerate(bibit_dets):
            if b_idx not in used_bibit:
                valid_bibit.append(b_box)

        total_kotak = len(kotak_dets)
        biji_terdeteksi = len(valid_bibit)
        kotak_kosong = max(0, total_kotak - len(used_bibit))
        daya_kecambah = round((len(used_bibit) / total_kotak * 100), 1) if total_kotak > 0 else 100.0
    else:
        # Fallback fleksibel jika memotret 1 bibit dekat (close-up) atau tanpa kisi tray
        if not bibit_dets:
            is_fallback_closeup = True
            margin_x = int(w * 0.08)
            margin_y = int(h * 0.08)
            bibit_dets = [(margin_x, margin_y, w - margin_x, h - margin_y, 0.95, 0)]

        valid_bibit = bibit_dets
        total_kotak = len(valid_bibit)
        biji_terdeteksi = len(valid_bibit)
        kotak_kosong = 0
        daya_kecambah = 100.0

    # ── 3. KLASIFIKASI DENGAN MOBILENETV2 (BATCH INFERENCE CEPAT) ──
    results = []
    counts = {"normal": 0, "etiolasi_ringan": 0, "etiolasi_berat": 0}

    batch_inputs = []
    crops_bgr = []
    clean_valid_bibit = []

    for b in valid_bibit:
        x1, y1, x2, y2, yconf, _ = b
        crop = img_bgr[y1:y2, x1:x2]
        if crop.size == 0 or crop.shape[0] < 4 or crop.shape[1] < 4:
            continue
        crop_rgb = cv2.cvtColor(crop, cv2.COLOR_BGR2RGB)
        crop_pil = Image.fromarray(crop_rgb).resize(IMG_SIZE)
        arr = np.array(crop_pil, dtype=np.float32) / 255.0
        batch_inputs.append(arr)
        clean_valid_bibit.append(b)
        crops_bgr.append(crop)

    if batch_inputs:
        X_tensor = tf.convert_to_tensor(np.stack(batch_inputs, axis=0), dtype=tf.float32)
        all_preds = mob_model(X_tensor, training=False).numpy()

        for i, (b, crop, preds) in enumerate(zip(clean_valid_bibit, crops_bgr, all_preds), 1):
            x1, y1, x2, y2, yconf, _ = b
            p_berat, p_ringan, p_normal = float(preds[0]), float(preds[1]), float(preds[2])

            # Cari kotak slot tray tempat bibit ini berada (jika ada)
            matched_kotak = None
            for k_box in kotak_dets:
                kx1, ky1, kx2, ky2 = k_box[:4]
                bcx, bcy = (x1 + x2) / 2, (y1 + y2) / 2
                if kx1 <= bcx <= kx2 and ky1 <= bcy <= ky2:
                    matched_kotak = (kx1, ky1, kx2, ky2)
                    break

            label, conf = classify_crop_physiological(
                crop, p_berat, p_ringan, p_normal,
                bbox=(x1, y1, x2, y2), kotak_box=matched_kotak
            )

            counts[label] += 1
            disp_label = CLASS_DISPLAY.get(label, label)
            color_rgb = CLASS_COLORS_RGB.get(label, (46, 204, 113))
            color_bgr = (color_rgb[2], color_rgb[1], color_rgb[0])

            # Gambar bounding box bibit
            cv2.rectangle(vis_bgr, (x1, y1), (x2, y2), color_bgr, 2)

            # Badge teks label di atas kotak
            txt = f"{disp_label} {conf:.0%}"
            (tw, th), _ = cv2.getTextSize(txt, cv2.FONT_HERSHEY_SIMPLEX, 0.45, 1)
            badge_top = max(0, y1 - th - 6)
            cv2.rectangle(vis_bgr, (x1, badge_top), (x1 + tw + 6, y1), color_bgr, -1)
            text_color = (0, 0, 0) if label == "etiolasi_ringan" else (255, 255, 255)
            cv2.putText(vis_bgr, txt, (x1 + 3, y1 - 4),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.45, text_color, 1, cv2.LINE_AA)

            results.append({
                "id": i,
                "label": label,
                "display_label": disp_label,
                "confidence": round(conf, 4),
                "bbox": [x1, y1, x2, y2]
            })

    total = len(results)
    normal_cnt = counts["normal"]
    ringan_cnt = counts["etiolasi_ringan"]
    berat_cnt = counts["etiolasi_berat"]

    pct_normal = round((normal_cnt / total * 100), 1) if total > 0 else 0.0

    # Ringkasan status keseluruhan & Rekomendasi Pintar SemaiKu
    if berat_cnt > 0:
        status_overall = "Etiolasi Berat Terdeteksi"
        rekomendasi = f"Ditemukan {berat_cnt} bibit kutilang (etiolasi berat) dari {biji_terdeteksi} bibit tumbuh. Segera aktifkan Booster Lampu (Lampu 2) dan dekatkan jarak pencahayaan ke bibit."
    elif ringan_cnt > 0:
        status_overall = "Etiolasi Ringan Terdeteksi"
        rekomendasi = f"Ditemukan {ringan_cnt} bibit mulai kekurangan cahaya. Disarankan menambah durasi masa terang Grow Light sebanyak 1-2 jam."
    else:
        status_overall = "Kondisi Sangat Baik (Normal)"
        rekomendasi = f"Semua {biji_terdeteksi} bibit tumbuh optimal dan sehat ({pct_normal}% normal). Pertahankan siklus terang/gelap serta suhu inkubator saat ini."

    # Encode gambar hasil ke Base64 JPEG
    _, enc_jpg = cv2.imencode(".jpg", vis_bgr, [cv2.IMWRITE_JPEG_QUALITY, 85])
    annotated_b64 = "data:image/jpeg;base64," + base64.b64encode(enc_jpg.tobytes()).decode("ascii")

    return {
        "success": True,
        "framing_type": "Close-Up / Parsial" if is_fallback_closeup or (not is_tray and total <= 3) else "Multi-Bibit / Tray",
        "total_kotak": total_kotak,
        "biji_terdeteksi": biji_terdeteksi,
        "kotak_kosong": kotak_kosong,
        "daya_kecambah": daya_kecambah,
        "total_tanaman": biji_terdeteksi,
        "normal": normal_cnt,
        "etiolasi_ringan": ringan_cnt,
        "etiolasi_berat": berat_cnt,
        "persentase_normal": pct_normal,
        "status_keseluruhan": status_overall,
        "rekomendasi": rekomendasi,
        "annotated_image": annotated_b64,
        "detail_tanaman": results
    }


@app.post("/api/predict/top")
async def predict_top_view(file: UploadFile = File(...)):
    """
    Endpoint fleksibel untuk mendeteksi etiolasi bibit pakcoy dari Sisi Atas.
    Bisa memproses:
      - 1 Tray Penuh
      - Sebagian Tray (Cluster 2-10 bibit)
      - Close-Up 1 bibit tunggal
    """
    try:
        contents = await file.read()
        return await run_in_threadpool(_run_top_inference, contents)
    except HTTPException:
        raise
    except Exception as e:
        import traceback
        traceback.print_exc()
        raise HTTPException(status_code=500, detail=str(e))


def _run_side_inference(contents: bytes, tray_width_cm: float) -> dict:
    img_bgr = _decode_and_resize(contents)
    h_img, w_img = img_bgr.shape[:2]

    # Inferensi YOLO Samping
    results_yolo = yolo_samping_model(img_bgr, conf=0.30, imgsz=640, verbose=False)[0]
    boxes = results_yolo.boxes
    masks = results_yolo.masks

    tanaman_list = []
    tray_box = None

    if boxes is not None and len(boxes) > 0:
        for i, box in enumerate(boxes):
            cls_id = int(box.cls[0])
            cls_name = yolo_samping_model.names.get(cls_id, "")
            conf = float(box.conf[0])
            xyxy = box.xyxy[0].cpu().numpy()
            mask_poly = masks.xy[i] if masks is not None else None

            if "tray" in cls_name.lower():
                if tray_box is None or (xyxy[2] - xyxy[0]) > (tray_box[2] - tray_box[0]):
                    tray_box = xyxy
            elif "batang" in cls_name.lower():
                tanaman_list.append({
                    "box": xyxy,
                    "conf": conf,
                    "poly": mask_poly
                })

    if tray_box is not None:
        tx1, ty1, tx2, ty2 = tray_box
        tray_w_px = max(1.0, tx2 - tx1)
        scale_cm_per_px = tray_width_cm / tray_w_px
        baseline_y = ty1
    else:
        scale_cm_per_px = 0.05
        baseline_y = max([t["box"][3] for t in tanaman_list]) if tanaman_list else h_img - 20

    vis_bgr = img_bgr.copy()

    # Garis acuan tray bawah (disembunyikan agar tampilan hasil analisa lebih bersih dan fokus pada tanaman)
    # AI tetap menggunakan tray_box di latar belakang untuk kalibrasi tinggi cm yang akurat.
    show_tray_line = False
    if show_tray_line and tray_box is not None:
        by = int(baseline_y)
        x_start = int(tray_box[0])
        x_end = int(tray_box[2])
        # Garis horizontal batas tray (Merah)
        cv2.line(vis_bgr, (x_start, by), (x_end, by), (0, 0, 255), 2, cv2.LINE_AA)
        # Label teks di bawah garis agar tidak menabrak kotak tanaman
        cv2.putText(vis_bgr, "--- BATAS TRAY (0 cm) ---", (x_start + 6, min(h_img - 6, by + 16)),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.42, (0, 0, 255), 1, cv2.LINE_AA)

    tanaman_list = sorted(tanaman_list, key=lambda t: t["box"][0])
    results_detail = []
    counts = {"normal": 0, "etiolasi_ringan": 0, "etiolasi_berat": 0}
    all_heights = []
    placed_badges = []

    for idx, t in enumerate(tanaman_list, 1):
        x1, y1, x2, y2 = map(int, t["box"])
        poly = t["poly"]

        pucuk_y = int(np.min(poly[:, 1])) if poly is not None and len(poly) > 0 else y1
        pangkal_y = int(baseline_y) if baseline_y > pucuk_y else y2

        tinggi_px = max(1, pangkal_y - pucuk_y)
        tinggi_cm = round(float(tinggi_px * scale_cm_per_px), 2)
        all_heights.append(tinggi_cm)

        # Analisis Warna Batang (40% bawah)
        stem_y_start = int(pucuk_y + 0.60 * tinggi_px)
        stem_y_end = min(h_img, pangkal_y)
        stem_crop = img_bgr[stem_y_start:stem_y_end, max(0, x1):min(w_img, x2)]

        is_pale = False
        color_desc = "Hijau"
        if stem_crop.size > 0:
            hsv = cv2.cvtColor(stem_crop, cv2.COLOR_BGR2HSV)
            pale_mask = cv2.inRange(hsv, (0, 0, 150), (180, 55, 255))
            green_mask = cv2.inRange(hsv, (25, 40, 40), (85, 255, 255))
            pale_ratio = float(np.mean(pale_mask > 0))
            green_ratio = float(np.mean(green_mask > 0))

            if pale_ratio >= 0.25 and green_ratio < 0.20:
                is_pale = True
                color_desc = f"Pucat ({pale_ratio:.0%})"
            else:
                color_desc = f"Hijau ({green_ratio:.0%})"

        if tinggi_cm <= 10.0:
            status = "Normal"
            color_bgr = (0, 220, 0)
            counts["normal"] += 1
        elif is_pale:
            status = "Etiolasi Berat"
            color_bgr = (0, 0, 230)
            counts["etiolasi_berat"] += 1
        else:
            status = "Etiolasi Ringan"
            color_bgr = (0, 165, 255)
            counts["etiolasi_ringan"] += 1

        # Gambar Kotak Bounding Box
        cv2.rectangle(vis_bgr, (x1, y1), (x2, y2), color_bgr, 2)

        # Garis ukur tinggi
        cx = int((x1 + x2) / 2)
        cv2.line(vis_bgr, (cx, pangkal_y), (cx, pucuk_y), (255, 255, 255), 1, cv2.LINE_AA)
        cv2.circle(vis_bgr, (cx, pucuk_y), 3, (0, 255, 255), -1)

        # Anti-collision Staggered Badge (Penyusunan label bertingkat agar tidak bertumpuk)
        label_txt = f"{status} {tinggi_cm:.1f}cm"
        font_scale = 0.42
        font_thick = 1
        (tw, th), _ = cv2.getTextSize(label_txt, cv2.FONT_HERSHEY_SIMPLEX, font_scale, font_thick)

        badge_w = tw + 8
        badge_h = th + 6
        bx1 = max(4, min(w_img - badge_w - 4, cx - badge_w // 2))
        bx2 = bx1 + badge_w

        chosen_level = 0
        best_by1 = max(4, y1 - badge_h - 4)
        best_by2 = best_by1 + badge_h

        for level in range(5):
            cand_by2 = y1 - 4 - (level * (badge_h + 8))
            cand_by1 = cand_by2 - badge_h
            if cand_by1 < 4:
                break

            collision = False
            for (ox1, oy1, ox2, oy2) in placed_badges:
                if not (bx2 + 4 < ox1 or bx1 - 4 > ox2 or cand_by2 + 2 < oy1 or cand_by1 - 2 > oy2):
                    collision = True
                    break

            if not collision:
                chosen_level = level
                best_by1 = cand_by1
                best_by2 = cand_by2
                break
            else:
                chosen_level = level
                best_by1 = cand_by1
                best_by2 = cand_by2

        placed_badges.append((bx1, best_by1, bx2, best_by2))

        # Jika berada di tingkat lebih tinggi (level > 0), gambar garis penunjuk (leader line)
        if chosen_level > 0:
            cv2.line(vis_bgr, (cx, best_by2), (cx, y1), color_bgr, 1, cv2.LINE_AA)
            cv2.circle(vis_bgr, (cx, y1), 2, color_bgr, -1)

        # Gambar solid badge label
        cv2.rectangle(vis_bgr, (bx1, best_by1), (bx2, best_by2), color_bgr, -1)
        text_color = (0, 0, 0) if status == "Etiolasi Ringan" else (255, 255, 255)
        text_y = best_by1 + th + 3
        cv2.putText(vis_bgr, label_txt, (bx1 + 4, text_y), cv2.FONT_HERSHEY_SIMPLEX, font_scale, text_color, font_thick, cv2.LINE_AA)

        results_detail.append({
            "id": idx,
            "status": status,
            "tinggi_cm": tinggi_cm,
            "tinggi_px": tinggi_px,
            "warna_batang": color_desc,
            "bbox": [x1, y1, x2, y2]
        })

    total_tanaman = len(results_detail)
    avg_height = round(float(np.mean(all_heights)), 1) if all_heights else 0.0
    normal_cnt = counts["normal"]
    ringan_cnt = counts["etiolasi_ringan"]
    berat_cnt = counts["etiolasi_berat"]

    pct_normal = round((normal_cnt / total_tanaman * 100), 1) if total_tanaman > 0 else 0.0
    pct_etiolasi = round(100.0 - pct_normal, 1)

    if berat_cnt > 0:
        status_overall = "Etiolasi Berat Terdeteksi (Kutilang)"
        rekomendasi = f"Ditemukan {berat_cnt} batang meninggi pucat (>10 cm). Batang rapuh, segera turunkan intensitas jarak lampu dan berikan sirkulasi udara."
    elif ringan_cnt > 0:
        status_overall = "Etiolasi Ringan Terdeteksi"
        rekomendasi = f"Ditemukan {ringan_cnt} batang mulai meninggi (>10 cm) namun masih hijau. Tambahkan durasi penyinaran 1-2 jam."
    else:
        status_overall = "Batang Kokoh (Normal)"
        rekomendasi = f"Semua {total_tanaman} batang tanaman tumbuh proporsional (<=10 cm, rata-rata {avg_height} cm). Kondisi pencahayaan saat ini sangat tepat."

    _, enc_jpg = cv2.imencode(".jpg", vis_bgr, [cv2.IMWRITE_JPEG_QUALITY, 85])
    annotated_b64 = "data:image/jpeg;base64," + base64.b64encode(enc_jpg.tobytes()).decode("ascii")

    return {
        "success": True,
        "total_tanaman": total_tanaman,
        "biji_terdeteksi": total_tanaman,
        "tinggi_rata_rata": avg_height,
        "normal": normal_cnt,
        "etiolasi_ringan": ringan_cnt,
        "etiolasi_berat": berat_cnt,
        "persentase_normal": pct_normal,
        "persentase_etiolasi": pct_etiolasi,
        "status_keseluruhan": status_overall,
        "rekomendasi": rekomendasi,
        "annotated_image": annotated_b64,
        "detail_tanaman": results_detail
    }


@app.post("/api/predict/side")
@app.post("/api/predict/samping")
async def predict_side_view(file: UploadFile = File(...), tray_width_cm: float = 66.0):
    """
    Endpoint deteksi & pengukuran tinggi etiolasi bibit pakcoy dari Sisi Samping.
    - YOLO26n-Seg untuk deteksi batang tanaman & batas bawah tray
    - Pengukuran tinggi dalam centimeter (cm) secara presisi
    - Analisis warna pangkal batang (ruang warna HSV)
    """
    if yolo_samping_model is None:
        raise HTTPException(status_code=503, detail="Model sisi samping belum tersedia di server")

    try:
        contents = await file.read()
        return await run_in_threadpool(_run_side_inference, contents, tray_width_cm)
    except HTTPException:
        raise
    except Exception as e:
        import traceback
        traceback.print_exc()
        raise HTTPException(status_code=500, detail=str(e))

def _fetch_raspi_image(raspi_url: str) -> bytes:
    """Ambil gambar JPEG dari Raspberry Pi Capture Node via HTTP."""
    parsed = urllib.parse.urlparse(raspi_url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise HTTPException(status_code=400, detail="raspi_url tidak valid (harus diawali http:// atau https://)")
    req = urllib.request.Request(
        raspi_url,
        headers={"User-Agent": "SemaiKuServer/1.0", "Cache-Control": "no-cache"},
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            if resp.status != 200:
                raise HTTPException(status_code=502, detail=f"Raspberry Pi mengembalikan status HTTP {resp.status}")
            data = resp.read()
            if not data:
                raise HTTPException(status_code=502, detail="Gambar dari Raspberry Pi kosong")
            return data
    except HTTPException:
        raise
    except urllib.error.URLError as exc:
        raise HTTPException(status_code=502, detail=f"Gagal terhubung ke Raspberry Pi ({raspi_url}): {exc.reason}")
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Gagal mengambil gambar dari Raspberry Pi: {exc}")


def _probe_raspi_health(base_url: str, timeout: float = 0.7) -> str | None:
    """Cek apakah host menjalankan SemaiKu Raspi Capture Node pada port 5000."""
    import json as _json
    url = f"{base_url.rstrip('/')}/health"
    req = urllib.request.Request(url, headers={"User-Agent": "SemaiKuServer/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status != 200:
                return None
            payload = _json.loads(resp.read().decode("utf-8", errors="ignore"))
            if isinstance(payload, dict) and payload.get("status") == "ok" and "device" in payload:
                return f"{base_url.rstrip('/')}/capture"
    except Exception:
        return None
    return None


def _discover_local_raspi_url() -> str | None:
    """Cari otomatis Raspi Capture Node (port 5000) di mDNS dan subnet lokal laptop."""
    from concurrent.futures import ThreadPoolExecutor, as_completed

    # 1. Cek mDNS & IP terakhir yang diketahui
    for candidate in ("http://RaspberryPi4.local:5000", "http://raspberrypi.local:5000", "http://10.34.204.168:5000"):
        found = _probe_raspi_health(candidate, timeout=1.0)
        if found:
            return found

    # 2. Kumpulkan prefix subnet IPv4 laptop
    prefixes: set[str] = set()
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        local_ip = s.getsockname()[0]
        s.close()
        parts = local_ip.split(".")
        if len(parts) == 4:
            prefixes.add(".".join(parts[:3]))
    except Exception:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                parts = ip.split(".")
                if len(parts) == 4:
                    prefixes.add(".".join(parts[:3]))
    except Exception:
        pass

    targets = [f"http://{p}.{i}:5000" for p in prefixes for i in range(1, 255)]
    if not targets:
        return None

    with ThreadPoolExecutor(max_workers=48) as pool:
        futures = [pool.submit(_probe_raspi_health, t, 0.55) for t in targets]
        for fut in as_completed(futures):
            res = fut.result()
            if res:
                return res
    return None


def _fetch_raspi_image_smart(raspi_url: str | None) -> bytes:
    """Ambil JPEG dari Raspi; jika mode 'auto' gagal, cari otomatis IP Raspi di jaringan lokal."""
    global _RASPI_CAPTURE_URL
    raw = (raspi_url or "").strip()
    if raw and raw.lower() != "auto":
        return _fetch_raspi_image(raw)

    try:
        return _fetch_raspi_image(_RASPI_CAPTURE_URL)
    except HTTPException:
        print(f"🔍 [Raspi] Gagal akses {_RASPI_CAPTURE_URL}, mencari otomatis Raspi di jaringan lokal...")
        discovered = _discover_local_raspi_url()
        if discovered:
            _RASPI_CAPTURE_URL = discovered
            print(f"✅ [Raspi] Ditemukan otomatis -> {_RASPI_CAPTURE_URL}")
            return _fetch_raspi_image(discovered)
        raise


@app.get("/api/raspi/capture")
async def capture_from_raspi(raspi_url: str = "auto"):
    """Ambil frame JPEG langsung dari Raspberry Pi Capture Node untuk preview di aplikasi."""
    contents = await run_in_threadpool(_fetch_raspi_image_smart, raspi_url)
    return Response(content=contents, media_type="image/jpeg", headers={"Cache-Control": "no-store"})


# ─────────────────────────────────────────────────────────────
#  SCHEDULER OTOMATIS (08:00, 12:00, 15:00) + FIRESTORE SYNC
# ─────────────────────────────────────────────────────────────
_RASPI_CAPTURE_URL = os.environ.get("RASPI_CAPTURE_URL", "http://10.34.204.168:5000/capture").strip()
_ETIOLASI_SCHEDULE_HOURS = [
    int(h.strip())
    for h in os.environ.get("ETIOLASI_SCHEDULE_HOURS", "8,12,15").split(",")
    if h.strip().isdigit()
]
_INCUBATOR_ID = os.environ.get("INCUBATOR_ID", "inkubator_1").strip()
_firestore_db = None
_firestore_lock = threading.Lock()
_scheduler_started = False


def _find_service_account_path() -> str | None:
    server_dir = os.path.dirname(os.path.abspath(__file__))
    root_dir = os.path.dirname(server_dir)
    candidates = [
        os.environ.get("FIREBASE_SERVICE_ACCOUNT", "").strip(),
        os.path.join(root_dir, "semaiku-firebase-adminsdk-fbsvc-17f6f4f391.json"),
        os.path.join(root_dir, "bridge", "service-account.json"),
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return None


def _get_firestore_db():
    global _firestore_db
    if _firestore_db is not None:
        return _firestore_db
    if firebase_admin is None:
        print("[Firestore] firebase-admin belum terinstal. Lewati sinkronisasi Firestore.")
        return None
    with _firestore_lock:
        if _firestore_db is not None:
            return _firestore_db
        sa_path = _find_service_account_path()
        if not sa_path:
            print("[Firestore] File service account Firebase tidak ditemukan.")
            return None
        if not firebase_admin._apps:
            cred = credentials.Certificate(sa_path)
            firebase_admin.initialize_app(cred)
        _firestore_db = firestore.client()
        print(f"🔥 [Firestore] Terhubung menggunakan {os.path.basename(sa_path)}")
        return _firestore_db


def _fit_base64_for_firestore(b64_str: str | None, max_chars: int = 750_000) -> str | None:
    """Pastikan base64 JPEG aman di bawah batas 1 MB dokumen Firestore."""
    if not b64_str or len(b64_str) <= max_chars:
        return b64_str
    try:
        raw = base64.b64decode(b64_str)
        arr = np.frombuffer(raw, dtype=np.uint8)
        img = cv2.imdecode(arr, cv2.IMREAD_COLOR)
        if img is None:
            return b64_str[:max_chars]
        h, w = img.shape[:2]
        if w > 960:
            scale = 960.0 / w
            img = cv2.resize(img, (960, int(h * scale)), interpolation=cv2.INTER_AREA)
        ok, buf = cv2.imencode(".jpg", img, [int(cv2.IMWRITE_JPEG_QUALITY), 72])
        if ok:
            return base64.b64encode(buf.tobytes()).decode("ascii")
    except Exception:
        pass
    return b64_str


def _save_top_result_to_firestore(result: dict, source: str, schedule_slot: str | None = None) -> bool:
    db = _get_firestore_db()
    if db is None:
        return False

    now_iso = datetime.now().isoformat(timespec="seconds")
    payload = {
        "source": source,
        "schedule_slot": schedule_slot,
        "captured_at": now_iso,
        "status_keseluruhan": result.get("status_keseluruhan", "Normal"),
        "framing_type": result.get("framing_type", "Fleksibel"),
        "total_kotak": result.get("total_kotak", 0),
        "biji_terdeteksi": result.get("biji_terdeteksi", 0),
        "kotak_kosong": result.get("kotak_kosong", 0),
        "daya_kecambah": result.get("daya_kecambah", 0.0),
        "normal": result.get("normal", 0),
        "persentase_normal": result.get("persentase_normal", 0.0),
        "etiolasi_ringan": result.get("etiolasi_ringan", 0),
        "etiolasi_berat": result.get("etiolasi_berat", 0),
        "rekomendasi": result.get("rekomendasi", ""),
        "annotated_image": _fit_base64_for_firestore(result.get("annotated_image")),
        "updatedAt": firestore.SERVER_TIMESTAMP,
    }
    inc_ref = db.collection("incubators").document(_INCUBATOR_ID)
    inc_ref.collection("etiolasi_latest").document("top").set(payload)
    inc_ref.collection("etiolasi_history").add(payload)
    print(f"✅ [Firestore] Hasil etiolasi sisi atas ({schedule_slot or source}) tersimpan.")
    return True


def _run_scheduled_top_capture(schedule_slot: str | None = None) -> dict:
    contents = _fetch_raspi_image_smart("auto")
    result = _run_top_inference(contents)
    _save_top_result_to_firestore(result, source="raspi_schedule", schedule_slot=schedule_slot)
    return result


def _scheduler_loop() -> None:
    ran_slots: set[str] = set()
    print(f"⏰ [Scheduler] Auto-capture Sisi Atas aktif untuk jam: {_ETIOLASI_SCHEDULE_HOURS} WIB ({_RASPI_CAPTURE_URL})")
    while True:
        try:
            now = datetime.now()
            slot_key = f"{now.strftime('%Y-%m-%d')}_{now.hour:02d}"
            if now.hour in _ETIOLASI_SCHEDULE_HOURS and now.minute == 0 and slot_key not in ran_slots:
                ran_slots.add(slot_key)
                slot_label = f"{now.hour:02d}:00"
                print(f"📷 [Scheduler] Menjalankan auto-capture Sisi Atas jadwal {slot_label}...")
                try:
                    _run_scheduled_top_capture(schedule_slot=slot_label)
                except Exception as exc:
                    print(f"[Scheduler] Gagal auto-capture {slot_label}: {exc}")
        except Exception as exc:
            print(f"[Scheduler] Loop error: {exc}")
        time.sleep(20)


def _start_raspi_mqtt_subscriber() -> None:
    if mqtt is None:
        print("[MQTT] paho-mqtt belum terinstal. Lewati subscriber raspi_url.")
        return

    def _on_connect(client, _userdata, _flags, rc):
        if rc == 0:
            client.subscribe("semaiku/config/raspi_url", qos=1)
            print("📡 [MQTT] Mendengarkan update URL Raspi di topik 'semaiku/config/raspi_url'")
        else:
            print(f"[MQTT] Gagal terhubung (raspi_url subscriber), rc={rc}")

    def _on_message(_client, _userdata, msg):
        global _RASPI_CAPTURE_URL
        new_url = msg.payload.decode("utf-8", errors="ignore").strip()
        if new_url.startswith(("http://", "https://")) and new_url != _RASPI_CAPTURE_URL:
            _RASPI_CAPTURE_URL = new_url
            print(f"🌐 [MQTT] URL Kamera Raspi diperbarui otomatis -> {_RASPI_CAPTURE_URL}")

    try:
        client = mqtt.Client(client_id="semaiku_api_raspi_sub", protocol=mqtt.MQTTv311)
        client.tls_set()
        client.username_pw_set("Semaiku", "semaiku123")
        client.on_connect = _on_connect
        client.on_message = _on_message
        client.connect_async("z101725a.ala.asia-southeast1.emqxsl.com", 8883, keepalive=60)
        client.loop_start()
    except Exception as exc:
        print(f"[MQTT] Gagal memulai subscriber raspi_url: {exc}")


@app.on_event("startup")
def _start_etiolasi_scheduler() -> None:
    global _scheduler_started
    if _scheduler_started:
        return
    _scheduler_started = True
    _start_raspi_mqtt_subscriber()
    threading.Thread(target=_scheduler_loop, daemon=True).start()


@app.post("/api/etiolasi/run-scheduled-now")
async def trigger_scheduled_top_now():
    """Picu capture Sisi Atas dari Raspi -> AI -> simpan ke Firestore secara manual untuk pengujian."""
    result = await run_in_threadpool(_run_scheduled_top_capture, "manual_test")
    return {"status": "ok", "saved_to_firestore": _firestore_db is not None, "result": result}


@app.api_route("/api/predict/top/from-raspi", methods=["GET", "POST"])
async def predict_top_from_raspi(raspi_url: str = "auto"):
    """Ambil gambar dari Raspberry Pi lalu jalankan deteksi etiolasi Sisi Atas."""
    contents = await run_in_threadpool(_fetch_raspi_image_smart, raspi_url)
    return await run_in_threadpool(_run_top_inference, contents)


@app.api_route("/api/predict/side/from-raspi", methods=["GET", "POST"])
@app.api_route("/api/predict/samping/from-raspi", methods=["GET", "POST"])
async def predict_side_from_raspi(raspi_url: str = "auto", tray_width_cm: float = 66.0):
    """Ambil gambar dari Raspberry Pi lalu jalankan deteksi etiolasi Sisi Samping."""
    if yolo_samping_model is None:
        raise HTTPException(status_code=503, detail="Model sisi samping belum tersedia di server")
    contents = await run_in_threadpool(_fetch_raspi_image_smart, raspi_url)
    return await run_in_threadpool(_run_side_inference, contents, tray_width_cm)


if __name__ == "__main__":
    import uvicorn
    print("\n🌿 Menjalankan SemaiKu AI Server pada port 8000...")
    uvicorn.run("api_server:app", host="0.0.0.0", port=8000, reload=True)
