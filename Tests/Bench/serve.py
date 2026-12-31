"""Stands in for a few websites on this Mac, for the bench tests. Usage: serve.py <certificate> <key>; prints its port."""
import http.server, pathlib, ssl, sys

HERE = pathlib.Path(__file__).parent

class Sites(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        host = self.headers.get("Host", "").split(":")[0]
        if host == "www.google.com" and self.path.startswith("/search"): name = "results.html"
        elif host in ("docs.new", "doc.new") or host == "docs.google.com" and self.path.startswith("/document/"): name = "document.html"
        elif host == "search.brave.com": name = "results2.html"
        elif host == "music.test": name = "menu.html"
        elif host == "paint.test": name = "paint.html"
        else: name = None
        body = (HERE / name).read_bytes() if name else f"<title>Site {host}{self.path}</title><h1>{host}</h1><p><a href='https://opened.test/' target='_blank'>Switch accounts</a>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *_): pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Sites)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1], sys.argv[2])
server.socket = context.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
