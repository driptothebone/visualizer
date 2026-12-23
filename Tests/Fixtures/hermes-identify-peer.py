"""Disposable read-only identify peer. Never imports or starts Hermes."""
import hashlib
import json
import os
from pathlib import Path
import socket
import sqlite3
import sys
import tempfile
import time

home = Path(sys.argv[1]).resolve()
boot = sys.argv[2]
# Swift injects a process-table observation on Linux. Read the actual kernel
# fingerprint for the socket's PID on both systems.
if sys.platform == 'darwin':
    import ctypes
    class ProcBSDInfo(ctypes.Structure):
        _fields_ = [('prefix', ctypes.c_byte * 120),
                    ('start_seconds', ctypes.c_uint64), ('start_microseconds', ctypes.c_uint64)]
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    info = ProcBSDInfo()
    assert libproc.proc_pidinfo(os.getpid(), 3, 0, ctypes.byref(info), ctypes.sizeof(info)) == ctypes.sizeof(info)
    start = info.start_seconds * 100 + info.start_microseconds // 10000
else:
    start = int(Path('/proc/self/stat').read_text().rsplit(')', 1)[1].split()[19])

# Bind under the adapter's scratch directory, including stock long-path
# discovery. Python's socket API needs an absolute path shorter than sun_path.
os.umask(0o077)
control = home / 'gateway.sock'
parent = None
if len(os.fsencode(control)) >= 103:
    name = 'hermes-gw-' + hashlib.sha256(os.fsencode(home)).hexdigest()[:16]
    # A test run's own TMPDIR can be too long for a socket as well (check-all
    # nests one under macOS's per-user folder). /tmp always fits; the folder
    # is private to this user and `stop` removes it.
    for base in (tempfile.gettempdir(), '/tmp'):
        parent = Path(base).resolve() / name
        control = parent / 'control.sock'
        if len(os.fsencode(control)) < 103:
            break
    parent.mkdir(mode=0o700)
    (home / 'gateway.sock.path').write_text(str(control))

with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
    # A relative bind also works when macOS's scratch prefix is long; tests
    # that need a shortened path use their isolated, shorter fixture TMPDIR.
    listener.bind(str(control))
    os.chmod(control, 0o600)
    listener.listen(4)
    listener.settimeout(0.2)
    (home / 'identify-fixture-ready.json').write_text(json.dumps({'pid': os.getpid(), 'start_time': start}))

    def publish(name, value):
        staged = home / (name + '.tmp')
        staged.write_text(json.dumps(value))
        os.replace(staged, home / name)

    # One entry per finished request, so a test can wait for the answer to
    # its own scan instead of assuming it already happened.
    replies = []
    # Exits on parent cleanup; hard bound if an assertion aborts the test.
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        try:
            peer, _ = listener.accept()
        except socket.timeout:
            continue
        with peer:
            peer.settimeout(0.2)
            committed = delivered = False
            try:
                request = json.loads(peer.makefile('rb').readline(1024))
                assert request == {'protocol': 1, 'verb': 'identify', 'id': 1}
                # A test can hold replies back, as a loaded machine does.
                slow = home / 'identify-fixture-delay.json'
                if slow.exists():
                    delay = json.loads(slow.read_text())
                    if delay['count'] > 1:
                        publish(slow.name, dict(delay, count=delay['count'] - 1))
                    else:
                        slow.unlink()
                    time.sleep(delay['seconds'])
                config = json.loads((home / 'identify-fixture-response.json').read_text())
                pending = home / 'identify-fixture-commit.json'
                if pending.exists():
                    write = json.loads(pending.read_text())
                    db = sqlite3.connect(write['db'])
                    try:
                        db.execute(write['sql'])
                        db.commit()
                    finally:
                        db.close()
                    pending.unlink()
                    committed = True
                result = dict(kind='hermes-gateway', pid=os.getpid(), start_time=start, hermes_home=str(home),
                              instance_id=boot, authority_epoch=config['epoch'], runtime_protocol=1,
                              state='ready', served_profiles=[{'home': str(Path(p).resolve())} for p in config['homes']])
                peer.sendall((json.dumps(dict(ok=True, protocol=1, id=1, result=result)) + '\n').encode())
                # The scanner closes as soon as it has read the reply line. It
                # gave up first if it had already gone (EPIPE above), if it
                # closed with the reply unread (ECONNRESET on Linux) or if it
                # never closes.
                peer.settimeout(2)
                delivered = peer.recv(1) == b''
            except (OSError, ValueError):
                pass
            replies.append(dict(committed=committed, delivered=delivered))
            publish('identify-fixture-replies.json', replies)
