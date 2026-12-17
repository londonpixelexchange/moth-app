#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Identical black-box PTY workload, launched inside each compared terminal."""
import argparse
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import statistics
import struct
import termios
import time
import tty


def save(path, value):
    temp=path.with_suffix('.tmp');temp.write_text(json.dumps(value,indent=2)+'\n');temp.replace(path)


def payloads(lines=65536):
    plain=[];ansi=[];unicode=[]
    for i in range(lines):
        text=(f'{i:06d} '+('moth terminal benchmark '*4)[:72]).encode()+b'\r\n'
        plain.append(text)
        ansi.append(f'\x1b[38;2;{i%256};{(i*7)%256};{(i*13)%256}m'.encode()+text+b'\x1b[0m')
        if i<lines//2:unicode.append((f'{i:06d} λ界 café → 🦋 '+('mixed Unicode text '*2)+'\r\n').encode())
    grid=[];sparse=[]
    for frame in range(max(10,lines//128)):
        grid.append(b'\x1b[H'+b''.join(f'\x1b[{row};1H\x1b[38;2;{frame%256};{row*7%256};80m{frame:06d} '.encode()+b'grid repaint '*6 for row in range(1,31)))
        sparse.append(f'\x1b[{frame%30+1};1H{frame:08d} sparse row update\x1b[K'.encode())
    return {'plain_scrollback':b''.join(plain),'ansi_scrollback':b''.join(ansi),
            'plain_alternate':b''.join(plain),'ansi_alternate':b''.join(ansi),
            'unicode_alternate':b''.join(unicode),'grid_updates':b''.join(grid),
            'sparse_updates':b''.join(sparse)}


def write_all(fd, data):
    view=memoryview(data)
    while view:
        n=os.write(fd,view[:65536])
        if n<=0:raise RuntimeError('PTY write made no progress')
        view=view[n:]


def barrier(fd, timeout=30):
    # A deterministic marker position distinguishes an actual response from
    # residual keyboard input. The marker and query follow the entire payload.
    write_all(fd,b'\x1b[3;7H\x1b[6n')
    end=time.monotonic()+timeout;response=b''
    while time.monotonic()<end:
        ready,_,_=select.select([fd],[],[],min(.1,max(0,end-time.monotonic())))
        if ready:
            part=os.read(fd,4096)
            if not part:raise RuntimeError('PTY closed before cursor-position response')
            response+=part
            matches=re.findall(rb'\x1b\[(\d+);(\d+)R',response)
            if matches:
                if matches[-1]!=(b'3',b'7'):raise RuntimeError('Incorrect cursor-position response: '+repr(response))
                if response!=b'\x1b[3;7R':raise RuntimeError('Unexpected input during timing: '+repr(response))
                return response.decode('ascii',errors='backslashreplace')
    raise RuntimeError('No terminal response before timeout')


def distribution(samples):
    ordered=sorted(samples)
    return {'samples':samples,'p50Milliseconds':statistics.median(samples),
            'p95Milliseconds':ordered[min(len(ordered)-1,int(len(ordered)*.95))],
            'minMilliseconds':min(samples),'maxMilliseconds':max(samples)}


def reset_screen(fd, alternate):
    write_all(fd, b'\x1b[?1049l\x1b[0m\x1b[2J\x1b[H'
              + (b'\x1b[?1049h' if alternate else b'') + b'\x1b[?25l')
    barrier(fd)
    time.sleep(.1)


def time_burst(fd, payload, metrics):
    before = metrics()
    start = time.perf_counter_ns()
    write_all(fd, payload)
    response = barrier(fd)
    seconds = (time.perf_counter_ns() - start) / 1e9
    after = metrics()
    return {'seconds': seconds, 'response': response,
            'mainProcessCPUSecondsToParserBarrier': (after.cpu_ns - before.cpu_ns) / 1e9,
            'mainProcessPhysicalBytesAtParserBarrier': after.physical_bytes}


def repeat_bursts(fd, data, result, metrics, sequence):
    # Keep each cycle together. Timing excludes the reset and settling interval.
    samples = {name: [] for name, source in sequence}
    for _ in range(10):
        for name, source in sequence:
            reset_screen(fd, True)
            samples[name].append(time_burst(fd, data[source], metrics))
    for name, source in sequence:
        payload = result['payloads'][source]
        result['payloads'][name] = dict(payload)
        seconds = statistics.median(s['seconds'] for s in samples[name])
        result['stages'].append({
            'name': name, **payload, 'alternateScreen': True,
            'sampleCount': len(samples[name]), 'samples': samples[name],
            'seconds': seconds, 'mibPerSecond': payload['bytes'] / 1048576 / seconds,
            'response': samples[name][-1]['response'],
            'scope': 'Ten cycles of ' + ' then '.join(src for _, src in sequence)
                     + ' with a screen reset and 100 ms pause before each burst.'
        })


class Metrics(ctypes.Structure):
    _fields_=[(name,ctypes.c_uint64) for name in ['cpu_ns','physical_bytes','resident_bytes','peak_physical_bytes','interrupt_wakeups','package_idle_wakeups','energy_nj']]+[('process_start_seconds',ctypes.c_double),('energy_supported',ctypes.c_int)]


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--folder',type=Path,required=True);parser.add_argument('--adapter',required=True);parser.add_argument('--lines',type=int,default=65536);parser.add_argument('--round',type=int,default=1)
    args=parser.parse_args();folder=args.folder;folder.mkdir(parents=True,exist_ok=True)
    result={'protocolVersion':2,'workerPID':os.getpid(),'parentPID':os.getppid(),'tty':os.ttyname(1),'adapter':args.adapter,'round':args.round,'term':os.environ.get('TERM'),'stages':[],'complete':False}
    fd=os.open('/dev/tty',os.O_RDWR);old=termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        data=payloads(args.lines)
        result['payloads']={key:{'bytes':len(value),'sha256':hashlib.sha256(value).hexdigest()} for key,value in data.items()}
        save(folder/'ready.json',result)
        deadline=time.monotonic()+90
        while not (folder/'go.json').exists():
            if time.monotonic()>deadline:raise RuntimeError('Controller did not start trial')
            time.sleep(.02)
        control=json.loads((folder/'go.json').read_text());app_pid=control['appPID']
        lib=ctypes.CDLL(control['metricsLibrary']);lib.moth_benchmark_metrics.argtypes=[ctypes.c_int,ctypes.POINTER(Metrics)]
        def metrics():
            value=Metrics()
            if lib.moth_benchmark_metrics(app_pid,ctypes.byref(value))!=0:raise RuntimeError('Cannot sample terminal process')
            return value
        rows,cols,yp,xp=struct.unpack('HHHH',fcntl.ioctl(fd,termios.TIOCGWINSZ,b'\0'*8))
        result.update(rows=rows,cols=cols,ttyXPixels=xp,ttyYPixels=yp,appPID=app_pid)
        if (rows,cols)!=(30,100):raise RuntimeError(f'Expected 100x30 viewport, got {cols}x{rows}')
        barrier(fd)
        # Warm parsing, shaping and font caches before timed output.
        warm=payloads(128)
        write_all(fd,b'\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H'+warm['ansi_alternate']+warm['unicode_alternate']);barrier(fd);time.sleep(.3)
        names=list(data);offset=(args.round-1)%len(names);names=names[offset:]+names[:offset]
        for name in names:
            alternate=name not in ('plain_scrollback','ansi_scrollback')
            reset_screen(fd, alternate)
            save(folder/'progress.json',{'phase':name})
            sample = time_burst(fd, data[name], metrics)
            result['stages'].append({'name': name, **result['payloads'][name], **sample,
                                     'mibPerSecond': len(data[name]) / 1048576 / sample['seconds'],
                                     'alternateScreen': alternate})
            save(folder/'result.json',result)
        save(folder/'progress.json', {'phase': 'repeated_sparse_updates'})
        repeat_bursts(fd, data, result, metrics, [('repeated_sparse_updates', 'sparse_updates')])
        save(folder/'progress.json', {'phase': 'repeated_grid_updates'})
        repeat_bursts(fd, data, result, metrics, [('repeated_grid_updates', 'grid_updates'),
                                                 ('repeated_sparse_after_grid', 'sparse_updates')])
        save(folder/'result.json', result)
        for name,load in [('idle_response',b''),('response_after_8k_output',data['ansi_alternate'][:8192].rsplit(b'\r\n',1)[0]+b'\r\n\x1b[0m')]:
            samples=[]
            write_all(fd,b'\x1b[?1049h\x1b[0m\x1b[2J');barrier(fd)
            for _ in range(100):
                start=time.perf_counter_ns();write_all(fd,load);barrier(fd);samples.append((time.perf_counter_ns()-start)/1e6)
                time.sleep(.002)
            result['stages'].append({'name':name,'outputBytesPerSample':len(load),**distribution(samples)})
        end_rows,end_cols,_,_=struct.unpack('HHHH',fcntl.ioctl(fd,termios.TIOCGWINSZ,b'\0'*8))
        if (end_rows,end_cols)!=(rows,cols):raise RuntimeError('Viewport changed during trial')
        result['complete']=True;save(folder/'result.json',result)
        write_all(fd,b'\x1b[0m\x1b[?1049l\x1b[2J\x1b[HComparison completed. Waiting for controller.\r\n')
        deadline=time.monotonic()+30
        while not (folder/'release').exists() and time.monotonic()<deadline:time.sleep(.02)
    except Exception as error:
        result['error']=str(error);save(folder/'result.json',result)
        raise
    finally:
        write_all(fd,b'\x1b[0m\x1b[?25h\x1b[?1049l');termios.tcsetattr(fd,termios.TCSANOW,old);os.close(fd)


if __name__=='__main__':main()
