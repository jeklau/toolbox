"""Integration assertions against real realm processes, forwarding traffic, and config."""
import os
import signal
import socket
import sys
import threading
import time
from pathlib import Path

REALM_BIN = '/usr/local/bin/realm'


def processes():
    result = []
    for entry in Path('/proc').glob('[0-9]*/exe'):
        try:
            if os.readlink(entry).removesuffix(' (deleted)') == REALM_BIN:
                result.append(int(entry.parent.name))
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            pass
    return result


def wait_port(host, port, timeout=15):
    deadline = time.monotonic() + timeout
    while True:
        try:
            with socket.create_connection((host, port), timeout=1):
                return
        except OSError:
            if time.monotonic() >= deadline:
                raise AssertionError(f'No TCP listener on {host}:{port}')
            time.sleep(0.25)


def check_tcp_forward(listen_host, listen_port, remote_host, remote_port):
    ready = threading.Event()
    errors = []

    def backend():
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind((remote_host, remote_port))
            srv.listen(5)
            srv.settimeout(10)
            ready.set()
            try:
                conn, _ = srv.accept()
                with conn:
                    data = conn.recv(1024)
                    conn.sendall(b'echo:' + data)
            except OSError as exc:
                errors.append(exc)

    t = threading.Thread(target=backend, daemon=True)
    t.start()
    assert ready.wait(5), 'TCP backend failed to start'

    deadline = time.monotonic() + 10
    while True:
        try:
            with socket.create_connection((listen_host, listen_port), timeout=2) as cli:
                cli.settimeout(3)
                cli.sendall(b'realm-tcp-ok')
                resp = cli.recv(1024)
                assert resp == b'echo:realm-tcp-ok', f'Unexpected TCP reply: {resp!r}'
                break
        except (OSError, AssertionError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.3)

    t.join(timeout=5)
    assert not errors, f'TCP backend error: {errors}'


def check_udp_forward(listen_host, listen_port, remote_host, remote_port):
    ready = threading.Event()
    errors = []

    def backend():
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as srv:
            srv.bind((remote_host, remote_port))
            srv.settimeout(10)
            ready.set()
            try:
                data, addr = srv.recvfrom(1024)
                srv.sendto(b'udp:' + data, addr)
            except OSError as exc:
                errors.append(exc)

    t = threading.Thread(target=backend, daemon=True)
    t.start()
    assert ready.wait(5), 'UDP backend failed to start'

    deadline = time.monotonic() + 10
    while True:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as cli:
                cli.settimeout(2)
                cli.sendto(b'realm-udp-ok', (listen_host, listen_port))
                resp, _ = cli.recvfrom(1024)
                assert resp == b'udp:realm-udp-ok', f'Unexpected UDP reply: {resp!r}'
                break
        except (OSError, AssertionError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.3)

    t.join(timeout=5)
    assert not errors, f'UDP backend error: {errors}'


def check_env(key, expected):
    pids = processes()
    assert pids, 'No realm process found for environ check'
    raw = Path(f'/proc/{pids[0]}/environ').read_bytes().split(b'\x00')
    env = {}
    for item in raw:
        if b'=' in item:
            k, v = item.split(b'=', 1)
            env[k.decode(errors='replace')] = v.decode(errors='replace')
    assert env.get(key) == expected, f'Expected {key}={expected!r}, got {env.get(key)!r}'


action = sys.argv[1]
if action == 'wait-tcp':
    wait_port(sys.argv[2], int(sys.argv[3]))
elif action == 'tcp':
    check_tcp_forward(sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5]))
elif action == 'udp':
    check_udp_forward(sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5]))
elif action == 'env':
    check_env(sys.argv[2], sys.argv[3])
elif action == 'crash':
    pids = processes()
    assert pids, 'No realm process to terminate'
    for pid in pids:
        os.kill(pid, signal.SIGKILL)
elif action == 'running':
    assert processes(), 'Expected realm process to be running'
elif action == 'stopped':
    assert not processes(), f'realm still running: {processes()}'
else:
    raise AssertionError(f'Unknown assertion: {action}')
