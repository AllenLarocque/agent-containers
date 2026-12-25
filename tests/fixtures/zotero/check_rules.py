"""How zotero-papers decides that two papers, titles, names or values are the same. Usage: check_rules.py <zotero-papers>"""
import importlib.machinery
import importlib.util
import sys

sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("zp", sys.argv[1])
z = importlib.util.module_from_spec(importlib.util.spec_from_loader("zp", loader))
loader.exec_module(z)
bad = []
A=z.alike


def T(x, why):
    print("ok  " if x else "BAD ", why)
    if not x:
        bad.append(why)



T(not A("A diversity of beta diversities: straightening up a concept gone awry. Part 1. Defining","A diversity of beta diversities: straightening up a concept gone awry. Part 2. Quantifying"),"part 1/2")
T(not A("Fire and forests Part I","Fire and forests Part II"),"I/II"); T(A("SOME FOLISOLS IN VANCOUVER","Some folisols in Vancouver"),"caps")
T(A("Fire regimes of the boreal","Fire regimes of the boreal: a review"),"subtitle"); T(A("Évaluation des forêts boréales","Evaluation des forets boreales"),"accents")
T(A("Nitrogen uptake by <i>Thuja</i> plicata","Nitrogen uptake by Thuja plicata"),"html"); T(not A("Status of BC forests 2001","Status of BC forests 2002"),"annual"); T(A("Modeling of carbon","Modelling of carbon"),"spelling")
T(not A("Growth of white spruce in Yukon","Growth of black spruce in Yukon"), "white/black spruce"); T(A("Growth of spruce in Yukon", "The growth of spruce in the Yukon", loose=True), "loose: extra words")
L=z.Library({},[])
L.add("K1","","State of the Forests","2001",[{"lastName":"Lee"}]); L.add("K2","10.1/x","Boreal fire ecology of Canada","2005",[]); L.add("K3","","Fire regimes: a review of the boreal","2010",[])
for r,want in [(dict(title="State of the Forests",year="2002"),"look"),(dict(title="State of the Forests",year="2001",authors="Lee, A"),"K1"),(dict(title="State of the Forests",year="2001",authors="Ng, A"),"look"),(dict(title="State of the Forests",year=""),"look"),
  (dict(title="Soil paper",doi="10.1/X"),"look"),(dict(title="Boreal fire ecology of Canada",doi="https://doi.org/10.1/X"),"K2"),(dict(title="Fire regimes: a review of the boreal forest",year="2010"),"look"),(dict(title="Other thing",year="2010"),"none"),(dict(title="Boreal fire ecology of Canada",doi="10.9/other",year="2005"),"look")]:
    k,why=L.find(r); T((k or ("look" if why else "none"))==want,f"{r} -> {k} {why}")
c=lambda l,f="":{"creatorType":"author","lastName":l,"firstName":f}
O=lambda m,t:z.names_out(z.better_authors(m,t))
T(O([c("Smyth","John Robert"),c("Goncalves","Ana")],[c("Smith","J."),c("Gonçalves","A.")])=="Smith, J.; Goncalves, Ana","keep ours by position")
T(O([c("Lee","Alice"),c("Ng","Brian")],[c("Ng","B."),c("Lee","A.")])=="Ng, Brian; Lee, Alice","another order")
T(O([c("Sorensen","P")],[c("Sørensen","P.")])=="Sorensen, P","ø"); T(O([c("Smith","Alice")],[c("Smith","Brian")])=="Smith, Brian","other first"); T(O([c("Lee","")],[c("Lee","Ann")])=="Lee, Ann","empty first")
sm=lambda f,a,b,cr={}:z.same(f,a,b,cr)
T(sm("pages","123-45","123-145"),"short end"); T(not sm("pages","123-189","123-145"),"other end"); T(sm("pages","e12","e12-e20"),"no end"); T(sm("publicationTitle","Forest Ecol","X",{"container-title":["X","Forest Ecol"]}),"alias")
for v in ["n/a-n/a","no-no","0","ahead-of-print","n/a","00","null"]: T(z.PLACEHOLDER.fullmatch(v),"placeholder "+v)
for v in ["10","no. 3","1-9","e100","12-13","S1"]: T(not z.PLACEHOLDER.fullmatch(v),"real "+v)
record = {"type": "odd", "title": ["A report"], "issued": {"date-parts": [[2020, 3]]}, "created": {"date-parts": [[2024]]}}
T(z.iso(z.crossref_years(record)[0]) == "2020-03", "issued, not created")
# the item changed in Zotero while we wrote: ours arrived, or somebody else's did
import json, pathlib, tempfile
for theirs, want in (("2", ["1"]), ("9", [])):
    z.META = pathlib.Path(tempfile.mkdtemp()); z.connect = lambda: None
    def fake(_zot, keys, change, before, theirs=theirs):
        change("K", {"volume": "1"}); before(); did = change("K", {"volume": theirs})
        return ({"K": did} if did else {}), {}
    z.edit_items = fake; undo = z.META / "undo.json"
    z.apply_edits({"K": [("volume", lambda d: d["volume"] == "1", lambda d: d.update(volume="2"))]}, "applied", undo)
    T([r["old"] for r in json.loads(undo.read_text())] == want, f"undo when Zotero has {theirs} now")
sys.exit(len(bad))
