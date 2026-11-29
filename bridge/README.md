# Semaiku MQTT -> FCM Bridge

Bridge ringan untuk meneruskan perubahan aktuator dan alert dari **MQTT (EMQX)** ke **Firebase Cloud Messaging (FCM)** agar notifikasi tetap masuk secara *real-time* meskipun aplikasi Semaiku di HP sedang ditutup.

## Cara Menjalankan

1. **Unduh Service Account Key dari Firebase Console:**
   * Buka **Project settings → Service accounts** di Firebase Console.
   * Klik **Generate new private key** → **Generate key**.
   * Simpan file JSON tersebut ke folder ini dengan nama:
     `d:\Semaiku\bridge\service-account.json`
   *(Jangan commit file `service-account.json` ke GitHub/publik).*

2. **Install dependensi Python:**
   ```cmd
   cd d:\Semaiku\bridge
   pip install -r requirements.txt
   ```

3. **Jalankan bridge:**
   ```cmd
   python mqtt_fcm_bridge.py
   ```

Selama script ini berjalan (di PC, laptop, atau server/VPS), setiap perubahan status kipas/sprayer/lampu maupun pesan pada topik `alert` dari ESP32 akan langsung dikirim sebagai push notification ke topik FCM `inkubator_1` dan dicatat ke koleksi `incubators/inkubator_1/alerts`.
