"""Replace the mod library in the pinned TikTokModIos release and sign on macOS."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import struct
import subprocess
import tempfile
import zipfile

BASE_SHA256 = "87d09a7490a9bd659520f8fb7bab89cebddc21548c86c523e571d5849d6f1a3a"
LIBRARY = "Frameworks/TikTokCompatibility.dylib"
LOAD_NAME = "@executable_path/" + LIBRARY
MOD_KEYS = (
    "TTCompatibilityBuild", "TTCarrierRegionProfile", "TTModCompatibilityProfile",
    "TTKeychainCompatBuild", "TTBundleIdentityBuild",
)


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def dylib_paths(data, command):
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("Expected a thin 64-bit little-endian Mach-O")
    cpu, _, _, count, total = struct.unpack_from("<IIIII", data, 4)
    if cpu != 0x0100000C or 32 + total > len(data):
        raise ValueError("Invalid arm64 Mach-O header")
    offset = 32
    names = []
    for _ in range(count):
        if offset + 8 > 32 + total:
            raise ValueError("Truncated load command")
        kind, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > 32 + total:
            raise ValueError("Invalid load command size")
        if kind == command:
            if size < 24:
                raise ValueError("Truncated dylib command")
            start = struct.unpack_from("<I", data, offset + 8)[0]
            if not 24 <= start < size:
                raise ValueError("Invalid dylib name offset")
            names.append(data[offset + start:offset + size].split(b"\0", 1)[0].decode())
        offset += size
    if offset != 32 + total:
        raise ValueError("Load command totals differ")
    return names


def verify_replacement(library):
    if dylib_paths(library.read_bytes(), 0x0D) != ["@rpath/TikTokCompatibility.dylib"]:
        raise ValueError("Unexpected replacement library install name")


def replace_app(app, library):
    manifest = app / "Info.plist"
    info = plistlib.loads(manifest.read_bytes())
    if (info.get("CFBundleIdentifier"), info.get("CFBundleShortVersionString"),
            info.get("CFBundleVersion"), info.get("TTCompatibilityBuild")) != (
            "com.zhiliaoapp.musically", "47.6.0", "476038.1103", "1.1.3"):
        raise ValueError("Expected TikTokModIos 1.1.3 / TikTok 47.6.0")
    executable = app / info["CFBundleExecutable"]
    if dylib_paths(executable.read_bytes(), 0x0C).count(LOAD_NAME) != 1:
        raise ValueError("Expected the existing loader entry exactly once")
    destination = app / LIBRARY
    if not destination.is_file() or destination.is_symlink():
        raise ValueError("Expected the existing library at its regular file path")
    destination.write_bytes(library.read_bytes())
    for key in MOD_KEYS:
        info.pop(key, None)
    info["CFBundleDisplayName"] = "TikTok Media"
    info["NSPhotoLibraryAddUsageDescription"] = "Сохранение выбранных фото и видео в медиатеку."
    manifest.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))


def run(*args):
    subprocess.run(args, check=True)


def package(base, library, output):
    if digest(base) != BASE_SHA256:
        raise ValueError("The IPA does not match the pinned upstream release SHA-256")
    verify_replacement(library)
    output = output.resolve()
    if output.exists():
        raise ValueError("Output already exists")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="media-ipa-", dir=output.parent) as temp:
        root = Path(temp)
        unpacked = root / "app"
        run("ditto", "-x", "-k", str(base.resolve()), str(unpacked))
        apps = list((unpacked / "Payload").glob("*.app"))
        if len(apps) != 1:
            raise ValueError("Expected exactly one top-level app")
        app = apps[0]
        replace_app(app, library)
        run("codesign", "--force", "--sign", "-", "--timestamp=none", str(app / LIBRARY))
        run("codesign", "--force", "--sign", "-", "--timestamp=none",
            "--preserve-metadata=entitlements", str(app))
        run("codesign", "--verify", "--deep", "--strict", str(app))
        archive = root / "TikTokMedia.ipa"
        run("ditto", "-c", "-k", "--norsrc", "--keepParent", str(unpacked / "Payload"), str(archive))
        with zipfile.ZipFile(archive) as zipped:
            bad = zipped.testzip()
            if bad:
                raise ValueError("ZIP integrity failed for " + bad)
            if f"Payload/{app.name}/{LIBRARY}" not in zipped.namelist():
                raise ValueError("Repacked IPA is missing the replacement library")
        archive.rename(output)
    print(f"IPA SHA-256 {digest(output)}", output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("library", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    package(args.base, args.library, args.output)
