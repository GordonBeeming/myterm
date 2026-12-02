#!/usr/bin/env python3
"""Build the pinned native approval library and generate Apple package slices."""

import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
BUILD = HERE / ".approval"
SWIFT_OUTPUT = REPO / "Packages/MyTermRemote/.approval"
REVISION = "0131ae9d78e42fcc2c1811315e62410ad96d8230"
CHECKSUM = "893e755fe720627769d7bd49d15815e86cc0fd4a4ae84b3717caf6fce4255bb4"
PREFIX = "MyTermApprovalBSSL"
LIBRARY = "libmyterm_approval.a"


def run(*args, cwd=None, timeout=900):
    subprocess.run([str(arg) for arg in args], cwd=cwd, check=True, timeout=timeout)


def output(*args):
    return subprocess.check_output(args, text=True, timeout=30).strip()


def fingerprint():
    digest = hashlib.sha256()
    for path in (Path(__file__), HERE / "approval.c", HERE / "approval_tls.c", HERE / "include/myterm_approval.h"):
        digest.update(path.read_bytes())
    return digest.hexdigest()


def source(staging):
    archive = staging / "boringssl.tar.gz"
    run("curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https",
        "--max-time", "120", f"https://codeload.github.com/google/boringssl/tar.gz/{REVISION}",
        "--output", archive)
    with archive.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if actual != CHECKSUM:
        raise RuntimeError(f"BoringSSL source digest mismatch for {REVISION}")
    with tarfile.open(archive, "r:gz") as tar:
        tar.extractall(staging, filter="data")
    return staging / f"boringssl-{REVISION}"


def apple_slice(pinned, staging, sdk, architecture):
    build = staging / f"{sdk}-{architecture}"
    sysroot = output("xcrun", "--sdk", sdk, "--show-sdk-path")
    minimum = "14.0" if sdk == "macosx" else "26.0"
    options = [f"-DCMAKE_OSX_SYSROOT={sysroot}", f"-DCMAKE_OSX_ARCHITECTURES={architecture}",
               f"-DCMAKE_OSX_DEPLOYMENT_TARGET={minimum}"]
    if sdk != "macosx":
        options.extend(["-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_MACOSX_BUNDLE=OFF",
                        "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY"])
    configure(pinned, build, options)
    target = {"macosx": f"{architecture}-apple-macos{minimum}",
              "iphoneos": f"{architecture}-apple-ios{minimum}",
              "iphonesimulator": f"{architecture}-apple-ios{minimum}-simulator"}[sdk]
    wrapper(pinned, build, ["xcrun", "--sdk", sdk, "clang", "-target", target, "-isysroot", sysroot])
    output_dir = staging / "products" / f"{sdk}-{architecture}"
    output_dir.mkdir(parents=True, exist_ok=True)
    library = output_dir / LIBRARY
    run("xcrun", "--sdk", sdk, "libtool", "-static", "-o", library, build / "approval.o",
        build / "approval_tls.o", build / "libssl.a", build / "libcrypto.a")
    shutil.rmtree(build)
    return library


def configure(pinned, build, options):
    run("cmake", "-S", pinned, "-B", build, "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_TESTING=OFF",
        f"-DBORINGSSL_PREFIX={PREFIX}", *options)
    run("cmake", "--build", build, "--target", "ssl", "--parallel", str(min(os.cpu_count() or 1, 6)), timeout=3600)


def wrapper(pinned, build, compiler):
    for name in ("approval", "approval_tls"):
        run(*compiler, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            f"-DBORINGSSL_PREFIX={PREFIX}", "-I", HERE / "include", "-I", pinned / "include",
            "-c", HERE / f"{name}.c", "-o", build / f"{name}.o")


def swift_package(staging, pinned, host_only, stamp):
    include = staging / "headers"
    include.mkdir()
    shutil.copyfile(HERE / "include/myterm_approval.h", include / "myterm_approval.h")
    (include / "module.modulemap").write_text('module CMyTermApproval { header "myterm_approval.h" export * }\n')
    args = ["xcodebuild", "-create-xcframework"]
    architecture = platform.machine()
    rust_architecture = "aarch64" if architecture == "arm64" else architecture
    host_cache = BUILD / f"{rust_architecture}-apple-darwin"
    host_marker = host_cache / "prepared.sha256"
    host_library = host_cache / LIBRARY
    if not (host_library.is_file() and host_marker.is_file() and host_marker.read_text().strip() == stamp):
        product = apple_slice(pinned, staging, "macosx", architecture)
        host_cache.mkdir(parents=True, exist_ok=True)
        host_marker.unlink(missing_ok=True)
        product.replace(host_library)
        shutil.copyfile(pinned / "LICENSE", host_cache / "BORINGSSL-LICENSE.txt")
        host_marker.write_text(stamp + "\n")
    args.extend(["-library", host_library, "-headers", include])
    for sdk, architecture in (() if host_only else (("iphoneos", "arm64"), ("iphonesimulator", architecture))):
        library = apple_slice(pinned, staging, sdk, architecture)
        args.extend(["-library", library, "-headers", include])
    framework = staging / "MyTermApproval.xcframework"
    run(*args, "-output", framework)
    return framework


def native_library(pinned, staging, target):
    if target in {"aarch64-apple-darwin", "x86_64-apple-darwin"}:
        arch = "arm64" if target.startswith("aarch64") else "x86_64"
        return apple_slice(pinned, staging, "macosx", arch)
    host_machine = platform.machine()
    if platform.system() != "Linux" or target != f"{host_machine}-unknown-linux-gnu":
        raise RuntimeError(f"Approval crypto cannot be built on {platform.system()} for {target}")
    build = staging / target
    configure(pinned, build, [])
    wrapper(pinned, build, ["clang"])
    # Use MRI to merge archive members so the result is ordinary static object code.
    library = build / LIBRARY
    recipe = f"create {LIBRARY}\naddmod approval.o\naddmod approval_tls.o\naddlib libssl.a\naddlib libcrypto.a\nsave\nend\n"
    subprocess.run(["ar", "-M"], cwd=build, input=recipe, text=True, check=True, timeout=30)
    return library


def prepare(apple, host_only, target):
    BUILD.mkdir(exist_ok=True)
    stamp = fingerprint()
    destination = SWIFT_OUTPUT if apple else BUILD / target
    built = destination / ("MyTermApproval.xcframework" if apple else LIBRARY)
    marker = destination / "prepared.sha256"
    requested_stamp = stamp + (" host" if host_only else " apple" if apple else "")
    accepted = {requested_stamp, stamp + " apple"} if host_only else {requested_stamp}
    with (BUILD / "prepare.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if marker.is_file() and marker.read_text().strip() in accepted and built.exists():
            return
        destination.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination) as temporary:
            staging = Path(temporary)
            pinned = source(staging)
            product = swift_package(staging, pinned, host_only, stamp) if apple else native_library(pinned, staging, target)
            if fingerprint() != stamp:
                raise RuntimeError("Approval crypto sources changed during preparation")
            marker.unlink(missing_ok=True)
            if built.is_dir():
                shutil.rmtree(built)
            product.replace(built)
            shutil.copyfile(pinned / "LICENSE", staging / "BORINGSSL-LICENSE.txt")
            (staging / "BORINGSSL-LICENSE.txt").replace(destination / "BORINGSSL-LICENSE.txt")
            (staging / marker.name).write_text(requested_stamp + "\n")
            (staging / marker.name).replace(marker)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--apple", action="store_true", help="Prepare the SwiftPM XCFramework")
    destination.add_argument("--swift-host", action="store_true", help="Prepare SwiftPM for macOS builds")
    destination.add_argument("--native", metavar="RUST_TARGET", help="Prepare a static library for Cargo")
    args = parser.parse_args()
    prepare(args.apple or args.swift_host, args.swift_host, args.native)
