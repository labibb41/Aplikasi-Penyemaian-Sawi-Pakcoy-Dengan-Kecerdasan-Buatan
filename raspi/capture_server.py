"""
SemaiKu - Raspberry Pi Camera Capture Node
==========================================
Server HTTP ringan untuk mengambil gambar dari USB Webcam di Raspberry Pi
dan mengirimkannya ke Laptop AI Server (FastAPI) atau aplikasi lain via HTTP.

Dependensi minimal:
    sudo apt update && sudo apt install -y python3-opencv
    (atau: pip install opencv-python)

Cara menjalankan:
    python3 capture_server.py --port 5000 --cam 0
"""

import argparse
import json
import threading
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import cv2

CAMERA_LOCK = threading.Lock()
DEFAULT_CAM_INDEX = 0
DEFAULT_WIDTH = 1280
DEFAULT_HEIGHT = 720


def capture_jpeg(cam_index: int = DEFAULT_CAM_INDEX, width: int = DEFAULT_WIDTH, height: int = DEFAULT_HEIGHT) -> bytes:
    """Ambil 1 frame segar dari USB Webcam dan kembalikan sebagai bytes JPEG."""
    with CAMERA_LOCK:
        cap = cv2.VideoCapture(cam_index)
        if not cap.isOpened():
            raise RuntimeError(f"USB Webcam (index {cam_index}) tidak ditemukan atau sedang dipakai.")
        try:
            cap.set(cv2.CAP_PROP_FRAME_WIDTH, width)
            cap.set(cv2.CAP_PROP_FRAME_HEIGHT, height)

            # Buang beberapa frame awal agar buffer & auto-exposure stabil
            frame = None
            for _ in range(5):
                ok, frm = cap.read()
                if ok and frm is not None:
                    frame = frm

            if frame is None:
                raise RuntimeError("Gagal membaca frame dari USB Webcam.")

            ok, encoded = cv2.imencode(".jpg", frame, [int(cv2.IMWRITE_JPEG_QUALITY), 90])
            if not ok:
                raise RuntimeError("Gagal mengonversi frame ke JPEG.")
            return encoded.tobytes()
        finally:
            cap.release()


def check_camera(cam_index: int = DEFAULT_CAM_INDEX) -> bool:
    """Cek apakah USB Webcam bisa dibuka."""
    with CAMERA_LOCK:
        cap = cv2.VideoCapture(cam_index)
        try:
            return bool(cap.isOpened())
        finally:
            cap.release()


def post_multipart_jpeg(target_url: str, jpeg_bytes: bytes, filename: str = "raspi_capture.jpg") -> tuple[int, bytes]:
    """Kirim JPEG ke endpoint FastAPI (/api/predict/top atau /api/predict/side) via HTTP POST."""
    boundary = f"----SemaiKuBoundary{uuid.uuid4().hex}"
    body = (
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="{filename}"\r\n'
        f"Content-Type: image/jpeg\r\n\r\n"
    ).encode("utf-8") + jpeg_bytes + f"\r\n--{boundary}--\r\n".encode("utf-8")

    req = urllib.request.Request(
        target_url,
        data=body,
        method="POST",
        headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "User-Agent": "SemaiKuRaspi/1.0",
            "Accept": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.status, resp.read()


class CaptureHandler(BaseHTTPRequestHandler):
    cam_index = DEFAULT_CAM_INDEX
    width = DEFAULT_WIDTH
    height = DEFAULT_HEIGHT

    def _send_json(self, code: int, payload: dict) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(raw)

    def do_OPTIONS(self) -> None:
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "*")
        self.end_headers()

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        query = urllib.parse.parse_qs(parsed.query)

        if parsed.path in ("/", "/health"):
            ready = check_camera(self.cam_index)
            self._send_json(200, {
                "status": "ok",
                "service": "SemaiKu Raspberry Pi Capture Node",
                "camera_index": self.cam_index,
                "camera_ready": ready,
            })
            return

        if parsed.path == "/capture":
            cam = int(query.get("cam", [self.cam_index])[0])
            try:
                jpeg_bytes = capture_jpeg(cam, self.width, self.height)
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(jpeg_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(jpeg_bytes)
            except Exception as exc:
                self._send_json(500, {"status": "error", "detail": str(exc)})
            return

        self._send_json(404, {"status": "error", "detail": "Endpoint tidak ditemukan"})

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        query = urllib.parse.parse_qs(parsed.query)

        if parsed.path == "/push":
            target = query.get("target", [None])[0]
            if not target:
                self._send_json(400, {
                    "status": "error",
                    "detail": "Parameter query 'target' wajib diisi (contoh: ?target=http://192.168.1.10:8000/api/predict/top)",
                })
                return
            try:
                jpeg_bytes = capture_jpeg(self.cam_index, self.width, self.height)
                status, resp_bytes = post_multipart_jpeg(target, jpeg_bytes)
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(resp_bytes)))
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(resp_bytes)
            except urllib.error.HTTPError as exc:
                self._send_json(exc.code, {"status": "error", "detail": exc.read().decode("utf-8", errors="ignore")})
            except Exception as exc:
                self._send_json(500, {"status": "error", "detail": str(exc)})
            return

        self._send_json(404, {"status": "error", "detail": "Endpoint tidak ditemukan"})


def main() -> None:
    parser = argparse.ArgumentParser(description="SemaiKu Raspberry Pi USB Webcam Capture Server")
    parser.add_argument("--host", default="0.0.0.0", help="Host bind (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=5000, help="Port HTTP (default: 5000)")
    parser.add_argument("--cam", type=int, default=0, help="Index USB Webcam (default: 0)")
    parser.add_argument("--width", type=int, default=1280, help="Lebar resolusi kamera (default: 1280)")
    parser.add_argument("--height", type=int, default=720, help="Tinggi resolusi kamera (default: 720)")
    args = parser.parse_args()

    CaptureHandler.cam_index = args.cam
    CaptureHandler.width = args.width
    CaptureHandler.height = args.height

    server = ThreadingHTTPServer((args.host, args.port), CaptureHandler)
    print(f"📷 SemaiKu Raspi Capture Node aktif di http://{args.host}:{args.port}")
    print(f"   • Cek status : GET http://<IP_RASPI>:{args.port}/health")
    print(f"   • Ambil foto : GET http://<IP_RASPI>:{args.port}/capture")
    print(f"   • Push ke PC : POST http://<IP_RASPI>:{args.port}/push?target=http://<IP_LAPTOP>:8000/api/predict/top")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nServer dihentikan.")
        server.server_close()


if __name__ == "__main__":
    main()
