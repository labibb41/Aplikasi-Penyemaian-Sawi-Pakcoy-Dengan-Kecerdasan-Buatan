"""
SemaiKu - Raspberry Pi 4 USB Webcam Capture Node
===============================================
Menjalankan HTTP server ringan di Raspberry Pi 4 untuk mengambil gambar JPEG
dari USB Webcam (OpenCV) dan mengirimkannya ke Laptop/PC Server (api_server.py)
melalui endpoint:
  - GET /capture      -> Mengembalikan citra JPEG terbaru dari USB Webcam
  - GET /capture.jpg  -> Alias /capture
  - GET /health       -> Status kamera & server

Cara pakai di Raspberry Pi:
  1. sudo apt update && sudo apt install -y python3-opencv
  2. python3 raspi_camera_node.py --port 5000 --device 0
"""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import signal
import sys
import threading
import time

import cv2


class CameraManager:
    """Thread-safe wrapper untuk USB Webcam menggunakan OpenCV."""

    def __init__(self, device_index: int, width: int, height: int, quality: int):
        self.device_index = device_index
        self.width = width
        self.height = height
        self.quality = quality
        self._lock = threading.Lock()
        self._cap = None
        self._open_camera()

    def _open_camera(self) -> None:
        cap = cv2.VideoCapture(self.device_index, cv2.CAP_V4L2)
        if not cap.isOpened():
            cap = cv2.VideoCapture(self.device_index)
        if not cap.isOpened():
            raise RuntimeError(f"Gagal membuka USB Webcam pada device /dev/video{self.device_index}")

        cap.set(cv2.CAP_PROP_FRAME_WIDTH, self.width)
        cap.set(cv2.CAP_PROP_FRAME_HEIGHT, self.height)
        cap.set(cv2.CAP_PROP_BUFFERSIZE, 1)
        self._cap = cap

    def capture_jpeg(self) -> bytes:
        with self._lock:
            if self._cap is None or not self._cap.isOpened():
                self._open_camera()

            # Buang beberapa frame lama di buffer V4L2 agar citra selalu terbaru
            for _ in range(3):
                self._cap.grab()

            ok, frame = self._cap.read()
            if not ok or frame is None:
                # Coba buka ulang sekali jika kamera sempat putus
                self.release()
                self._open_camera()
                ok, frame = self._cap.read()
                if not ok or frame is None:
                    raise RuntimeError("Gagal membaca frame dari USB Webcam")

            encode_ok, buf = cv2.imencode(
                ".jpg", frame, [int(cv2.IMWRITE_JPEG_QUALITY), self.quality]
            )
            if not encode_ok:
                raise RuntimeError("Gagal meng-encode frame ke JPEG")
            return buf.tobytes()

    def info(self) -> dict:
        with self._lock:
            opened = self._cap is not None and self._cap.isOpened()
            actual_w = int(self._cap.get(cv2.CAP_PROP_FRAME_WIDTH)) if opened else 0
            actual_h = int(self._cap.get(cv2.CAP_PROP_FRAME_HEIGHT)) if opened else 0
            return {
                "status": "ok" if opened else "disconnected",
                "device": self.device_index,
                "resolution": f"{actual_w}x{actual_h}",
                "timestamp": int(time.time()),
            }

    def release(self) -> None:
        if self._cap is not None:
            self._cap.release()
            self._cap = None


def make_handler(camera: CameraManager):
    class CaptureHandler(BaseHTTPRequestHandler):
        def _send_json(self, code: int, payload: dict) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0]
            if path in ("/", "/health"):
                self._send_json(200, camera.info())
                return

            if path in ("/capture", "/capture.jpg", "/snapshot"):
                try:
                    jpeg_bytes = camera.capture_jpeg()
                except Exception as exc:
                    self._send_json(500, {"status": "error", "detail": str(exc)})
                    return

                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(jpeg_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(jpeg_bytes)
                return

            self._send_json(404, {"status": "error", "detail": "Endpoint tidak ditemukan"})

        def log_message(self, format: str, *args) -> None:
            print(f"[{self.log_date_time_string()}] {self.address_string()} - {format % args}")

    return CaptureHandler


def main() -> None:
    parser = argparse.ArgumentParser(description="SemaiKu Raspberry Pi USB Webcam Capture Node")
    parser.add_argument("--host", default="0.0.0.0", help="Host bind (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=5000, help="Port HTTP (default: 5000)")
    parser.add_argument("--device", type=int, default=0, help="Index USB Webcam /dev/videoN (default: 0)")
    parser.add_argument("--width", type=int, default=1280, help="Lebar resolusi kamera (default: 1280)")
    parser.add_argument("--height", type=int, default=720, help="Tinggi resolusi kamera (default: 720)")
    parser.add_argument("--quality", type=int, default=90, help="Kualitas JPEG 1-100 (default: 90)")
    args = parser.parse_args()

    camera = CameraManager(args.device, args.width, args.height, args.quality)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(camera))

    def _shutdown(_sig, _frame):
        print("\n[!] Menghentikan Capture Node...")
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, _shutdown)
    signal.signal(signal.SIGTERM, _shutdown)

    print(f"📷 SemaiKu Raspi Capture Node aktif di http://{args.host}:{args.port}")
    print(f"   - Health  : http://<IP_RASPI>:{args.port}/health")
    print(f"   - Capture : http://<IP_RASPI>:{args.port}/capture")
    try:
        server.serve_forever()
    finally:
        camera.release()
        server.server_close()


if __name__ == "__main__":
    main()
