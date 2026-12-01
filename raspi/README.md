# SemaiKu — Raspberry Pi Capture Node

Script ringan untuk mengambil gambar dari **USB Webcam** di Raspberry Pi dan mengirimkannya ke **Laptop AI Server** (`server/api_server.py`) melalui protokol **HTTP**.

## 1. Instalasi di Raspberry Pi
Cukup instal OpenCV (tidak perlu TensorFlow / YOLO di Raspi):

```bash
sudo apt update
sudo apt install -y python3-opencv
```

## 2. Menjalankan Capture Server
Salin file `capture_server.py` ke Raspberry Pi, lalu jalankan:

```bash
python3 capture_server.py --port 5000 --cam 0
```

> Jika USB Webcam ada di `/dev/video1` atau `/dev/video2`, ganti `--cam 1` atau `--cam 2`.

## 3. Cara Uji Koneksi

### A. Tes langsung dari Browser / Laptop (1 WiFi)
1. Cek status kamera:
   `http://<IP_RASPI>:5000/health`
2. Ambil foto langsung dari webcam:
   `http://<IP_RASPI>:5000/capture`

### B. Tes Pipeline Lengkap (Raspi Capture → Laptop YOLO & MobileNetV2)
Pastikan `server/api_server.py` sudah berjalan di Laptop (port `8000`), lalu buka di browser atau `curl`:

* **Sisi Atas:**
  `http://localhost:8000/api/predict/top/from-raspi?raspi_url=http://<IP_RASPI>:5000/capture`
* **Sisi Samping:**
  `http://localhost:8000/api/predict/side/from-raspi?raspi_url=http://<IP_RASPI>:5000/capture`
