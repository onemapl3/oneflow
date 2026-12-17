#!/usr/bin/env python3
"""Apple's sign-in, played on this machine, so the App and the relay can go through signing in with Apple
without the real Apple: the same pages, the same tokens, signed with a key made at start.

  python3 ops/tests/fake_apple.py --port P [--sub S] [--bind 127.0.0.1]     runs until killed

  GET  /auth/keys              the public key list (JWKS), what the relay's PUBFLOW_APPLE_KEYS_URL points at
  GET  /auth/authorize?client_id&redirect_uri&state&nonce&response_type&response_mode
                               a page that posts state, code and id_token to redirect_uri by itself, as Apple's
                               form_post does (what PUBFLOW_APPLE_AUTHORIZE_URL points at; the Mac's browser window)
  POST /sign {"aud","nonce"}   -> {"idToken"}: the token the App's own sign-in gets from Apple. The nonce goes into the
                               token as given (the App gives the SHA-256 hex of its own, as it gives Apple)
  POST /subject {"sub"}        who signs in from now on (another stranger, the same one again)

Tokens: iss https://appleid.apple.com, aud the client_id (or the aud asked for), sub who signs in now, nonce, iat,
exp in 10 minutes. --bind 0.0.0.0 lets a phone on the same network reach it.

Also a module for tests that sign Apple's tokens themselves: rsa_key(), sign(), jwks().
"""
import argparse, base64, hashlib, html, json, secrets, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ISSUER = "https://appleid.apple.com"
SHA256_INFO = bytes.fromhex("3031300d060960864801650304020105000420")  # PKCS#1 v1.5 DigestInfo for SHA-256
SMALL = [p for p in range(3, 2000) if all(p % q for q in range(2, int(p ** 0.5) + 1))]


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def prime(bits):
    while True:
        c = secrets.randbits(bits) | (1 << bits - 1) | 1
        if any(c % p == 0 for p in SMALL):
            continue
        d, r = c - 1, 0
        while d % 2 == 0:
            d, r = d // 2, r + 1
        for _ in range(24):
            x = pow(secrets.randbelow(c - 3) + 2, d, c)
            if x in (1, c - 1):
                continue
            for _ in range(r - 1):
                x = pow(x, 2, c)
                if x == c - 1:
                    break
            else:
                break
        else:
            return c


def rsa_key():
    """A 2048-bit RSA key as (n, d), e = 65537."""
    while True:
        p, q = prime(1024), prime(1024)
        try:
            return p * q, pow(65537, -1, (p - 1) * (q - 1))
        except ValueError:
            continue


def sign(claims, key, kid="k1", alg="RS256"):
    """A JWT of `claims` signed RS256 with `key` (n, d)."""
    n, d = key
    k = (n.bit_length() + 7) // 8
    h = b64u(json.dumps({"alg": alg, "kid": kid}).encode())
    b = b64u(json.dumps(claims).encode())
    info = SHA256_INFO + hashlib.sha256(f"{h}.{b}".encode()).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(info) - 3) + b"\x00" + info
    return f"{h}.{b}.{b64u(pow(int.from_bytes(em, 'big'), d, n).to_bytes(k, 'big'))}"


def jwks(key, kid="k1"):
    n = key[0]
    return {"keys": [{"kty": "RSA", "kid": kid, "use": "sig", "alg": "RS256", "e": "AQAB",
                      "n": b64u(n.to_bytes((n.bit_length() + 7) // 8, "big"))}]}


class FakeApple:
    def __init__(self, sub):
        self.key, self.kid, self.sub, self.lock = rsa_key(), "fake-" + secrets.token_hex(4), sub, threading.Lock()

    def token(self, aud, nonce=None):
        t = int(time.time())
        with self.lock:
            sub = self.sub
        c = {"iss": ISSUER, "aud": aud, "exp": t + 600, "iat": t, "sub": sub, "auth_time": t, "nonce_supported": True}
        if nonce is not None:
            c["nonce"] = nonce
        return sign(c, self.key, self.kid)

    def handler(apple):
        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):  # quiet: queries carry the relay's state and nonce
                pass

            def send(self, status, body, ctype="application/json"):
                if not isinstance(body, bytes):
                    body = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)

            def body(self):
                try:
                    n = int(self.headers.get("Content-Length") or 0)
                    v = json.loads(self.rfile.read(n)) if 0 < n <= 65536 else None
                    return v if isinstance(v, dict) else None
                except ValueError:
                    return None

            def do_GET(self):
                url = urllib.parse.urlsplit(self.path)
                q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
                if url.path == "/auth/keys":
                    return self.send(200, jwks(apple.key, apple.kid))
                if url.path != "/auth/authorize":
                    return self.send(404, {"error": "not_found"})
                to = q.get("redirect_uri", "")
                if not q.get("client_id") or urllib.parse.urlsplit(to).scheme not in ("http", "https"):
                    return self.send(400, {"error": "invalid_request"})
                if q.get("response_mode") != "form_post":
                    return self.send(400, {"error": "unsupported_response_mode"})
                fields = {"state": q.get("state", ""), "code": "c" + secrets.token_hex(16),
                          "id_token": apple.token(q["client_id"], q.get("nonce"))}
                inputs = "".join(f'<input type="hidden" name="{k}" value="{html.escape(v)}">' for k, v in fields.items())
                page = ('<!doctype html><html><head><meta charset="utf-8"><title>Sign in with Apple</title></head>'
                        '<body onload="document.forms[0].submit()">'
                        f'<form method="post" action="{html.escape(to)}">{inputs}'
                        '<noscript><button type="submit">Continue</button></noscript></form></body></html>')
                self.send(200, page.encode(), "text/html; charset=utf-8")

            def do_POST(self):
                b = self.body()
                if self.path == "/sign":
                    if not b or not isinstance(b.get("aud"), str) or not b["aud"] or not isinstance(b.get("nonce", ""), str):
                        return self.send(400, {"error": "aud (and nonce) as strings"})
                    return self.send(200, {"idToken": apple.token(b["aud"], b.get("nonce"))})
                if self.path == "/subject":
                    if not b or not isinstance(b.get("sub"), str) or not b["sub"]:
                        return self.send(400, {"error": "sub as a string"})
                    with apple.lock:
                        apple.sub = b["sub"]
                    return self.send(200, {"sub": b["sub"]})
                self.send(404, {"error": "not_found"})

        return Handler

    def server(self, bind, port):
        srv = ThreadingHTTPServer((bind, port), self.handler())
        srv.daemon_threads = True
        return srv


def main():
    ap = argparse.ArgumentParser(description="Apple's sign-in, played on this machine.")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--sub", default="001234.f4c3a991e0c14cbd9c8e0f8f0a2b3c4d.1217", help="who signs in at first")
    ap.add_argument("--bind", default="127.0.0.1", help="0.0.0.0 to be reachable from the same network")
    a = ap.parse_args()
    srv = FakeApple(a.sub).server(a.bind, a.port)
    print(f"fake apple on http://{a.bind}:{srv.server_port}/", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
