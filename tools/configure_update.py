"""Generate the host Info.plist for the selected update channel before code signing."""
import os
from pathlib import Path
import plistlib
import sys
import tempfile
from urllib.parse import urlsplit


def configure(template, output, url):
    data = template.read_bytes()
    if url:
        address = urlsplit(url)
        if (address.scheme != "https" or not address.hostname or address.username is not None
                or address.password is not None or any(c.isspace() for c in url)):
            raise ValueError("FLUX_UPDATE_DOWNLOAD_URL must be an HTTPS download URL without credentials")
        info = plistlib.loads(data)
        info["FluxUpdateDownloadURL"] = url
        data = plistlib.dumps(info, sort_keys=False)

    if output.exists() and output.read_bytes() == data:
        return
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as directory:
        temp = Path(directory) / "Info.plist"
        temp.write_bytes(data)
        temp.chmod(0o644)
        os.replace(temp, output)


if __name__ == "__main__":
    try:
        configure(Path(sys.argv[1]), Path(sys.argv[2]), os.environ.get("FLUX_UPDATE_DOWNLOAD_URL", ""))
    except (ValueError, OSError) as error:
        sys.exit(str(error))
