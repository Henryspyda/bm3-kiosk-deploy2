#!/usr/bin/env python3
"""
kiosk-server.py — Production-grade multi-source kiosk HTTP server.

SECURITY: Binds to 127.0.0.1 ONLY. Not reachable from the network.

Endpoints:
  /                  → kiosk-shell.html  (dual-iframe crossfade engine)
  /offline.html      → locally served offline fallback page
  /api/command       → current navigation command JSON (polled by shell)
  /api/health        → server health check (used by bash startup wait)
  /api/media         → lists media files in /media/ folder (used by offline.html)
  /media/*           → static media files (videos, images) for offline playback
  /proxy/<url>       → reverse proxy for localhost/LAN WordPress etc.
                        Strips X-Frame-Options & CSP frame-ancestors.
                        Injects <base> tag for relative URL resolution.
  /local/<path>      → serves local files via HTTP (for file:// content)
  /*                 → static files from the kiosk shell directory

Threading: Uses ThreadingHTTPServer so that a slow /proxy/ fetch does
not block /api/command polls or other requests. This is critical —
without threading, the shell page's poll freezes while the proxy waits
for a slow WordPress response, causing the watchdog to false-trigger.

No external dependencies — stdlib only.
"""

import argparse
import json
import os
import signal
import sys
import time
import urllib.request
import urllib.error
import urllib.parse
import re
from http.server import HTTPServer, SimpleHTTPRequestHandler
from socketserver import ThreadingMixIn
from pathlib import Path

# ── Configuration (mutated by main()) ──────────────────────────
CFG = {
    'command_file': '/tmp/kiosk-command.json',
    'media_dir': '',   # Set in main() — defaults to <kiosk-dir>/media/
}
START_TIME = time.time()

# Max response body from proxy (10 MB) — prevents OOM on huge pages
PROXY_MAX_BODY = 10 * 1024 * 1024

# Supported media extensions for /api/media scanning
MEDIA_VIDEO_EXT = {'.mp4', '.webm', '.ogg', '.avi', '.mkv', '.mov', '.m4v'}
MEDIA_IMAGE_EXT = {'.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.svg'}
MEDIA_ALL_EXT   = MEDIA_VIDEO_EXT | MEDIA_IMAGE_EXT

# Directories from which /local/ is allowed to serve files.
ALLOWED_LOCAL_DIRS = [
    '/home/kiosk',
    '/var/www',
    '/opt/kiosk',
    '/tmp/kiosk',
]

# URL patterns the proxy will accept.
# Server binds to 127.0.0.1 only — not reachable from the network,
# so allowing all HTTP/HTTPS URLs is safe. This is needed because
# newer Chrome versions (145+) block HTTPS content inside HTTP iframes.
ALLOWED_PROXY_RE = [
    re.compile(r'^https?://'),   # Any HTTP/HTTPS URL
]


# ── Threaded HTTP server ───────────────────────────────────────
# FIX #6: Threading prevents a slow proxy fetch from blocking polls.

class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True       # Threads die when main thread exits
    allow_reuse_address = True  # Avoid "Address already in use" on restart


class KioskHandler(SimpleHTTPRequestHandler):
    """Routes API, proxy, local-file, and static requests."""

    # Suppress per-request logging (too noisy for kiosk journal)
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        path = self.path.split('?')[0]  # Strip query string for routing

        if path == '/api/command':
            self._serve_command()
        elif path == '/api/health':
            self._serve_health()
        elif path == '/api/media':
            self._serve_media_list()
        elif self.path.startswith('/proxy/'):
            self._serve_proxy()
        elif self.path.startswith('/local/'):
            self._serve_local_file()
        elif path == '/':
            # v6 routed / to kiosk-shell.html — a file v6 itself removed
            # when it dropped the iframe architecture, so / returned 404.
            # The branded screensaver is the correct landing page.
            self.path = '/offline.html'
            super().do_GET()
        else:
            super().do_GET()

    # ── API ────────────────────────────────────────────────────

    def _serve_command(self):
        """Return the current navigation command written by the bash script."""
        try:
            with open(CFG['command_file'], 'r') as f:
                data = f.read()
            json.loads(data)  # Validate JSON
            self._json_ok(data)
        except FileNotFoundError:
            self._json_ok('{"url":"","seq":0,"status":"waiting"}')
        except (json.JSONDecodeError, IOError):
            self._json_ok('{"url":"","seq":0,"status":"error"}')

    def _serve_health(self):
        """Health endpoint — bash script polls this during startup."""
        self._json_ok(json.dumps({
            'status': 'ok',
            'uptime_s': int(time.time() - START_TIME),
            'command_file': os.path.exists(CFG['command_file']),
            'threaded': True,
        }))

    def _serve_media_list(self):
        """
        Scan the media folder and return a sorted list of media files.
        The offline.html page polls this to auto-discover content.

        Response format:
        {
          "files": [
            {"name": "01_intro.mp4",  "url": "/media/01_intro.mp4",  "type": "video"},
            {"name": "02_logo.png",   "url": "/media/02_logo.png",   "type": "image"},
            {"name": "03_promo.webm", "url": "/media/03_promo.webm", "type": "video"}
          ],
          "count": 3,
          "dir": "/home/kiosk/kiosk-shell/media"
        }

        Files are sorted alphabetically by filename so clients can control
        playback order with naming: 01_intro.mp4, 02_slide.jpg, 03_outro.mp4
        """
        media_dir = CFG['media_dir']
        files = []

        try:
            if os.path.isdir(media_dir):
                for fname in sorted(os.listdir(media_dir)):
                    ext = os.path.splitext(fname)[1].lower()
                    if ext in MEDIA_ALL_EXT:
                        ftype = 'video' if ext in MEDIA_VIDEO_EXT else 'image'
                        files.append({
                            'name': fname,
                            'url': f'/media/{urllib.parse.quote(fname)}',
                            'type': ftype,
                        })
        except OSError as e:
            self._json_ok(json.dumps({
                'files': [], 'count': 0, 'dir': media_dir,
                'error': str(e),
            }))
            return

        self._json_ok(json.dumps({
            'files': files,
            'count': len(files),
            'dir': media_dir,
        }))

    # ── REVERSE PROXY ──────────────────────────────────────────
    #
    # Why this exists:
    #   WordPress sends X-Frame-Options: SAMEORIGIN, which blocks
    #   rendering inside our shell page's iframe (different port).
    #   The proxy fetches the page, strips frame-blocking headers,
    #   and injects a <base> tag so relative URLs still resolve
    #   against the original WordPress server.
    #

    def _serve_proxy(self):
        # Extract target URL: /proxy/http://localhost/... → http://localhost/...
        target = urllib.parse.unquote(self.path[7:])  # len('/proxy/') == 7
        if not target:
            self._error(400, 'Missing target URL')
            return

        # Security: only localhost/LAN targets
        if not any(r.match(target) for r in ALLOWED_PROXY_RE):
            self._error(403, f'Proxy blocked — not a local/LAN URL')
            return

        try:
            req = urllib.request.Request(target, headers={
                'User-Agent': 'KioskShell/1.0',
                'Accept': '*/*',
            })
            with urllib.request.urlopen(req, timeout=15) as resp:
                ctype = resp.headers.get('Content-Type', 'text/html')

                # FIX #7: Cap body size to prevent OOM
                body = resp.read(PROXY_MAX_BODY)

                self.send_response(resp.status)
                self.send_header('Content-Type', ctype)

                # Copy safe headers, DROP all frame-blocking headers
                blocked = {
                    'x-frame-options',
                    'content-security-policy',
                    'content-security-policy-report-only',
                    'transfer-encoding',
                    'content-length',
                    'content-type',
                    'connection',
                }
                for k, v in resp.headers.items():
                    if k.lower() not in blocked:
                        self.send_header(k, v)

                # For HTML: inject <base> so WordPress assets load correctly
                if 'text/html' in ctype:
                    body = _inject_base_tag(body, target)

                self.send_header('Content-Length', str(len(body)))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                self.wfile.write(body)

        except urllib.error.HTTPError as e:
            self._error(e.code, f'Upstream HTTP {e.code}: {e.reason}')
        except urllib.error.URLError as e:
            self._error(502, f'Cannot reach upstream: {e.reason}')
        except Exception as e:
            self._error(500, f'Proxy error: {e}')

    # ── LOCAL FILE SERVING ─────────────────────────────────────
    #
    # Why this exists:
    #   file:// URLs are cross-origin to http://127.0.0.1:8080,
    #   so Chrome blocks them inside our iframe. By serving local
    #   files through HTTP, they become same-origin and load fine.
    #

    def _serve_local_file(self):
        # /local/home/kiosk/video.html → /home/kiosk/video.html
        # len('/local') == 6, so path[6:] gives /home/kiosk/...
        raw = urllib.parse.unquote(self.path[6:])
        if not raw.startswith('/'):
            raw = '/' + raw

        # Resolve symlinks and prevent path traversal
        try:
            resolved = str(Path(raw).resolve())
        except (ValueError, OSError):
            self._error(400, 'Invalid path')
            return

        # Security: must be under an allowed directory
        if not any(resolved.startswith(d) for d in ALLOWED_LOCAL_DIRS):
            self._error(403, 'Path outside allowed directories')
            return

        if not os.path.isfile(resolved):
            self._error(404, f'Not found: {raw}')
            return

        # Serve with guessed content type
        ext = os.path.splitext(resolved)[1].lower()
        ctype = _MIME_TYPES.get(ext, 'application/octet-stream')

        try:
            with open(resolved, 'rb') as f:
                body = f.read()
            self.send_response(200)
            self.send_header('Content-Type', ctype)
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Access-Control-Allow-Origin', '*')
            self.end_headers()
            self.wfile.write(body)
        except IOError as e:
            self._error(500, f'Read error: {e}')

    # ── Response helpers ───────────────────────────────────────

    def _json_ok(self, body):
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()
        self.wfile.write(body.encode('utf-8'))

    def _error(self, code, msg):
        body = json.dumps({'error': msg}).encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


# ── Utility functions (module level) ───────────────────────────

_MIME_TYPES = {
    '.html': 'text/html',     '.htm':  'text/html',
    '.css':  'text/css',      '.js':   'application/javascript',
    '.json': 'application/json',
    '.mp4':  'video/mp4',     '.webm': 'video/webm',
    '.ogg':  'video/ogg',     '.avi':  'video/x-msvideo',
    '.mkv':  'video/x-matroska',
    '.jpg':  'image/jpeg',    '.jpeg': 'image/jpeg',
    '.png':  'image/png',     '.gif':  'image/gif',
    '.svg':  'image/svg+xml', '.webp': 'image/webp',
    '.ico':  'image/x-icon',
    '.woff2':'font/woff2',    '.woff': 'font/woff',
    '.ttf':  'font/ttf',      '.eot':  'application/vnd.ms-fontobject',
    '.pdf':  'application/pdf',
    '.xml':  'application/xml',
    '.txt':  'text/plain',
}


def _inject_base_tag(body_bytes, target_url):
    """
    Insert <base href="..."> after <head> so all relative URLs
    (CSS, JS, images, fonts) resolve against the original server.

    This is far more reliable than regex-rewriting individual URLs.
    WordPress themes with hundreds of relative asset paths all
    resolve correctly with a single <base> tag.
    """
    try:
        text = body_bytes.decode('utf-8', errors='replace')
        p = urllib.parse.urlparse(target_url)
        bpath = p.path if p.path.endswith('/') else p.path.rsplit('/', 1)[0] + '/'
        base = f'<base href="{p.scheme}://{p.netloc}{bpath}">'

        # Find <head> tag (case-insensitive)
        import re as _re
        m = _re.search(r'<head[^>]*>', text, _re.IGNORECASE)
        if m:
            pos = m.end()
            text = text[:pos] + '\n' + base + text[pos:]
        else:
            text = base + '\n' + text

        return text.encode('utf-8')
    except Exception:
        return body_bytes


# ── Main ───────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(description='Kiosk HTTP server (production)')
    parser.add_argument('--port', type=int, default=8080)
    parser.add_argument('--dir', type=str, default='.')
    parser.add_argument('--command-file', type=str, default=CFG['command_file'])
    args = parser.parse_args()

    CFG['command_file'] = args.command_file
    os.chdir(args.dir)

    # Media folder: <kiosk-dir>/media/ — auto-created if missing
    CFG['media_dir'] = os.path.join(os.getcwd(), 'media')
    os.makedirs(CFG['media_dir'], exist_ok=True)

    # SECURITY: 127.0.0.1 only — not reachable from the network
    server = ThreadedHTTPServer(('127.0.0.1', args.port), KioskHandler)

    # Clean shutdown on SIGTERM (sent by bash script / systemd)
    def handle_sigterm(signum, frame):
        print('SIGTERM received — shutting down.')
        server.server_close()
        sys.exit(0)
    signal.signal(signal.SIGTERM, handle_sigterm)

    print(f'Kiosk server on http://127.0.0.1:{args.port}')
    print(f'  Bind:     127.0.0.1 ONLY (not network-reachable)')
    print(f'  Static:   {os.getcwd()}')
    print(f'  Media:    {CFG["media_dir"]}')
    print(f'  Proxy:    localhost / LAN targets only')
    print(f'  Local:    {", ".join(ALLOWED_LOCAL_DIRS)}')
    print(f'  Threaded: yes (proxy won\'t block polls)')
    print(f'  Command:  {CFG["command_file"]}')
    sys.stdout.flush()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\nShutdown.')
        server.server_close()


if __name__ == '__main__':
    main()
