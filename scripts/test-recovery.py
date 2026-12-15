#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

"""Exercise the actual bundled PTY helper, including loss of its launching client.

Uses an isolated temporary folder and /bin/sh; never touches Moth preferences.
"""
import array
import json
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

APP = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / 'Build/Moth.app/Contents/MacOS/MothSessionBroker').resolve()

def send(sock, kind, body=b''):
    sock.sendall(kind.encode() + struct.pack('!I', len(body)) + body)

def exact(sock, n):
    result = b''
    while len(result) < n:
        more = sock.recv(n-len(result))
        if not more:
            raise EOFError('session disconnected')
        result += more
    return result

def receive(sock):
    header = exact(sock, 5)
    return chr(header[0]), exact(sock, struct.unpack('!I', header[1:])[0])

def connect(path):
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(5)
    sock.connect(str(path)); send(sock,'B')
    kind, body = receive(sock)
    assert kind == 'H' and len(body) == 20
    return sock, struct.unpack('!IIIII', body)

def collect(sock, marker=None, replay=False):
    result = b''; kinds = []; deadline = time.monotonic()+8
    while time.monotonic() < deadline:
        kind, body = receive(sock); kinds.append(kind)
        if kind in ('O', 'P'):
            assert len(body) >= 8
            result += body[8:]
            if kind == 'O' and b'\x1b[6n' in body[8:]: send(sock,'I',b'\x1b[1;1R')
            if kind == 'O' and b'\x1b[c' in body[8:]: send(sock,'I',b'\x1b[?1;2c')
            send(sock, 'A', body[:8])
        if replay and kind == 'E':
            return result, kinds
        if marker and marker in result:
            return result, kinds
    raise AssertionError(f'timed out waiting for {marker!r}: {result[-500:]!r}')

def wait_path(path):
    deadline = time.monotonic()+15
    while not path.exists():
        if time.monotonic() > deadline: raise AssertionError('helper did not start')
        time.sleep(.01)

def driver(root):
    # This process represents the GUI: it starts its helper, then is killed by the test.
    helper = subprocess.Popen([str(APP), '--session-broker', str(root/'pty'), '24', '80', '/bin/sh'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env={**os.environ,'TERM':'xterm-256color','COLORTERM':'truecolor','PS1':'moth-test$ '})
    (root/'helper.json').write_text(json.dumps({'helper':helper.pid}))
    wait_path(root/'pty')
    print('Helper listening',flush=True)
    sock, info = connect(root/'pty'); initial, _ = collect(sock, replay=True)
    if b'moth-test$ ' not in initial: collect(sock,b'moth-test$ ')
    send(sock,'I',b'set +H; stty -echo\r')
    collect(sock,b'moth-test$ ')
    print('Connected',info,flush=True)
    send(sock,'I', b"stty -echo; printf 'SHELL=%s\\n' $$; (sleep 1; printf 'BACKGROUND_DONE\\n'; sleep 20) & printf 'JOB=%s\\n' $!; sleep 2; printf 'FOREGROUND_DONE\\n'\r")
    output, _ = collect(sock, b'JOB=')
    print('Output',repr(output),flush=True)
    # Finish any partial JOB line before publishing the IDs.
    while not any(line.startswith(b'JOB=') and line[4:].strip().isdigit() for line in output.splitlines()):
        more, _ = collect(sock, b'\n'); output += more
    job = int(next(line.split(b'=')[1] for line in output.splitlines() if line.startswith(b'JOB=') and line[4:].strip().isdigit()))
    (root/'ready.json').write_text(json.dumps({'helper': helper.pid, 'shell': info[0], 'job': job}))
    while True: time.sleep(1)

if len(sys.argv) > 2 and sys.argv[2] == '--driver':
    driver(Path(sys.argv[3])); sys.exit(0)

checks = {}
with tempfile.TemporaryDirectory(prefix='moth-recovery-', dir='/tmp') as directory:
    root = Path(directory)
    gui = subprocess.Popen([sys.executable, __file__, str(APP), '--driver', str(root)])
    info = None; sock = None
    try:
        wait_path(root/'ready.json'); info = json.loads((root/'ready.json').read_text())
        os.kill(gui.pid, signal.SIGKILL); gui.wait()
        time.sleep(2.3)
        for key in ('helper', 'shell', 'job'): os.kill(info[key], 0)
        checks['helperShellAndBackgroundJobSurviveClientSIGKILL'] = True
        sock, hello = connect(root/'pty')
        checks['reattachesToOriginalShellPID'] = hello[0] == info['shell']
        output, kinds = collect(sock, replay=True)
        checks['replaysAcknowledgedOutputWithoutRepeatingReplies'] = 'P' in kinds
        checks['retainsOutputProducedWhileDisconnected'] = b'BACKGROUND_DONE' in output and b'FOREGROUND_DONE' in output
        send(sock, 'R', struct.pack('!II', 33, 101))
        send(sock, 'I', b"printf 'REATTACHED=%s\\n' $$; stty size\r")
        output, _ = collect(sock, b'33 101')
        checks['inputAndResizeWorkAfterReattachment'] = f'REATTACHED={info["shell"]}'.encode() in output
        send(sock, 'I', b"printf '\\033[?1049h\\033[31mALT_RECOVERY\\033[0m'; printf '\\033[6n'\r")
        output, _ = collect(sock, b'ALT_RECOVERY')
        # ACKs must reach the helper before simulating another disconnect.
        time.sleep(.1); sock.close(); sock = None; time.sleep(.15)
        sock, hello = connect(root/'pty'); output, kinds = collect(sock, replay=True)
        checks['replaysAlternateScreenAndANSISequences'] = b'\x1b[?1049h' in output and b'\x1b[31mALT_RECOVERY' in output and b'\x1b[6n' in output
        # An unrelated second GUI must not steal an already attached session.
        rejected = socket.socket(socket.AF_UNIX); rejected.settimeout(2); rejected.connect(str(root/'pty')); send(rejected,'B')
        checks['rejectsConcurrentSecondClient'] = rejected.recv(1) == b''; rejected.close()
        mode = (root/'pty').stat().st_mode & 0o777
        checks['sessionSocketIsPrivate'] = mode == 0o600
        send(sock, 'T'); sock.close(); sock = None
        deadline = time.monotonic()+4
        while (root/'pty').exists() and time.monotonic() < deadline: time.sleep(.02)
        checks['explicitCloseRemovesSocket'] = not (root/'pty').exists()
        # The socket is removed before the helper finishes waiting for the shell.
        # Give signal delivery and child reaping their own bounded deadline.
        for key, check in [('shell','explicitCloseEndsShell'),('job','explicitCloseEndsBackgroundJob')]:
            deadline = time.monotonic()+4
            while True:
                try: os.kill(info[key],0)
                except ProcessLookupError: checks[check] = True; break
                if time.monotonic() >= deadline:
                    checks[check] = False
                    subprocess.run(['ps','-o','pid,ppid,pgid,stat,comm','-p',str(info[key])])
                    break
                time.sleep(.02)
    finally:
        if sock: sock.close()
        if gui.poll() is None: gui.kill(); gui.wait()
        if info is None and (root/'helper.json').exists(): info = json.loads((root/'helper.json').read_text())
        if info:
            for key in ('job','shell','helper'):
                if key not in info: continue
                try: os.kill(info[key],signal.SIGKILL)
                except ProcessLookupError: pass
with tempfile.TemporaryDirectory(prefix='moth-recovery-hangup-',dir='/tmp') as directory:
    root = Path(directory)
    path = root/'pty'
    # The shell needs its controlling terminal during hangup to finish job
    # control. Simulate a short exit handler and use the app's stop handshake.
    script = """import os, signal, sys, time
from pathlib import Path
root = Path(sys.argv[1])
def hangup(signum, frame):
    time.sleep(.02)
    # The foreground group can still be reported after PTY disconnection.
    if os.tcgetpgrp(0) == os.getpgrp() and os.write(1, b'exit') == 4:
        (root/'finished').touch()
    os._exit(0)
signal.signal(signal.SIGHUP, hangup)
(root/'ready').touch()
signal.pause()
"""
    helper = subprocess.Popen([str(APP),'--session-broker',str(path),'24','80',sys.executable,'-c',script,str(root)],
                              stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:
        wait_path(root/'ready')
        with socket.socket(socket.AF_UNIX) as stop:
            stop.connect(str(path))
            send(stop,'T')
        helper.wait(timeout=3)
        checks['explicitStopPreservesTerminalDuringShellHangup'] = (root/'finished').exists()
    finally:
        if helper.poll() is None: helper.kill(); helper.wait()

with tempfile.TemporaryDirectory(prefix='moth-recovery-exit-',dir='/tmp') as directory:
    path = Path(directory)/'pty'
    helper = subprocess.Popen([str(APP),'--session-broker',str(path),'24','80','/bin/sh','-c',"printf 'FINAL_OUTPUT\\n'; sleep 0.2; exit 7"],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:
        wait_path(path); time.sleep(.4); sock, hello = connect(path)
        output, _ = collect(sock,replay=True)
        kind, body = receive(sock)
        checks['recoversFinalOutputAndExitCodeWhileDisconnected'] = b'FINAL_OUTPUT' in output and kind == 'X' and struct.unpack('!I',body)[0] == 7
        sock.close(); helper.wait(timeout=3)
    finally:
        if helper.poll() is None: helper.kill(); helper.wait()
with tempfile.TemporaryDirectory(prefix='moth-recovery-history-',dir='/tmp') as directory:
    path = Path(directory)/'pty'
    script = """import os,tty
tty.setraw(0)
os.write(1,b'READY')
for block in (bytes(range(256))*256, os.urandom(65536), b'Z'*65536):
    os.read(0,1)
    for _ in range(32):
        view = memoryview(block)
        while view:
            view = view[os.write(1,view):]
os.read(0,1)
os.write(1,b'!')
os.read(0,1)
"""
    helper = subprocess.Popen([str(APP),'--session-broker',str(path),'24','80',sys.executable,'-c',script],
                              stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    sock = None
    try:
        wait_path(path)
        sock, hello = connect(path)
        packets = []
        ready = bytearray()
        replay_done = False
        while len(ready) < 5 or not replay_done:
            kind, body = receive(sock)
            assert kind in ('O','E')
            if kind == 'E':
                replay_done = True
            else:
                ready.extend(body[8:])
                packets.append(('P',body))
        assert ready == b'READY'
        for i in range(3):
            resize = struct.pack('!II',25+i,80+i)
            send(sock,'R',resize)
            packets.append(('R',resize))
            send(sock,'I',b'g')
            remaining = 2*1024*1024
            while remaining > 0:
                kind, body = receive(sock)
                assert kind == 'O' and len(body) > 8
                remaining -= len(body)-8
                packets.append(('P' if i == 0 else 'O',body))
            assert remaining == 0
            if i == 0: send(sock,'A',body[:8])
        # Abandon a replay partway through the history, then reconnect.
        time.sleep(.4)
        sock.close()
        sock, _ = connect(path)
        assert receive(sock) == packets[0]
        for attempt in range(2):
            sock.close()
            sock, status = connect(path)
            assert status[0] == hello[0] and status[4] == 0
            for packet in packets: assert receive(sock) == packet
            assert receive(sock) == ('E',b'')
            if attempt == 0:
                # Advance through both compacted and plain packets. A new
                # live byte confirms the ACK reached the broker before close.
                send(sock,'A',packets[-1][1][:8])
                send(sock,'I',b'g')
                kind, body = receive(sock)
                assert kind == 'O' and body[8:] == b'!'
                packets = [('P' if k == 'O' else k, v) for k,v in packets]
                packets.append((kind,body))
        checks['idleHistoryPreservesPacketBoundariesAndAcknowledgements'] = True
    finally:
        if sock:
            try: send(sock,'T')
            except OSError: pass
            sock.close()
        try: helper.wait(timeout=3)
        except subprocess.TimeoutExpired: helper.kill(); helper.wait()
with tempfile.TemporaryDirectory(prefix='moth-recovery-bound-',dir='/tmp') as directory:
    path=Path(directory)/'pty'; done=Path(directory)/'ready'
    # Allow the first block to compact, then evict part of it with a second
    # burst. The limit applies to the original sizes of both blocks.
    script=f"dd if=/dev/zero bs=65536 count=512 2>/dev/null; sleep 1; dd if=/dev/zero bs=65536 count=588 2>/dev/null; touch '{done}'; sleep 30"
    helper=subprocess.Popen([str(APP),'--session-broker',str(path),'24','80','/bin/sh','-c',script],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:
        wait_path(done); sock,hello=connect(path); retained=0
        while True:
            kind,body=receive(sock)
            if kind in ('O','P'): retained+=len(body)-8
            if kind=='E': break
        checks['recoveryJournalIsBoundedAndReportsTruncation']=hello[4]==1 and 63*1024*1024<retained<=64*1024*1024
        send(sock,'T'); sock.close(); helper.wait(timeout=3)
    finally:
        if helper.poll() is None: helper.kill(); helper.wait()
with tempfile.TemporaryDirectory(prefix='moth-recovery-bulk-input-',dir='/tmp') as directory:
    path=Path(directory)/'pty'
    script="""import os,threading,tty

tty.setraw(0)
os.write(1,b'READY')
os.read(0,1)
def output():
    while True: os.write(1,b'A'*65536)
threading.Thread(target=output,daemon=True).start()
os.read(0,1)
os.write(1,b'\x01')
os.read(0,1)
"""
    helper=subprocess.Popen([str(APP),'--session-broker',str(path),'24','80',sys.executable,'-c',script],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    sock=None;child=None
    try:
        wait_path(path);sock,hello=connect(path);child=hello[0]
        output,_=collect(sock,replay=True)
        if b'READY' not in output: collect(sock,b'READY')
        send(sock,'I',b'g');received=0
        while received<65536:
            kind,body=receive(sock)
            if kind=='O': received+=len(body)-8;send(sock,'A',body[:8])
        send(sock,'I',b'x');deadline=time.monotonic()+2;responsive=False
        while time.monotonic()<deadline:
            kind,body=receive(sock)
            if kind=='O':
                send(sock,'A',body[:8])
                if b'\x01' in body[8:]: responsive=True;break
        checks['inputRemainsResponsiveDuringContinuousOutput']=responsive
    finally:
        if sock:
            try: send(sock,'T')
            except OSError: pass
            sock.close()
        try: helper.wait(timeout=3)
        except subprocess.TimeoutExpired:
            # Only a stalled helper needs emergency fixture cleanup. A helper
            # which exits normally has already reaped its PTY child.
            if child:
                try: os.killpg(child,signal.SIGKILL)
                except ProcessLookupError: pass
            helper.kill();helper.wait()
def receive_input_descriptor(sock, nonce):
    header, ancillary, flags, _ = sock.recvmsg(5, socket.CMSG_SPACE(4))
    received = []
    try:
        for level, kind, data in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                values = array.array('i'); values.frombytes(data[:len(data)//values.itemsize*values.itemsize])
                received.extend(values)
        assert not flags and len(received) == 1
        header += exact(sock, 5-len(header))
        assert header == b'F\0\0\0\10' and exact(sock, 8) == nonce
        os.set_inheritable(received[0], False)
        return received.pop()
    finally:
        for fd in received: os.close(fd)

with tempfile.TemporaryDirectory(prefix='moth-direct-input-') as folder:
    root = Path(folder); sock = None; descriptors = []
    command = """import os,tty,fcntl,termios,struct
tty.setraw(0)
def read(n):
    result=b''
    while len(result)<n:
        more=os.read(0,n-len(result))
        if not more: raise EOFError()
        result+=more
    return result
os.write(1,b'READY')
os.write(1,b'ORDER:'+read(6))
assert read(1)==b's'
rows,cols,_,_=struct.unpack('HHHH',fcntl.ioctl(0,termios.TIOCGWINSZ,b'\\0'*8))
os.write(1,('SIZE:%d:%d'%(rows,cols)).encode())
assert read(1)==b'q'
os._exit(7)
"""
    helper = subprocess.Popen([str(APP),'--session-broker',str(root/'pty'),'24','80',sys.executable,'-c',command],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:
        wait_path(root/'pty'); sock, _ = connect(root/'pty')
        initial, _ = collect(sock,replay=True)
        if b'READY' not in initial: collect(sock,b'READY')
        send(sock,'I',b'abc'); nonce=struct.pack('!Q',1); send(sock,'F',nonce)
        direct=receive_input_descriptor(sock,nonce); descriptors.append(direct)
        assert os.write(direct,b'def')==3
        output,_=collect(sock,b'ORDER:abcdef')
        checks['directInputFollowsPreviouslyQueuedBytes']=b'ORDER:abcdef' in output
        send(sock,'R',struct.pack('!II',31,93)); nonce=struct.pack('!Q',2);send(sock,'F',nonce)
        direct=receive_input_descriptor(sock,nonce);descriptors.append(direct)
        assert os.write(direct,b's')==1
        output,_=collect(sock,b'SIZE:31:93')
        checks['directInputGrantPreservesResizeOrder']=b'SIZE:31:93' in output
        for fd in descriptors: os.close(fd)
        descriptors=[];sock.close();sock,_=connect(root/'pty')
        replay,kinds=collect(sock,replay=True)
        checks['directInputOutputRemainsInRecoveryJournal']=b'ORDER:abcdef' in replay and b'SIZE:31:93' in replay and 'F' not in kinds
        nonce=struct.pack('!Q',3);send(sock,'F',nonce)
        direct=receive_input_descriptor(sock,nonce);descriptors.append(direct);assert os.write(direct,b'q')==1
        kind,body=receive(sock)
        checks['directInputRetainsRealExitStatus']=kind=='X' and struct.unpack('!I',body)[0]==7
    finally:
        for fd in descriptors: os.close(fd)
        if sock:
            try: send(sock,'T')
            except OSError: pass
            sock.close()
        try: helper.wait(timeout=3)
        except subprocess.TimeoutExpired: helper.kill();helper.wait()

print(json.dumps(checks,indent=2))
failed = [name for name, passed in checks.items() if not passed]
print(f'{len(checks)-len(failed)}/{len(checks)} process recovery checks passed')
if failed: sys.exit(1)
