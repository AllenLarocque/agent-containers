"""A tiny Zotero Web API + WebDAV server on 127.0.0.1, for tests of zotero-papers and zotero-mcp. Prints its port.
Library: 120 items (so it takes two pages). AAAA0000: one good PDF. AAAA0001: its file is missing from WebDAV. AAAA0002: the file is
no PDF. AAAA0003: a linked file only. AAAA0004: a note. AAAA0010: a damaged zip.
AAAA0011: a file cut short. AAAA0006 also has a second PDF, listed first, whose file is missing. The rest: no file, except AAAA0005 to AAAA0009 (good PDFs). With /broken/ for /dav/, WebDAV answers 500.
Every request that is not a GET, and every request without the right login, is refused; --log FILE records method and path.
With --writable, items and collections can be created and changed, and files uploaded; /crossref/works stands in for Crossref."""
import base64, hashlib, io, itertools, json, re, sys, zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

LOG = sys.argv[sys.argv.index("--log") + 1] if "--log" in sys.argv else None
PDF = b"%PDF-1.4\n%fake\n%%EOF\n"
AUTH = "Basic " + base64.b64encode(b"me:webdav-pass").decode()
GOOD = (0, 5, 6, 7, 8, 9)


def whole(d):
    return {"key": d["key"], "version": 1, "library": {}, "links": {}, "meta": {}, "data": d}


def item(n):
    d = {"key": f"AAAA{n:04d}", "version": 1, "itemType": "journalArticle", "title": f"Paper {n}\twith a tab", "date": f"{1990 + n % 30}-05-01",
         "creators": [{"creatorType": "author", "firstName": "A", "lastName": f"Name{n}"}, {"creatorType": "author", "name": "A Group"}],
         "DOI": f"10.1/{n}", "publicationTitle": "J", "tags": [{"tag": "fire"}] if n in GOOD[:2] else [], "collections": ["CCCC0002"] if n == 5 else [],
         "dateAdded": f"2020-01-01T00:{n // 60:02d}:{n % 60:02d}Z", "dateModified": "2021-01-01T00:00:00Z"}
    if n == 4:
        d = {"key": "AAAA0004", "version": 1, "itemType": "note", "note": "<p>PRIVATE NOTE TEXT</p>", "tags": [], "collections": [],
             "dateAdded": "2020-01-01T00:00:04Z", "dateModified": "2021-01-01T00:00:00Z"}
    return whole(d)


def attachment(n):
    mode = "linked_file" if n == 3 else "imported_file"
    d = {"key": f"BBBB{n:04d}", "version": 1, "itemType": "attachment", "parentItem": f"AAAA{n % 100:04d}", "title": "PDF", "filename": f"p{n}.pdf",
         "linkMode": mode, "contentType": "application/pdf", "md5": hashlib.md5(PDF).hexdigest(), "tags": []}
    return whole(d)


ITEMS = [item(n) for n in range(120)]
ATTACHMENTS = [attachment(n) for n in (0, 1, 2, 3, 5, 106, 6, 7, 8, 9, 10, 11)]
COLLECTIONS = [{"key": "CCCC0001", "version": 1, "data": {"key": "CCCC0001", "name": "Forest", "parentCollection": False}},
               {"key": "CCCC0002", "version": 1, "data": {"key": "CCCC0002", "name": "Fire", "parentCollection": "CCCC0001"}}]

WRITABLE = "--writable" in sys.argv
STORE, SERIAL, REFUSE = {}, itertools.count(1), iter([1] * 4)   # the uploaded files; new keys; how often HALF.pdf fails
CREATOR = [{"creatorType": "author", "firstName": "", "lastName": ""}]
FIELDS = {"journalArticle": ["title", "creators", "abstractNote", "publicationTitle", "volume", "issue", "pages", "date", "DOI", "ISSN", "url", "extra"],
          "report": ["title", "creators", "abstractNote", "institution", "date", "url", "extra"],
          "attachment": ["title", "filename", "contentType", "md5", "mtime", "linkMode", "parentItem"]}


def record(doi, title, authors, year, **more):   # as Crossref answers
    return {"DOI": doi, "type": "journal-article", "title": [title], "author": [{"family": f, "given": g} for f, g in authors],
            "published": {"date-parts": [[year, 5]]}, "container-title": ["Journal of Tests"], "volume": "7", "page": "1-9", **more}


CROSSREF = [record("10.1/5", "Paper 5 with a tab", [("Name5", "A")], 1995, issue="2"), record("10.1/6", "Something else entirely", [("Other", "O")], 1996),
            record("10.5/new", "A new paper about trees", [("Pine", "P."), ("Oak", "O.")], 2020), record("10.5/wrong", "On quite another subject", [("X", "Y")], 2001),
            record("10.5/found", "A paper that has lost its DOI", [("Lost", "L")], 2011)]
if WRITABLE:   # as real items have them: every field of the type; 7 has no DOI, and one it could get
    for i in ITEMS:
        if i["data"]["itemType"] == "journalArticle":
            for f in FIELDS["journalArticle"]:
                i["data"].setdefault(f, "")
    ITEMS[7]["data"].update(DOI="", title="A paper that has lost its DOI", date="2011", creators=[{"creatorType": "author", "firstName": "L", "lastName": "Lost"}])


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
        if WRITABLE and (url.path.startswith("/crossref/") or self.command != "GET" or re.search(r"/items/(new|[A-Z0-9]{8})|/itemFields|itemKey=", self.path)
                         or url.path.removeprefix("/dav/zotero/") in STORE):
            return self.handle_write(url, {k: v[0] for k, v in parse_qs(url.query).items()})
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

    def handle_write(self, url, q):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if url.path.startswith("/crossref/"):
            want = [d.removeprefix("doi:") for d in q.get("filter", "").split(",")]
            words = q.get("query.bibliographic")
            found = [r for r in CROSSREF if (r["title"][0] in words if words else r["DOI"] in want)]
            return self.send(200, json.dumps({"message": {"items": found}}).encode())
        if url.path.startswith("/dav/zotero/"):
            if self.headers.get("Authorization") != AUTH:
                return self.send(401, b"no", "text/plain")
            name = url.path.removeprefix("/dav/zotero/")
            if self.command == "PUT":
                STORE[name] = body
                return self.send(201)
            return self.send(200, STORE[name], "application/zip")
        if "test-key" not in (self.headers.get("Authorization") or "") + (self.headers.get("Zotero-API-Key") or ""):
            return self.send(403, b"Forbidden", "text/plain")
        everything = {i["key"]: i for i in ITEMS + ATTACHMENTS}
        if url.path == "/itemFields":
            return self.send(200, json.dumps([{"field": f, "localized": f} for f in sorted(set(sum(FIELDS.values(), [])))]).encode())
        if url.path == "/items/new":
            t = {"itemType": q["itemType"], "tags": [], "collections": [], "relations": {}, **{f: "" for f in FIELDS[q["itemType"]]}}
            if "creators" in t:
                t["creators"] = CREATOR
            if q.get("linkMode"):
                t["linkMode"] = q["linkMode"]
            return self.send(200, json.dumps(t).encode())
        if "itemKey" in q:
            found = [everything[k] for k in q["itemKey"].split(",") if k in everything][int(q.get("start", 0)):]
            return self.send(200, json.dumps(found).encode(), Total_Results=len(found))
        one = re.fullmatch(r"/users/1/items/([A-Z0-9]{8})", url.path)
        if one and self.command == "GET":
            return self.send(200, json.dumps(everything[one.group(1)]).encode()) if one.group(1) in everything else self.send(404, b"no", "text/plain")
        if self.command not in ("POST", "PATCH") or "test-key-ro" in str(self.headers):   # nothing may be deleted; -ro: a key that can only read
            return self.send(403, b"Write access denied", "text/plain")
        sent = json.loads(body)
        answer = {"success": {}, "successVersions": {}, "unchanged": {}, "failed": {}}
        for n, d in enumerate(sent if isinstance(sent, list) else [sent]):
            key = d.get("key") or (one and one.group(1))
            if url.path == "/users/1/collections":
                key = f"NEWC{next(SERIAL):04d}"
                COLLECTIONS.append({"key": key, "version": 1, "data": {"key": key, "name": d["name"], "parentCollection": d["parentCollection"]}})
            elif key in everything and d.get("filename") == "HALF.pdf" and d.get("md5") and next(REFUSE, None):
                return self.send(500, b"no", "text/plain")   # the checksum of this file is refused at first
            elif key in everything:
                everything[key]["data"].update(d)
                everything[key]["version"] = everything[key]["data"]["version"] = everything[key]["version"] + 1
            else:
                key = f"NEWI{next(SERIAL):04d}"
                (ATTACHMENTS if d["itemType"] == "attachment" else ITEMS).append(
                    whole({**d, "key": key, "version": 1, "dateAdded": "2026-01-01T00:00:00Z", "dateModified": "2026-01-01T00:00:00Z"}))
            answer["success"][str(n)], answer["successVersions"][str(n)] = key, 1
        return self.send(204) if one else self.send(200, json.dumps(answer).encode())

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = handle_any

    def log_message(self, *a):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
