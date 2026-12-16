"""Run the relay's queue operations against an iCloud inbox on this Mac, without a network listener."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import time

here = Path(__file__).resolve().parent
module = here / "relay.py"
if not module.exists():
    module = here.parent / "relay/relay.py"
spec = importlib.util.spec_from_file_location("queue_core", module)
core = importlib.util.module_from_spec(spec)
spec.loader.exec_module(core)

class Queue(core.Handler):
    def __init__(self, root):
        self.root = root
        self.jobs = os.path.join(root, "jobs")
        self.worker = os.path.join(root, "worker.json")
        self.device = "legacy"  # local work has already passed the paired bridge
        self.answer = None

    def reply(self, code, body=None):
        self.answer = (code, body)

    def archive(self, jid):
        folder = Path(self.jobs) / jid
        status = core.read_json(str(folder / "status.json"), {})
        if status.get("state") not in core.FINAL:
            return
        receipts = Path(self.root) / "receipts"
        receipts.mkdir(mode=0o700, exist_ok=True)
        core.write_json(str(receipts / (jid + ".json")), status)
        shutil.rmtree(folder)

    def claim_ready(self, capabilities):
        previous = core.read_json(self.worker, {}).get("seen", 0)
        core.expire_jobs(self.root, previous)
        core.write_json(self.worker, {"seen": time.time(), "capabilities": capabilities})
        for entry in os.scandir(self.jobs):
            if not core.ID_RE.fullmatch(entry.name):
                continue
            folder = Path(entry.path)
            status_file = str(folder / "status.json")
            status = core.read_json(status_file, {})
            if status.get("state") in core.FINAL:
                self.archive(entry.name)
                continue
            if status.get("state") != "uploading":
                continue
            try:
                for media in (folder / "files").iterdir():
                    with media.open("rb") as f:
                        head = f.read(12)
                    size = media.stat().st_size
                    if media.suffix == ".jpg":
                        valid = head.startswith(b"\xff\xd8") and size <= core.MAX_FILE
                    else:
                        limit = core.MAX_LIVE if media.suffix == ".mov" else core.MAX_VIDEO_TOTAL
                        valid = head[4:8] == b"ftyp" and 13 <= size <= limit
                    if not valid:
                        raise ValueError("invalid media")
                self.submit(entry.name, core.read_json(str(folder / "incoming.json")))
                code, result = self.answer
            except (TypeError, ValueError, AttributeError, KeyError):
                code, result = 400, {"error": "发布稿内容有误"}
            if code != 200:
                message = result.get("error", "发布机没有收下这条发布稿")
                status.update(state="failed", platforms={p: {"state": "failed", "message": message}
                                                        for p in status["platforms"]})
                core.write_json(status_file, status)
        self.claim(capabilities)

root, operation = sys.argv[1:3]
with open(os.path.join(root, ".lock"), "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    queue = Queue(root)
    args = json.load(sys.stdin)
    if operation == "claim":
        queue.claim_ready(args["can"])
    elif operation == "status" and core.ID_RE.fullmatch(args["id"]):
        queue.update(args["id"], args["status"])
        if queue.answer[0] == 200:
            queue.archive(args["id"])
    else:
        raise ValueError("unknown queue operation")
    print(json.dumps(queue.answer))
