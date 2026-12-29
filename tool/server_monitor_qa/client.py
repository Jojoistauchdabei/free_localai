#!/usr/bin/env python3
"""Synthetic API client: client.py PROMPT [stream=1] [model=…] [max=…] [hangup=SECONDS]"""
import json, sys, time, http.client

opt = dict(a.split("=", 1) for a in sys.argv[2:])
body = {"model": opt.get("model", "synthetic-7b.gguf"), "stream": opt.get("stream", "1") == "1",
        "messages": [{"role": "user", "content": sys.argv[1]}]}
if "max" in opt: body["max_tokens"] = int(opt["max"])
c = http.client.HTTPConnection("127.0.0.1", 8080, timeout=60)
c.request("POST", "/v1/chat/completions", json.dumps(body), {"Content-Type": "application/json"})
r = c.getresponse()
if "hangup" in opt:
    r.read(50); time.sleep(float(opt["hangup"])); r.close(); c.close(); sys.exit("hung up")
text = r.read().decode()
print(r.status, text[:160].replace("\n", " "), "…", text[-40:].replace("\n", " "))
