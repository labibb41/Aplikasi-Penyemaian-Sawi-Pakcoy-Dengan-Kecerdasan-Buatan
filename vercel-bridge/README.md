# Semaiku EMQX -> Vercel -> FCM Bridge

Endpoint serverless gratis di Vercel untuk menerima Webhook (`HTTP Server`) dari **EMQX Cloud** dan meneruskannya menjadi notifikasi **FCM** ke HP Android (berjalan 24 jam tanpa perlu menyalakan PC/VPS).

## 1. Deploy ke Vercel
1. Upload/push repo ini ke GitHub (atau deploy langsung via Vercel).
2. Di dashboard **Vercel → Add New Project**, pilih repo ini dan atur **Root Directory** ke `vercel-bridge`.
3. Tambahkan **Environment Variables** di Vercel:
   * `FIREBASE_SERVICE_ACCOUNT`: isi dengan **seluruh teks JSON** dari Firebase Console (*Project settings → Service accounts → Generate new private key*).
   * `WEBHOOK_SECRET`: isi dengan kata sandi acak buatan Anda sendiri (misal `semaiku_rahasia_2026`).
4. Klik **Deploy** hingga mendapat URL, misalnya:
   `https://semaiku-bridge.vercel.app/api/mqtt-webhook`

## 2. Pengaturan di EMQX Cloud Console
1. Buka **Data Integration → HTTP Server**.
2. Buat Connector / Resource baru:
   * **URL:** `https://semaiku-bridge.vercel.app/api/mqtt-webhook`
   * **Method:** `POST`
   * **Headers:** tambahkan `x-webhook-secret` dengan nilai yang sama dengan `WEBHOOK_SECRET`.
3. Buat **Rule** dengan SQL:
   ```sql
   SELECT
     topic,
     payload
   FROM
     "buncop/incubator/inkubator_1/#"
   ```
   Lalu arahkan Action-nya ke Connector **HTTP Server** di atas.
