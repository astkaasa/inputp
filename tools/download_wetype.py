#!/usr/bin/env python3
"""Download the pinned official WeType archive in verified byte ranges."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from vendor_cores import PROFILES, digest


SIZE = 340159872
CHUNK_SIZE = 16 * 1024 * 1024


def fetch_part(url, start, end, destination):
    length = end - start + 1
    result = subprocess.run(
        ["curl", "-4", "--fail", "--silent", "--show-error", "--location", "--http1.1",
         "--retry", "2", "--retry-all-errors", "--connect-timeout", "10", "--max-time", "75",
         "--range", f"{start}-{end}", "--max-filesize", str(length),
         "--output", str(destination), "--write-out", "%{http_code}", url],
        check=True, stdout=subprocess.PIPE, text=True,
    )
    if result.stdout != "206" or destination.stat().st_size != length:
        raise ValueError(f"the official WeType server did not return bytes {start}–{end}")
    return destination


def download(destination):
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"provide a new output path: {destination}")
    source = PROFILES["wetype"]
    with TemporaryDirectory(prefix=".WeType-", dir=destination.parent) as temp:
        directory = Path(temp)
        with ThreadPoolExecutor(max_workers=4) as pool:
            downloads = [pool.submit(fetch_part, source["url"], start,
                                     min(start + CHUNK_SIZE, SIZE) - 1,
                                     directory / str(index))
                         for index, start in enumerate(range(0, SIZE, CHUNK_SIZE))]
            archive = directory / "WeType.zip"
            with archive.open("wb") as output:
                for item in downloads:
                    part = item.result()
                    with part.open("rb") as data:
                        shutil.copyfileobj(data, output, CHUNK_SIZE)
                    part.unlink()
        if digest(archive) != source["sha256"]:
            raise ValueError("the assembled archive does not match the pinned official SHA-256")
        os.link(archive, destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    try:
        download(args.destination.absolute())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
