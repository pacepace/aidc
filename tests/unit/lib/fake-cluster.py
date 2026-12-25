#!/usr/bin/env python3
"""kubectl for tests/unit/test-k8s-user-move.sh: a cluster in one JSON file ($T/cluster.json), whose
volumes are folders ($T/vol/<name>). It does what `aidc user move` asks of a cluster and refuses the
rest. Binding, a claim's deletion and a reclaim policy behave as the real ones do, since they are
what the move's safety rests on: a volume whose policy is Delete loses its data with its claim.

STEP_KILL=<n> kills the caller's whole process group before the n-th change; STEP_FAIL=<n> refuses it.
"""
import fcntl, json, os, re, shutil, signal, subprocess, sys

T = os.environ["T"]
NS = "aidc-u-alice"
args = sys.argv[1:]
opts = {}
words = []
i = 0
while i < len(args):
    a = args[i]
    if a in ("-n", "-o", "-p", "-f", "-l", "--context", "--kubeconfig"):
        opts[a] = args[i + 1]; i += 2
    elif a.startswith("--") and "=" in a:
        k, v = a.split("=", 1); opts[k] = v; i += 1
    elif a.startswith("-"):
        opts[a] = "1"; i += 1
    else:
        words.append(a); i += 1
lock = open(f"{T}/lock", "w"); fcntl.flock(lock, fcntl.LOCK_EX)
db = json.load(open(f"{T}/cluster.json"))
log = open(f"{T}/log", "a"); log.write(" ".join(args)[:300] + "\n")

def save():
    json.dump(db, open(f"{T}/cluster.new", "w"), indent=1); os.replace(f"{T}/cluster.new", f"{T}/cluster.json")
def die(m): print(m, file=sys.stderr); sys.exit(1)
def changing():
    n = db["changes"] = db.get("changes", 0) + 1; save()
    if str(n) == os.environ.get("STEP_KILL"): os.killpg(os.getpgid(0), signal.SIGKILL)
    if str(n) == os.environ.get("STEP_FAIL"): die("the cluster says no")
def merge(a, b):
    for k, v in b.items():
        if v is None: a.pop(k, None)
        elif isinstance(v, dict): a[k] = merge(a.get(k) or {}, v)
        else: a[k] = v
    return a
KINDS = {"pvc": "pvc", "pv": "pv", "pod": "pod", "pods": "pod", "deployment": "deployment", "statefulset": "statefulset",
         "storageclass": "storageclass", "namespace": "namespace", "configmap": "configmap", "runtimeclass": "runtimeclass"}
def show(o):
    out = opts.get("-o", "")
    if out == "json": print(json.dumps(o))
    elif out == "name": print("x/" + o["metadata"]["name"])
    elif out.startswith("jsonpath="):
        def value(m):
            cur = o
            for part in re.findall(r"[^.\\]+", m.group(1)): cur = cur.get(part) if isinstance(cur, dict) else None
            return "" if cur is None else str(cur)
        sys.stdout.write(re.sub(r"\{([^}]*)\}", value, out[len("jsonpath="):]))   # what is between them stays
    else: print(o["metadata"]["name"])
def drop_volume_if_free(name):
    v = db["pv"].get(name)
    if v and v["status"]["phase"] == "Released" and v["spec"]["persistentVolumeReclaimPolicy"] == "Delete":
        del db["pv"][name]; shutil.rmtree(f"{T}/vol/{name}", ignore_errors=True)
def bind(claim):
    c = db["pvc"][claim]
    if c["status"]["phase"] == "Bound": return
    want = c["spec"].get("volumeName")
    if want:
        v = db["pv"][want]; ref = v["spec"].get("claimRef") or {}
        # As the cluster does: a volume smaller than what is asked for is not given.
        if int(v["spec"]["capacity"]["storage"][:-2]) < int(c["spec"]["resources"]["requests"]["storage"][:-2]): return
        if v["status"]["phase"] != "Available" and (ref.get("name") != claim or ref.get("uid")): return
    else:
        db["n"] = db.get("n", 0) + 1; want = f"pvc-new-{db['n']}"
        cls = db["storageclass"][c["spec"]["storageClassName"]]
        os.makedirs(f"{T}/vol/{want}")
        db["pv"][want] = {"metadata": {"name": want}, "spec": {"persistentVolumeReclaimPolicy": cls["reclaimPolicy"], "capacity": dict(c["spec"]["resources"]["requests"]),
                          "storageClassName": cls["metadata"]["name"]}, "status": {}}
        c["spec"]["volumeName"] = want
    db["n"] = db.get("n", 0) + 1
    db["pv"][want]["spec"]["claimRef"] = {"namespace": NS, "name": claim, "uid": f"u{db['n']}"}
    db["pv"][want]["status"]["phase"] = "Bound"; c["status"]["phase"] = "Bound"

verb, words = words[0], words[1:]
if verb == "auth": sys.exit(1 if os.path.exists(f"{T}/no-admin") else 0)
if verb == "logs": print(db.get("podlog", "")); sys.exit(0)
if verb == "config": sys.exit(0)
if verb == "get" and words[0] == "deployments,statefulsets":
    print(json.dumps({"items": [dict(o, kind=k.capitalize() if k == "deployment" else "StatefulSet") for k in ("deployment", "statefulset") for o in db[k].values()]})); sys.exit(0)
kind = KINDS.get(words[0].split("/")[0]) if words else None
names = words[1:] if words and "/" not in words[0] else [w.split("/")[1] for w in words]
if verb == "get":
    if names:
        o = db[kind].get(names[0])
        if o: show(o)
        elif "--ignore-not-found" not in opts: die(f'Error from server (NotFound): "{names[0]}" not found')
    else: print(json.dumps({"items": list(db[kind].values())}))
elif verb == "patch":
    changing(); o = db[kind].get(names[0]) or die("not found"); p = json.loads(opts["-p"])
    if opts.get("--type") == "json":
        for op in p:
            assert op["path"] == "/spec/claimRef"; o["spec"]["claimRef"] = op["value"]; o["status"]["phase"] = "Available"
    elif opts.get("--type") == "strategic": o.setdefault("patches", []).append(p)
    else:
        if kind == "pvc" and "resources" in p.get("spec", {}) and o["status"]["phase"] != "Bound": die("Forbidden: only bound claims can be resized")
        merge(o, p)
        if kind == "pv": drop_volume_if_free(names[0])
        if kind == "pvc" and o["spec"].get("volumeName"): db["pv"][o["spec"]["volumeName"]]["spec"]["capacity"] = dict(o["spec"]["resources"]["requests"])
        if kind in ("deployment", "statefulset") and "replicas" in p.get("spec", {}): db["pod"] = {k: v for k, v in db["pod"].items() if v.get("of") != names[0]} if not o["spec"]["replicas"] else db["pod"]
    save()
elif verb == "label":
    changing(); k, v = names[1].split("=") if len(names) > 1 else words[2].split("="); db["namespace"][names[0]]["metadata"].setdefault("labels", {})[k] = v; save()
elif verb == "delete":
    if not any(n in db[kind] for n in names): sys.exit(0)
    changing()
    for n in names:
        o = db[kind].pop(n, None)
        if o and kind == "pvc" and o["spec"].get("volumeName"):
            db["pv"][o["spec"]["volumeName"]]["status"]["phase"] = "Released"; drop_volume_if_free(o["spec"]["volumeName"])
    save()
elif verb == "create":
    doc = json.load(sys.stdin); changing(); name = doc["metadata"]["name"]
    if doc["kind"] == "PersistentVolumeClaim":
        if name in db["pvc"]: die("already exists")
        doc["status"] = {"phase": "Pending"}; db["pvc"][name] = doc
        if doc["spec"].get("volumeName"): bind(name)
        save()
    else:
        assert any(v.get("of") for v in db["pod"].values()) is False, "copying while something runs"
        m = f"{T}/m"; shutil.rmtree(m, ignore_errors=True)
        vols = {v["name"]: v["persistentVolumeClaim"]["claimName"] for v in doc["spec"]["volumes"]}
        for vm in doc["spec"]["containers"][0]["volumeMounts"]:
            c = vols[vm["name"]]; bind(c); at = T + vm["mountPath"]; os.makedirs(os.path.dirname(at), exist_ok=True)
            os.symlink(f"{T}/vol/{db['pvc'][c]['spec']['volumeName']}", at)
        r = subprocess.run(["bash", os.environ["COPY"], m], capture_output=True, text=True)
        db["podlog"] = r.stdout + r.stderr; doc["status"] = {"phase": "Failed" if r.returncode or os.path.exists(f"{T}/copy-fails") else "Succeeded"}
        db["pod"][name] = doc; save()
elif verb == "wait":
    if os.environ.get("TERM_AT_STOP") and kind == "pod": os.killpg(os.getpgid(0), signal.SIGTERM)
    if kind == "pvc" and db["pvc"].get(names[0], {}).get("status", {}).get("phase") != "Bound": die("timed out")
    if kind == "pv" and opts.get("--for") == "delete":
        if names[0] in db["pv"]: die("timed out")
else: die(f"fake kubectl: not known here: {args}")
