# Panduan Command Raspberry Pi 4 — SemaiKu

Panduan lengkap perintah SSH, manajemen kamera USB, WiFi, server AI, hingga shutdown aman untuk **Raspberry Pi 4** pada proyek **SemaiKu**.

---

## 1. Akses SSH dari Laptop Windows (CMD / PowerShell)

```powershell
# Masuk via IP (ganti sesuai IP Raspi saat ini)
ssh pi@10.34.204.168

# Masuk via hostname mDNS (jika jaringan mendukung .local)
ssh pi@RaspberryPi4.local
```

> **Info perangkat Raspi:**
> - Hostname: `RaspberryPi4`
> - Username: `pi`
> - MAC Address WiFi: `D8:3A:DD:93:6B:BB`
> - Cek IP aktif dari dalam Raspi: `hostname -I`

---

## 2. Manajemen Layanan Kamera (`semaiku-camera.service`)

Layanan ini menjalankan `~/raspi_camera_node.py` di port `5000` (`/dev/video0`) dan otomatis menyala saat Raspi boot.

```bash
# Cek status kamera (pastikan 'active (running)')
sudo systemctl status semaiku-camera.service

# Nyalakan & aktifkan auto-start saat boot
sudo systemctl enable --now semaiku-camera.service

# Restart kamera
sudo systemctl restart semaiku-camera.service

# Matikan sementara kamera
sudo systemctl stop semaiku-camera.service

# Lihat log error/aktivitas kamera
sudo journalctl -u semaiku-camera.service -n 30 --no-pager

# Cek port device USB webcam yang terbaca
ls /dev/video*
```

**Tes dari browser Laptop:**
- Status kamera: `http://<IP_RASPI>:5000/health`
- Ambil 1 foto JPEG: `http://<IP_RASPI>:5000/capture`

---

## 3. Ganti / Tambah WiFi di Raspi (via SSH)

```bash
# Pindai ulang dan lihat daftar WiFi terdekat
sudo nmcli device wifi rescan && nmcli device wifi list

# Hubungkan ke WiFi baru (otomatis tersimpan untuk boot berikutnya)
sudo nmcli device wifi connect "NAMA_WIFI" password "PASSWORD_WIFI"

# Jika WiFi disembunyikan (Hidden SSID)
sudo nmcli device wifi connect "NAMA_WIFI" password "PASSWORD_WIFI" hidden yes

# Menu visual interaktif di terminal (pakai tombol panah)
sudo nmtui
```

> *(Opsional)* Agar nama `RASPBERRYPI4` tampil di Advanced IP Scanner Windows:
> ```bash
> sudo apt update && sudo apt install -y samba
> ```

---

## 4. Menjalankan Server AI Laptop (`d:\Semaiku\server`)

### A. Mode Lokal Aman (WiFi Kantor / Hotspot Sama — Tanpa Tunnel)
Tidak memakai `ngrok`/`cloudflared`, aman dari blokir firewall kantor:
- Klik 2x **`d:\Semaiku\server\jalankan_server.bat`**, atau jalankan:
  ```powershell
  python -m uvicorn api_server:app --host 0.0.0.0 --port 8000
  ```

### B. Mode Publik (WiFi Rumah / Hotspot Data Seluler — HP Bisa Pakai Data)
Memakai `ngrok` dan mempublish URL ke MQTT:
```powershell
python start_all.py
```

### C. Tes Auto-Capture Sisi Atas → Firestore (Jadwal 08:00, 12:00, 15:00 WIB)
```powershell
Invoke-RestMethod -Method Post http://localhost:8000/api/etiolasi/run-scheduled-now
```

---

## 5. Kirim File dari Windows ke Raspi (`scp`)

> **Penting:** Jalankan di **CMD / PowerShell Windows** (bukan di dalam SSH Raspi).

```powershell
scp d:\Semaiku\server\raspi_camera_node.py pi@10.34.204.168:~/
```

---

## 6. Mematikan & Restart Raspi dengan Aman

Jangan langsung mencabut kabel power saat Raspi menyala agar microSD tidak korup:

```bash
# Matikan Raspi dengan aman (tunggu lampu hijau ACT mati total, baru cabut kabel)
sudo shutdown -h now

# Restart Raspi dengan aman
sudo reboot
```
