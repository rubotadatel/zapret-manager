"""Build a universal macOS bundle with an installed Go 1.26 toolchain."""

import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


ROOT = Path(__file__).resolve().parent
APP = "Zapret Manager.app"
VERSION = (ROOT / "VERSION").read_text(encoding="ascii").strip()
ALIGNMENT = 14
CPU_TYPES = {"amd64": 0x01000007, "arm64": 0x0100000C}
ASSETS = {
    "zapret/tpws": "441524a76f52597a0e5c816d25ed1adfd93e5c34cc56c56e0dc00533929d1761",
    "tgws/TgWsProxy_macos_universal.dmg": "566c470e6eafef5c7d37dfb7d2829863c4e1666f00b888f248b619e793be334d",
}


def vendor_file(relative):
    path = ROOT / "vendor" / relative
    if not path.is_file() or path.is_symlink():
        raise ValueError(f"Missing bundled component {relative}")
    if relative in ASSETS:
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != ASSETS[relative]:
                raise ValueError(f"SHA-256 mismatch for {relative}")
    return path


def build_slice(go, architecture, work):
    environment = {
        **os.environ,
        "GOOS": "darwin",
        "GOARCH": architecture,
        "GOAMD64": "v1",
        "GOARM64": "v8.0",
        "CGO_ENABLED": "0",
        "GOTOOLCHAIN": "local",
        "GOENV": "off",
        "GOFLAGS": "",
    }
    output = work / architecture
    subprocess.run(
        [go, "build", "-trimpath", "-buildvcs=false", "-ldflags=-linkmode=internal -s -w", "-o", str(output), "."],
        cwd=ROOT,
        env=environment,
        check=True,
    )
    binary = output.read_bytes()
    magic, cpu, subtype = struct.unpack_from("<III", binary)
    if magic != 0xFEEDFACF or cpu != CPU_TYPES[architecture]:
        raise ValueError(f"Go did not produce a {architecture} Mach-O executable")
    return cpu, subtype, binary


def universal_binary(slices):
    header = bytearray(struct.pack(">II", 0xCAFEBABE, len(slices)))
    data = bytearray()
    alignment = 1 << ALIGNMENT
    offset = 8 + 20 * len(slices)
    for cpu, subtype, binary in slices:
        padding = (-offset) % alignment
        data.extend(bytes(padding))
        offset += padding
        header.extend(struct.pack(">IIIII", cpu, subtype, offset, len(binary), ALIGNMENT))
        data.extend(binary)
        offset += len(binary)
    return header + data


def info_plist():
    return plistlib.dumps({
        "CFBundleDevelopmentRegion": "ru",
        "CFBundleDisplayName": "Zapret Manager",
        "CFBundleExecutable": "ZapretManager",
        "CFBundleIconFile": "AppIcon.icns",
        "CFBundleIdentifier": "io.github.rubotadatel.zapretmanager",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Zapret Manager",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": VERSION,
        "CFBundleSupportedPlatforms": ["MacOSX"],
        "CFBundleVersion": VERSION,
        "LSMinimumSystemVersion": "12.0",
        "LSBackgroundOnly": True,
    })


def write_member(archive, name, data, mode=0o644):
    member = ZipInfo(name)
    member.create_system = 3
    member.external_attr = (stat.S_IFREG | mode) << 16
    member.compress_type = ZIP_DEFLATED
    if isinstance(data, Path):
        with data.open("rb") as source, archive.open(member, "w") as destination:
            shutil.copyfileobj(source, destination)
    else:
        archive.writestr(member, data)


def package(go, output):
    for path in ASSETS:
        vendor_file(path)
    icon = (ROOT / "ui" / "logo.png").read_bytes()
    icon = b"icns" + struct.pack(">I", 16 + len(icon)) + b"ic08" + struct.pack(">I", 8 + len(icon)) + icon
    contents = APP + "/Contents"
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=output.parent, prefix=".macos-build-") as directory:
        work = Path(directory)
        executable = universal_binary([build_slice(go, kind, work) for kind in CPU_TYPES])
        pending = work / output.name
        with ZipFile(pending, "w") as archive:
            write_member(archive, f"{contents}/Info.plist", info_plist())
            write_member(archive, f"{contents}/MacOS/ZapretManager", executable, 0o755)
            write_member(archive, f"{contents}/Resources/AppIcon.icns", icon)
            write_member(archive, f"{contents}/Resources/GO-LICENSE.txt", ROOT / "GO-LICENSE.txt")
            for folder in ("zapret", "tgws"):
                for file in sorted((ROOT / "vendor" / folder).iterdir()):
                    relative = f"{folder}/{file.name}"
                    if file.is_file() and (relative in ASSETS or file.suffix in {".txt", ".md", ".json"}):
                        mode = 0o755 if file.name == "tpws" else 0o644
                        write_member(archive, f"{contents}/Resources/vendor/{relative}", vendor_file(relative), mode)
            write_member(archive, "README macOS.txt", ROOT / "README.md")
        with ZipFile(pending) as archive:
            failed = archive.testzip()
            if failed:
                raise ValueError(f"Archive integrity check failed for {failed}")
        pending.replace(output)
    print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--go", default="go", help="path to the Go 1.26 executable")
    parser.add_argument("--output", type=Path, default=ROOT.parent / "dist" / "ZapretManager-macOS.zip")
    options = parser.parse_args()
    package(options.go, options.output.resolve())
