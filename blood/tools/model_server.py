#!/usr/bin/env python3
"""Serves the speech model from a folder on this Mac, to try the download in setup.

    python3 -I blood/tools/model_server.py FOLDER [--mb-per-second 40] [--break NAME] [--stop-after MB] [--no-range]

--break sends one wrong byte in that file, --stop-after cuts the connection once, --no-range ignores "go on from there".
It only reads FOLDER. Then start the program itself, not the app bundle (macOS blocks http for bundles):

    MACWISPR_MODEL_MIRROR=http://127.0.0.1:8737/ MACWISPR_DATA_DIR=$(mktemp -d) dist/macwispr-blood
"""
import argparse, http.server, os, re, time

p = argparse.ArgumentParser()
p.add_argument("folder")
p.add_argument("--mb-per-second", type=float, default=40)
p.add_argument("--break", dest="bad", default="")
p.add_argument("--stop-after", type=float, default=0)
p.add_argument("--no-range", action="store_true")
o = p.parse_args()
cut = [o.stop_after > 0]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = os.path.basename(self.path)
        path = os.path.join(o.folder, name)
        if name not in ("config.json", "LICENSE", "NOTICE", "model.safetensors") or not os.path.isfile(path):
            self.send_error(404)
            return
        size, start = os.path.getsize(path), 0
        m = re.match(r"bytes=(\d+)-$", self.headers.get("Range", ""))
        if m and not o.no_range:
            start = int(m[1])
        self.send_response(206 if start else 200)
        self.send_header("Content-Length", str(size - start))
        if start:
            self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
        self.end_headers()
        print(f"{name} from {start}")
        sent, block = 0, 1 << 18
        with open(path, "rb") as f:
            f.seek(start)
            while data := f.read(block):
                if name == o.bad and f.tell() == size:
                    data = data[:-1] + bytes([data[-1] ^ 1])
                try:
                    self.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError):
                    print("the app closed the connection")
                    return
                sent += len(data)
                if cut[0] and sent > o.stop_after * 1e6:
                    cut[0] = False
                    print("cut the connection")
                    self.connection.close()
                    return
                time.sleep(len(data) / (o.mb_per_second * 1e6))

    def log_message(self, *_):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", 8737), Handler).serve_forever()
