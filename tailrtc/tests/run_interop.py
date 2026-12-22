"""Run public client and host APIs in separate processes on the same loopback network."""
import argparse
import os
from pathlib import Path
import subprocess
import time


def pair(host, client):
    # Cross-connect anonymous pipes directly. SDP never reaches the test log.
    h_in, c_out = os.pipe()
    c_in, h_out = os.pipe()
    children = []
    try:
        try:
            for fd in (c_out, h_out):
                os.write(fd, b"T")
            children.append(subprocess.Popen([*host, "host"], stdin=h_in, stdout=h_out))
            children.append(subprocess.Popen([*client, "client"], stdin=c_in, stdout=c_out))
        finally:
            for fd in (h_in, h_out, c_in, c_out):
                os.close(fd)
        deadline = time.monotonic() + 45
        codes = [p.wait(timeout=max(0, deadline - time.monotonic())) for p in children]
        if any(codes):
            raise SystemExit(f"interop failed, host exit {codes[0]}, client exit {codes[1]}")
        print(f"{Path(host[-1]).parent.name} host to {Path(client[-1]).parent.name} viewer passed "
              "(H.264 and H.265, 10 synthetic units each, 20 Opus payloads, binary mouse and input ack)")
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("first", type=Path)
    parser.add_argument("second", type=Path, nargs="?")
    parser.add_argument("--runner", help="Executable for the second peer, e.g. wine64")
    args = parser.parse_args()
    first = [str(args.first.resolve(strict=True))]
    if args.second:
        second = [str(args.second.resolve(strict=True))]
        if args.runner:
            second.insert(0, args.runner)
        pair(first, second)
        pair(second, first)
    elif args.runner:
        parser.error("--runner needs a second peer")
    else:
        pair(first, first)


if __name__ == "__main__":
    main()
