#!/usr/bin/env python3
"""Boots disk images in QEMU as a BIOS IDE hard disk (like a USB stick) and checks
whether the boot menu text appears on the VGA text screen.

Development-only: QEMU is not an app dependency. Every path is a parameter.

Example:
  python3 tests/verify_boot.py \
      --qemu /path/to/qemu-system-x86_64 --firmware-dir /path/to/share/qemu \
      --menu-text "Install" --out /tmp/boot-check \
      --case hybrid=prepared.img:yes --case original=source.iso:no
"""
import argparse
import concurrent.futures
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path


def parse_case(text):
    try:
        name, rest = text.split("=", 1)
        image, expect = rest.rsplit(":", 1)
    except ValueError:
        raise argparse.ArgumentTypeError("use NAME=IMAGE:yes|no")
    if expect not in ("yes", "no"):
        raise argparse.ArgumentTypeError("expectation must be yes or no")
    if not Path(image).is_file():
        raise argparse.ArgumentTypeError("image not found: " + image)
    return name, Path(image).resolve(), expect == "yes"


def boot(job, args, env):
    name, image, expected = job
    out = args.out
    sock = Path(tempfile.gettempdir()) / ("uiw-" + name + "-" + str(os.getpid()) + ".sock")
    sock.unlink(missing_ok=True)
    command = [args.qemu]
    if args.firmware_dir:
        command += ["-L", args.firmware_dir]
    command += [
        "-accel", "tcg,thread=single", "-m", "256",
        # snapshot=on: QEMU never writes to the image file.
        "-drive", "file=" + str(image) + ",format=raw,if=ide,snapshot=on",
        "-boot", "order=c,strict=on", "-nic", "none", "-display", "none",
        "-serial", "none", "-monitor", "none",
        "-qmp", "unix:" + str(sock) + ",server=on,wait=off", "-no-reboot", "-no-shutdown",
    ]
    log_path = out / (name + "-qemu.log")
    with log_path.open("w") as log:
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)
        connection = None
        try:
            until = time.monotonic() + 15
            while not sock.exists() and process.poll() is None and time.monotonic() < until:
                time.sleep(.1)
            if not sock.exists():
                raise RuntimeError(log_path.read_text())
            connection = socket.socket(socket.AF_UNIX)
            connection.settimeout(10)
            connection.connect(str(sock))
            stream = connection.makefile("rwb", buffering=0)
            stream.readline()

            def qmp(cmd, arguments=None):
                request = {"execute": cmd}
                if arguments is not None:
                    request["arguments"] = arguments
                stream.write((json.dumps(request) + "\n").encode())
                while True:
                    result = json.loads(stream.readline())
                    if "return" in result:
                        return result["return"]
                    if "error" in result:
                        raise RuntimeError(result["error"])

            qmp("qmp_capabilities")
            until = time.monotonic() + args.timeout
            text, found = "", False
            dump = out / (name + "-vga.bin")
            while time.monotonic() < until:
                qmp("pmemsave", {"val": 0xb8000, "size": 4000, "filename": str(dump)})
                chars = dump.read_bytes()[0::2]
                text = "\n".join(bytes(chars[i:i + 80]).decode("cp437", errors="replace") for i in range(0, 2000, 80))
                found = args.menu_text in text
                if found or "No bootable device" in text or "not a bootable disk" in text:
                    break
                time.sleep(.3)
            time.sleep(.4)
            qmp("stop")
            ppm = out / (name + "-screen.ppm")
            qmp("screendump", {"filename": str(ppm)})
            if shutil.which("sips"):
                subprocess.run(["sips", "-s", "format", "png", str(ppm), "--out", str(out / (name + "-screen.png"))],
                               check=True, stdout=subprocess.DEVNULL)
                ppm.unlink()
            dump.unlink(missing_ok=True)
            (out / (name + "-screen.txt")).write_text(text)
            result = {"name": name, "image": str(image), "boot_as": "BIOS IDE hard disk, snapshot, TCG, no network",
                      "menu_text": args.menu_text, "menu_visible": found, "expected_menu": expected, "pass": found == expected}
            (out / (name + "-result.json")).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
            return result
        finally:
            if connection:
                connection.close()
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            sock.unlink(missing_ok=True)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--qemu", default=os.environ.get("QEMU") or shutil.which("qemu-system-x86_64"),
                   help="qemu-system-x86_64 binary (default: $QEMU or PATH)")
    p.add_argument("--firmware-dir", help="QEMU data dir with the SeaBIOS image (passed as -L)")
    p.add_argument("--library-path", help="DYLD_LIBRARY_PATH for a relocated QEMU build")
    p.add_argument("--menu-text", required=True, help="text that appears on the boot menu screen")
    p.add_argument("--out", required=True, type=Path, help="output directory for logs and screenshots")
    p.add_argument("--timeout", type=float, default=45, help="seconds to wait per image (default 45)")
    p.add_argument("--case", action="append", type=parse_case, required=True,
                   help="NAME=IMAGE:yes|no — whether the menu is expected; repeatable")
    args = p.parse_args()
    if not args.qemu:
        p.error("QEMU not found; pass --qemu or set $QEMU")
    args.out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    if args.library_path:
        env["DYLD_LIBRARY_PATH"] = args.library_path
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(args.case)) as pool:
        results = list(pool.map(lambda job: boot(job, args, env), args.case))
    for r in results:
        print(json.dumps(r, ensure_ascii=False))
    if not all(r["pass"] for r in results):
        raise SystemExit("FAIL: boot result differs from expectation")
    print("PASS")


if __name__ == "__main__":
    main()
