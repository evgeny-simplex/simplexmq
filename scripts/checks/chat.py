import asyncio
import hashlib
import json
import os
import sys

import websockets


def log(*args):
    print(*args, flush=True)


class Chat:
    def __init__(self, name, port):
        self.name = name
        self.port = port
        self.n = 0
        self.pending = {}
        self.events = asyncio.Queue()

    async def start(self):
        for _ in range(120):
            try:
                self.ws = await websockets.connect(f"ws://127.0.0.1:{self.port}", max_size=None)
                break
            except (OSError, websockets.exceptions.WebSocketException):
                await asyncio.sleep(1)
        else:
            raise RuntimeError(f"{self.name}: no chat server on port {self.port}")
        self.reader_task = asyncio.create_task(self.reader())

    async def reader(self):
        async for raw in self.ws:
            msg = json.loads(raw)
            resp = msg["resp"]
            log(f"{self.name} <", json.dumps(msg)[:2000])
            corr = msg.get("corrId")
            if corr is not None and corr in self.pending:
                self.pending.pop(corr).set_result(resp)
            else:
                await self.events.put(resp)

    async def cmd(self, command, expected):
        self.n += 1
        corr = str(self.n)
        fut = asyncio.get_running_loop().create_future()
        self.pending[corr] = fut
        log(f"{self.name} >", command[:500])
        await self.ws.send(json.dumps({"corrId": corr, "cmd": command}))
        resp = await asyncio.wait_for(fut, 60)
        if resp.get("type") != expected:
            raise RuntimeError(f"{self.name}: {command[:100]}: expected {expected}, got {json.dumps(resp)[:2000]}")
        return resp

    async def event(self, predicate, timeout=90):
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise RuntimeError(f"{self.name}: event not received in {timeout} s")
            ev = await asyncio.wait_for(self.events.get(), remaining)
            if ev.get("type") in ("chatError", "chatCmdError"):
                log(f"{self.name}: error event", json.dumps(ev)[:2000])
            if predicate(ev):
                return ev


def texts(ev):
    if ev.get("type") != "newChatItems":
        return []
    return [ci["chatItem"]["content"].get("msgContent", {}).get("text") for ci in ev["chatItems"]]


def file_ids(ev):
    if ev.get("type") != "newChatItems":
        return []
    return [ci["chatItem"]["file"]["fileId"] for ci in ev["chatItems"] if ci["chatItem"].get("file")]


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


async def send_text(sender, contact_id, text, receiver):
    msg = [{"msgContent": {"type": "text", "text": text}, "mentions": {}}]
    await sender.cmd(f"/_send @{contact_id} json {json.dumps(msg)}", "newChatItems")
    await receiver.event(lambda ev: text in texts(ev))
    log(f"{receiver.name} received: {text}")


async def main():
    alice_port, bob_port, work = sys.argv[1], sys.argv[2], sys.argv[3]
    alice = Chat("alice", alice_port)
    bob = Chat("bob", bob_port)
    await alice.start()
    await bob.start()

    inv = await alice.cmd("/_connect 1", "invitation")
    link = inv["connLinkInvitation"]["connFullLink"]
    await bob.cmd(f"/_connect 1 {link}", "sentConfirmation")
    alice_contact = await alice.event(lambda ev: ev.get("type") == "contactConnected")
    bob_contact = await bob.event(lambda ev: ev.get("type") == "contactConnected")
    bob_id = alice_contact["contact"]["contactId"]
    alice_id = bob_contact["contact"]["contactId"]
    log("connected")

    await send_text(alice, bob_id, "hello bob", bob)
    await send_text(bob, alice_id, "hello alice", alice)

    src = os.path.join(work, "alice-file.bin")
    with open(src, "wb") as f:
        f.write(os.urandom(3 * 1024 * 1024))
    msg = [{"fileSource": {"filePath": src}, "msgContent": {"type": "file", "text": ""}, "mentions": {}}]
    await alice.cmd(f"/_send @{bob_id} json {json.dumps(msg)}", "newChatItems")
    ev = await bob.event(lambda ev: len(file_ids(ev)) > 0)
    file_id = file_ids(ev)[0]
    dst = os.path.join(work, "bob-file.bin")
    await bob.cmd(f"/freceive {file_id} approved_relays=on encrypt=off {dst}", "rcvFileAccepted")
    await bob.event(lambda ev: ev.get("type") == "rcvFileComplete", timeout=180)
    if sha256(src) != sha256(dst):
        raise RuntimeError("received file differs from the sent file")
    log(f"bob received the file: {os.path.getsize(dst)} bytes, sha256 {sha256(dst)}")
    log("CHAT INTEROP OK")


asyncio.run(main())
