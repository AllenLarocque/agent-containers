"""A tiny Zotero Web API + WebDAV server on 127.0.0.1, for tests of zotero-papers and zotero-mcp. Prints its port.
Library: 120 items (so it takes two pages). AAAA0000: one good PDF. AAAA0001: its file is missing from WebDAV. AAAA0002: the file is
no PDF. AAAA0003: a linked file only. AAAA0004: a note. AAAA0010: a damaged zip.
AAAA0011: a file cut short. AAAA0006 also has a second PDF, listed first, whose file is missing. The rest: no file, except AAAA0005 to AAAA0009 (good PDFs). With /broken/ for /dav/, WebDAV answers 500.
Every request that is not a GET, and every request without the right login, is refused; --log FILE records method and path."""
import base64, hashlib, io, json, sys, zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

LOG = sys.argv[sys.argv.index("--log") + 1] if "--log" in sys.argv else None
PDF = b"%PDF-1.4\n%fake\n%%EOF\n"
AUTH = "Basic " + base64.b64encode(b"me:webdav-pass").decode()
GOOD = (0, 5, 6, 7, 8, 9)


def item(n):
    d = {"key": f"AAAA{n:04d}", "version": 1, "itemType": "journalArticle", "title": f"Paper {n}\twith a tab", "date": f"{1990 + n % 30}-05-01",
         "creators": [{"creatorType": "author", "firstName": "A", "lastName": f"Name{n}"}, {"creatorType": "author", "name": "A Group"}],
         "DOI": f"10.1/{n}", "publicationTitle": "J", "tags": [{"tag": "fire"}] if n in GOOD[:2] else [], "collections": ["CCCC0002"] if n == 5 else [],
         "dateAdded": f"2020-01-01T00:{n // 60:02d}:{n % 60:02d}Z", "dateModified": "2021-01-01T00:00:00Z"}
    if n == 4:
        d = {"key": "AAAA0004", "version": 1, "itemType": "note", "note": "<p>PRIVATE NOTE TEXT</p>", "tags": [], "collections": [],
             "dateAdded": "2020-01-01T00:00:04Z", "dateModified": "2021-01-01T00:00:00Z"}
    return {"key": d["key"], "version": 1, "meta": {}, "data": d}


def attachment(n):
    mode = "linked_file" if n == 3 else "imported_file"
    d = {"key": f"BBBB{n:04d}", "version": 1, "itemType": "attachment", "parentItem": f"AAAA{n % 100:04d}", "title": "PDF", "filename": f"p{n}.pdf",
         "linkMode": mode, "contentType": "application/pdf", "md5": hashlib.md5(PDF).hexdigest(), "tags": []}
    return {"key": d["key"], "version": 1, "meta": {}, "data": d}


ITEMS = [item(n) for n in range(120)]
ATTACHMENTS = [attachment(n) for n in (0, 1, 2, 3, 5, 106, 6, 7, 8, 9, 10, 11)]
COLLECTIONS = [{"key": "CCCC0001", "version": 1, "data": {"key": "CCCC0001", "name": "Forest", "parentCollection": False}},
               {"key": "CCCC0002", "version": 1, "data": {"key": "CCCC0002", "name": "Fire", "parentCollection": "CCCC0001"}}]


class Handler(BaseHTTPRequestHandler):
    def send(self, code, body=b"", kind="application/json", **headers):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), str(v))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        url = urlparse(self.path)
        if LOG:
            with open(LOG, "a") as f:
                f.write(f"{self.command} {url.path}\n")
        if self.command != "GET":
            return self.send(403, b"Write access denied", "text/plain")
        if url.path.startswith("/broken/"):
            return self.send(500, b"no", "text/plain")
        if url.path.startswith("/dav/zotero/"):
            if self.headers.get("Authorization") != AUTH:
                return self.send(401, b"no", "text/plain")
            n = url.path.removeprefix("/dav/zotero/BBBB").removesuffix(".zip")
            if not n.isdigit() or int(n) not in (*GOOD, 2, 10, 11):
                return self.send(404, b"no", "text/plain")
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr(f"p{int(n)}.pdf", {2: b"<html>sign in</html>", 11: PDF[:12]}.get(int(n), PDF))
            body = buf.getvalue()
            return self.send(200, body.replace(b"%fake", b"%fxke") if int(n) == 10 else body, "application/zip")
        if "test-key" not in (self.headers.get("Authorization") or "") + (self.headers.get("Zotero-API-Key") or ""):
            return self.send(403, b"Forbidden", "text/plain")
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        lists = {"/users/1/items/top": ITEMS, "/users/1/collections": COLLECTIONS,
                 "/users/1/items": ATTACHMENTS if q.get("itemType") == "attachment" else ITEMS + ATTACHMENTS}
        if url.path not in lists:
            return self.send(404, b"Not found", "text/plain")
        found, start, limit = lists[url.path], int(q.get("start", 0)), int(q.get("limit", 25))
        self.send(200, json.dumps(found[start:start + limit]).encode(), Total_Results=len(found), Last_Modified_Version=1)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = handle_any

    def log_message(self, *a):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
