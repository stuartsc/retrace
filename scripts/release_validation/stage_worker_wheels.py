"""Prepare the two managed Macs' pinned Python wheelhouse from public PyPI."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from itertools import chain
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile
from urllib.parse import quote, urlparse
from urllib.request import urlopen

try:
    from packaging import tags
    from packaging.utils import parse_wheel_filename
except ImportError:
    from pip._vendor.packaging import tags
    from pip._vendor.packaging.utils import parse_wheel_filename


RESERVE = 20 * 1024**3
MAX_WHEEL = 1024**3
METADATA_LIMIT = 12 * 1024**2


def compatible_tags():
    # The oldest managed Apple Silicon host runs macOS 15.7.
    platforms = list(tags.mac_platforms(version=(15, 7), arch="arm64"))
    ordered = chain(
        tags.cpython_tags((3, 11), platforms=platforms),
        tags.compatible_tags((3, 11), interpreter="cp311", platforms=platforms),
    )
    return {tag: index for index, tag in enumerate(dict.fromkeys(ordered))}


def select_archive(name, pin, documents, supported):
    candidates = []
    for item in documents:
        filename = item["filename"]
        if (
            item["packagetype"] != "bdist_wheel"
            or item["digests"]["sha256"] not in pin["wheels"]
        ):
            continue
        if filename != Path(filename).name or not filename.endswith(".whl"):
            raise ValueError(f"Invalid wheel filename for {name}")
        package, version, _, wheel_tags = parse_wheel_filename(filename)
        if (
            str(package) != re.sub(r"[-_.]+", "-", name).lower()
            or str(version) != pin["version"]
            or not wheel_tags.intersection(supported)
        ):
            continue
        url = urlparse(item["url"])
        if (
            url.scheme != "https"
            or url.netloc != "files.pythonhosted.org"
            or not 0 < item["size"] <= MAX_WHEEL
        ):
            raise ValueError(f"Unexpected wheel source or size for {name}")
        rank = min(supported[tag] for tag in wheel_tags if tag in supported)
        candidates.append(
            (
                rank,
                filename,
                {
                    "name": filename,
                    "size": item["size"],
                    "sha256": item["digests"]["sha256"],
                    "url": item["url"],
                },
            )
        )
    if not candidates:
        raise ValueError(f"No compatible locked Mac wheel for {name}")
    return min(candidates, key=lambda entry: (entry[0], entry[1]))[2]


def resolve(requirement, supported):
    name, pin = requirement
    url = f"https://pypi.org/pypi/{quote(name, safe='')}/{quote(pin['version'], safe='')}/json"
    with closing(urlopen(url, timeout=30)) as response:
        raw = response.read(METADATA_LIMIT + 1)
    if len(raw) > METADATA_LIMIT:
        raise ValueError(f"Unexpectedly large distribution metadata for {name}")
    return select_archive(name, pin, json.loads(raw)["urls"], supported)


def sha(path):
    with path.open("rb") as src:
        return hashlib.file_digest(src, "sha256").hexdigest()


def existing(destination, item):
    target = destination / item["name"]
    if not os.path.lexists(target):
        return False
    if (
        target.is_symlink()
        or not target.is_file()
        or target.stat().st_size != item["size"]
        or sha(target) != item["sha256"]
    ):
        raise ValueError(f"Unexpected existing wheel: {item['name']}")
    return True


def download(destination, item):
    if existing(destination, item):
        return
    if shutil.disk_usage(destination).free < RESERVE + item["size"]:
        raise ValueError("The recording volume requires 20 GiB of free space")
    digest = hashlib.sha256()
    with tempfile.NamedTemporaryFile(
        dir=destination, prefix=".retracedownload-"
    ) as stage:
        with closing(urlopen(item["url"], timeout=60)) as response:
            final = urlparse(response.geturl())
            if final.scheme != "https" or final.netloc != "files.pythonhosted.org":
                raise ValueError("Unexpected wheel download host")
            total = 0
            while chunk := response.read(1024**2):
                total += len(chunk)
                if total > item["size"]:
                    raise ValueError("Wheel exceeds its expected byte count")
                digest.update(chunk)
                stage.write(chunk)
        if total != item["size"] or digest.hexdigest() != item["sha256"]:
            raise ValueError(f"Wheel checksum mismatch: {item['name']}")
        stage.flush()
        os.fsync(stage.fileno())
        target = destination / item["name"]
        try:
            os.link(stage.name, target)
        except FileExistsError:
            if not existing(destination, item):
                raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--store",
        required=True,
        type=Path,
        help="An existing, private wheelhouse parent outside the recording library",
    )
    parser.add_argument(
        "--plan",
        action="store_true",
        help="Report required bytes without downloading wheels",
    )
    args = parser.parse_args()
    parent = args.store.absolute()
    if (
        parent.resolve(strict=True) != parent
        or not parent.is_dir()
        or parent.stat().st_uid != os.getuid()
        or parent.stat().st_mode & 0o077
        or parent.is_relative_to(
            (Path.home() / "Library/Application Support/Retrace").resolve()
        )
    ):
        raise ValueError("Use an owned, private wheelhouse parent")
    lockfile = Path(__file__).resolve().parents[1] / "audio_worker/runtime-lock.json"
    lock = json.loads(lockfile.read_bytes())
    if lock["platform"] != "arm64-darwin" or lock["python"] != "3.11.16":
        raise ValueError("The runtime lock needs an updated compatibility check")
    destination = parent / sha(lockfile)
    if os.path.lexists(destination) and (
        destination.is_symlink()
        or not destination.is_dir()
        or destination.stat().st_uid != os.getuid()
        or destination.stat().st_mode & 0o077
    ):
        raise ValueError("Unexpected wheelhouse directory")
    supported = compatible_tags()
    with ThreadPoolExecutor(max_workers=4) as pool:
        packages = list(
            pool.map(
                lambda req: resolve(req, supported), sorted(lock["packages"].items())
            )
        )
    required = sum(item["size"] for item in packages if not existing(destination, item))
    available = shutil.disk_usage(parent).free
    summary = {
        "wheelCount": len(packages),
        "wheelBytes": sum(item["size"] for item in packages),
        "missingBytes": required,
        "observedFreeBytes": available,
        "reserveBytes": RESERVE,
        "runtimeLockSHA256": destination.name,
    }
    print(json.dumps(summary), flush=True)
    if not args.plan:
        if required + RESERVE > available:
            raise ValueError(
                "The full wheelhouse would use the 20 GiB recording reserve"
            )
        destination.mkdir(mode=0o700, exist_ok=True)
        for package in packages:
            download(destination, package)
        print(f"Verified {len(packages)} Python wheels in {destination}", flush=True)


if __name__ == "__main__":
    main()
