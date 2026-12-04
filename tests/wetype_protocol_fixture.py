#!/usr/bin/env python3
"""A pipe protocol fixture for macOS client tests."""

import json
import sys

print('{"event":"ready","protocol":1}', flush=True)
schemes = {
    0: {"nihao": ["你好", "你号"], "shi": ["是", "时", "事", "十", "市", "诗", "视", "试", "识", "史"]},
    3: {"nihc": ["你好"], "vsgo": ["中国"], "ulpb": ["双拼"]},
}
text = ""
scheme = 0
revision = 0
for line in sys.stdin:
    request = json.loads(line)
    op = request["op"]
    reply = {key: request[key] for key in ("seq", "session", "epoch")}
    commits = []
    if op == "reconfigure":
        scheme = request["double_scheme"]
        text = ""
    elif op == "reset":
        text = ""
    elif op == "key":
        text += request["key"]
        revision += 1
    elif op == "backspace":
        text = text[:-1]
        revision += 1
    elif op == "select":
        if request["revision"] != revision:
            raise RuntimeError("selection must name the visible candidate revision")
        commits = [schemes[scheme][text][request["index"]]]
        text = ""
        revision += 1
    else:
        raise RuntimeError(f"unrecognized fixture operation: {op}")
    reply.update(preedit=text, candidates=schemes[scheme].get(text, []),
                 revision=revision, commits=commits)
    print(json.dumps(reply, ensure_ascii=False), flush=True)
