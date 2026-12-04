"""Sign the ordinary Finder-compatible update ZIP for the in-app updater."""
import argparse
import base64
import io
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import tempfile
import zipfile


PREFIX = b"FluxPinyin-v1:"
LIMIT = 16 * 1024 * 1024


def sign_update(source, destination, key, public_key):
    maximum = LIMIT - len(PREFIX) - 344
    with source.open("rb") as stream:
        data = stream.read(maximum + 1)
    if len(data) > maximum:
        raise ValueError("update exceeds the client's 16 MiB limit")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if archive.comment or archive.testzip() is not None:
            raise ValueError("expected an intact unsigned ZIP without a comment")
    if data[-22:-18] != b"PK\x05\x06" or data[-2:] != b"\0\0":
        raise ValueError("missing final ZIP directory record")
    derived = subprocess.check_output(["openssl", "rsa", "-in", str(key), "-RSAPublicKey_out", "-outform", "DER"],
                                      stderr=subprocess.DEVNULL)
    if derived != public_key:
        raise ValueError("release key does not match the public key embedded in the input method")
    signature = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", str(key)], input=data)
    if len(signature) != 256:
        raise ValueError("expected a 2048-bit RSA release key")
    comment = PREFIX + base64.b64encode(signature)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as stream:
        temporary = Path(stream.name)
    try:
        temporary.write_bytes(data[:-2] + struct.pack("<H", len(comment)) + comment)
        temporary.chmod(0o644)
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--info", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    args = parser.parse_args()
    try:
        sign_update(args.source, args.destination, args.key, plistlib.loads(args.info.read_bytes())["FluxUpdatePublicKey"])
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")
