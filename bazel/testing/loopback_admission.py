# SPDX-License-Identifier: Apache-2.0
"""Fail closed before an opt-in test starts a real loopback listener."""

import errno
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess


def require_isolated_loopback(curl_choice, env):
    def require(condition, message):
        if not condition:
            raise SystemExit(f"Isolated loopback not ready: {message}")

    launcher = os.environ.get("WEAVER_LOOPBACK_PARENT_NETNS", "")
    child = os.readlink("/proc/self/ns/net")
    require(re.fullmatch(r"net:\[\d+\]", launcher) and launcher != child,
            "test namespace must differ from the launcher")
    interfaces = Path("/proc/net/dev").read_text().splitlines()[2:]
    require([line.split(":", 1)[0].strip() for line in interfaces] == ["lo"],
            "expected only the loopback interface")
    ipv4 = [line.split() for line in Path("/proc/net/route").read_text().splitlines()
            if line.split() and line.split()[0] != "Iface"]
    require(all(row[0] == "lo" and row[1] != "00000000" for row in ipv4),
            "unexpected IPv4 interface or default route")
    ipv6 = [line.split() for line in Path("/proc/net/ipv6_route").read_text().splitlines()]
    # Linux can expose an unreachable IPv6 default with no usable next hop.
    require(all(row[-1] == "lo" and (row[1] != "00" or int(row[8], 16) & 0x200)
                for row in ipv6), "unexpected IPv6 interface or usable default route")

    require(curl_choice in {"-", "absolute", "path"}, "unknown curl admission profile")
    if curl_choice != "-":
        curl = "/usr/bin/curl" if curl_choice == "absolute" else shutil.which("curl", path=env["PATH"])
        require(curl and os.access(curl, os.X_OK), "the historical gRPC curl is missing")
        info = subprocess.check_output([curl, "--disable", "--version"], env=env, text=True, timeout=5)
        require(any("HTTP2" in line.split() for line in info.splitlines() if line.startswith("Features:")),
                "the historical gRPC curl lacks HTTP/2")

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.settimeout(3)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        with socket.create_connection(listener.getsockname(), timeout=3) as client:
            peer, _ = listener.accept()
            with peer:
                peer.settimeout(3)
                client.sendall(b"W")
                require(peer.recv(1) == b"W", "no client-to-server byte")
                peer.sendall(b"A")
                require(client.recv(1) == b"A", "no server-to-client byte")
    # Reserve a distinct non-listening port to avoid races with other tests.
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as closed:
        closed.bind(("127.0.0.1", 0))
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
            client.settimeout(3)
            require(client.connect_ex(closed.getsockname()) == errno.ECONNREFUSED,
                    "expected refusal on a non-listening loopback port")
    print("WEAVER_ISOLATED_LOOPBACK_READY", flush=True)
