#!/usr/bin/env python3
"""Measure the original WeType worker over its local JSON pipe."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import json
import math
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time

def summary(samples):
    ordered = sorted(samples)
    return dict(n=len(ordered), **{
        f"p{p}": ordered[math.ceil(len(ordered) * p / 100) - 1] / 1e6
        for p in (50, 95, 99)
    })


class Connection:
    def __init__(self, process):
        self.process = process
        self.sequence = 0
        self.rx = bytearray()

    def read(self, timeout=5):
        deadline = time.perf_counter() + timeout
        descriptor = self.process.stdout.fileno()
        while b"\n" not in self.rx:
            remaining = deadline - time.perf_counter()
            if remaining <= 0 or not select.select([descriptor], [], [], remaining)[0]:
                raise RuntimeError("WeType reply timed out")
            data = os.read(descriptor, 65536)
            if not data:
                raise RuntimeError("WeType closed the pipe")
            self.rx.extend(data)
            line_end = self.rx.find(b"\n")
            if (line_end if line_end >= 0 else len(self.rx)) > 256 * 1024:
                raise RuntimeError("oversized WeType reply")
        line, _, self.rx = self.rx.partition(b"\n")
        return json.loads(line)

    def write(self, op, **fields):
        self.sequence += 1
        data = json.dumps(dict(fields, op=op, epoch=1, session=1, seq=self.sequence)).encode() + b"\n"
        self.process.stdin.write(data)
        self.process.stdin.flush()
        return self.sequence

    def response(self, sequence):
        reply = self.read()
        if reply.get("seq") != sequence or "error" in reply:
            raise RuntimeError(f"unexpected response to request {sequence}: {reply}")
        return reply

    def send(self, op, **fields):
        return self.response(self.write(op, **fields))

    def burst(self, events, interval):
        first_sequence = self.sequence + 1

        def receive():
            responses = []
            for index in range(len(events)):
                reply = self.response(first_sequence + index)
                responses.append((time.perf_counter_ns(), reply))
            return responses

        sent = []
        with ThreadPoolExecutor(max_workers=1) as pool:
            received = pool.submit(receive)
            start = time.perf_counter()
            for index, (op, fields) in enumerate(events):
                delay = start + index * interval - time.perf_counter()
                if delay > 0:
                    time.sleep(delay)
                sent.append(time.perf_counter_ns())
                self.write(op, **fields)
            replies = received.result()
        frames = [(reply, arrival - departure) for departure, (arrival, reply) in zip(sent, replies)]
        return frames, replies[-1][0] - sent[0]


def run(host, runtime, scheme, corpus, rounds, state, interval, *, fixed_rate=False):
    command = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
               host, runtime, state]
    env = os.environ.copy()
    started = time.perf_counter_ns()
    with (state / "worker.log").open("w+b") as error_log:
        process = subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=error_log)
        try:
            connection = Connection(process)
            ready = connection.read()
            if ready.get("event") != "ready":
                raise RuntimeError(f"wrong ready message: {ready}")
            connection.send("open", double_scheme=3 if scheme == "xiaohe" else 0,
                            emoji_recommend=0, v_mode=0)
            if not connection.send("key", key="n")["candidates"]:
                raise RuntimeError("no candidate from the first key")
            cold = (time.perf_counter_ns() - started) / 1e6
            connection.send("reset")

            hits = 0
            preview_keys = 0
            refreshes = 0
            first_pass_times = []
            key_times = []
            selection_times = []
            phrase_times = []
            backspace_times = []
            for cycle in range(-1, rounds):
                for i in range(len(corpus)):
                    entry = corpus[(i + max(0, cycle)) % len(corpus)]
                    phrase_active = 0
                    if fixed_rate and cycle >= 0:
                        frames, phrase_active = connection.burst(
                            [("key", {"key": key}) for key in entry[scheme]], interval)
                        last = frames[-1][0]
                        key_times.extend(duration for _, duration in frames)
                        preview_keys += sum(bool(frame.get("preview")) for frame, _ in frames)
                    else:
                        for key in entry[scheme]:
                            start = time.perf_counter_ns()
                            last = connection.send("key", key=key)
                            duration = time.perf_counter_ns() - start
                            phrase_active += duration
                            if cycle >= 0:
                                key_times.append(duration)
                                preview_keys += bool(last.get("preview"))
                            else:
                                first_pass_times.append(duration)
                            if interval and cycle >= 0:
                                time.sleep(interval)
                    visible = last["candidates"][:5]
                    if cycle < 0:
                        hits += entry["expected"] in visible
                    else:
                        expected = entry["expected"]
                        if expected not in visible:
                            raise RuntimeError(f"missing top-five candidate {expected!r}: {visible!r}")
                        start = time.perf_counter_ns()
                        reply = connection.send("select", index=visible.index(expected), revision=last["revision"])
                        if not reply["commits"] and expected in reply["candidates"][:5]:
                            refreshes += 1
                            reply = connection.send("select", index=reply["candidates"].index(expected),
                                                    revision=reply["revision"])
                        duration = time.perf_counter_ns() - start
                        selection_times.append(duration)
                        if "".join(reply["commits"]) != expected or reply["preedit"]:
                            raise RuntimeError(f"expected a complete commit of {expected!r}: {reply!r}")
                        phrase_times.append(phrase_active + duration)
                    connection.send("reset")

            spelling = max((entry[scheme] for entry in corpus), key=len)
            for _ in range(8):
                for letter in spelling:
                    connection.send("key", key=letter)
                if fixed_rate:
                    erasures, _ = connection.burst([("backspace", {}) for _ in spelling], interval)
                else:
                    erasures = []
                    for _ in spelling:
                        if interval:
                            time.sleep(interval)
                        start = time.perf_counter_ns()
                        reply = connection.send("backspace")
                        erasures.append((reply, time.perf_counter_ns() - start))
                for index, (reply, duration) in zip(range(len(spelling) - 1, -1, -1), erasures):
                    backspace_times.append(duration)
                    if reply["preedit"] != spelling[:index]:
                        raise RuntimeError(f"repeated backspace changed the wrong spelling: {reply!r}")
                connection.send("reset")

            result = {"scheme": scheme, "preview": "FLUX_WETYPE_DISABLE_PREVIEWS" not in env,
                    "interval_ms": interval * 1000, "fixed_rate": fixed_rate, "cold_to_first_ms": cold,
                    "first_pass_key_ms": summary(first_pass_times), "key_ms": summary(key_times),
                    "selection_ms": summary(selection_times), "phrase_ms": summary(phrase_times),
                    "preview_keys": preview_keys, "selection_refreshes": refreshes,
                    "top5_hits": hits, "cases": len(corpus)}
            if backspace_times:
                result["repeat_backspace_ms"] = summary(backspace_times)
            return result
        except (OSError, RuntimeError):
            error_log.seek(max(0, error_log.tell() - 8192))
            print(error_log.read().decode(errors="replace"), file=sys.stderr)
            raise
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--native", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--corpus", type=Path, default=Path("tests/performance.tsv"))
    parser.add_argument("--rounds", type=int, default=50)
    parser.add_argument("--interval-ms", type=float, default=0, help="pause after each key of the timed rounds")
    parser.add_argument("--fixed-rate", action="store_true", help="schedule key arrivals independently of replies")
    args = parser.parse_args()
    if not 1 <= args.rounds <= 10000:
        parser.error("--rounds must be between 1 and 10000")
    if not 0 <= args.interval_ms <= 1000:
        parser.error("--interval-ms must be between 0 and 1000")
    with args.corpus.open(encoding="utf-8", newline="") as file:
        corpus = list(csv.DictReader(file, delimiter="\t"))
    if not corpus or any(not all(row.get(key) for key in ("full", "xiaohe", "expected")) for row in corpus):
        parser.error("each corpus entry needs full, xiaohe and expected values")
    for scheme in ("full", "xiaohe"):
        with tempfile.TemporaryDirectory(prefix="wetype-benchmark-") as directory:
            result = run(args.host.resolve(), args.runtime.resolve(), scheme, corpus, args.rounds,
                         Path(directory), args.interval_ms / 1000, fixed_rate=args.fixed_rate)
            print(json.dumps(result, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
