#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare actual terminal apps with the same external PTY/DSR worker."""
import argparse
import csv
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import shlex
import socket
import statistics
import subprocess
import sys
import time
import uuid

ROOT=Path(__file__).resolve().parents[1]
WORKER=ROOT/'scripts/terminal-comparison-worker.py'
ITERM_PROFILE=None
STATE=ROOT/'Build/ComparisonTools/state'
METRICS=ROOT/'Build/ComparisonTools/metrics.dylib'
SCOPE='External PTY output-to-cursor-response completion; includes write backpressure and parser response, excludes payload generation and app startup. Does not measure presented frames, screen FPS or keyboard-to-display latency.'
NO_ALT_HISTORY_ADAPTER='moth-recovery-no-alt-history'
RECOVERY_NATIVE_ADAPTER='moth-recovery-native'
RECOVERY_ADAPTERS=frozenset({'moth-recovery','moth-before',NO_ALT_HISTORY_ADAPTER,RECOVERY_NATIVE_ADAPTER})
NATIVE_RENDERER_ADAPTERS=frozenset({'moth-native',RECOVERY_NATIVE_ADAPTER})
HISTORY_LIMITATION='Normal-screen history is requested at 10,000 lines where supported; Apple Terminal retains its existing per-tab history policy. Moth also retains alternate-screen history by default, unlike some comparators, so alternate-screen workloads include different history bookkeeping. The separately labeled no-alt-history adapter is diagnostic only.'


def run(*args, **kwargs):return subprocess.check_output(list(map(str,args)),text=True,**kwargs).strip()
def state(*args):return json.loads(run(STATE,*args))
def save(path,value):path.write_text(json.dumps(value,indent=2,sort_keys=True)+'\n')
def apple(source):return run('/usr/bin/osascript','-e',source)
def as_string(value):return '"'+str(value).replace('\\','\\\\').replace('"','\\"')+'"'


def is_recovery_adapter(adapter):return adapter in RECOVERY_ADAPTERS


def trial_order(adapters,round_number):
    names=list(adapters)
    if not names:raise ValueError('At least one comparison adapter is required')
    # Rotating two names and then reversing even rounds cancels the rotation.
    # Alternate their order directly; preserve the existing rotation for 3+.
    if len(names)==2:return names if round_number%2 else list(reversed(names))
    offset=(round_number-1)%len(names);order=names[offset:]+names[:offset]
    return list(reversed(order)) if round_number%2==0 else order


def application_paths(moth_app,baseline_app=None):
    selected=moth_app.resolve()
    apps={name:selected for name in ['moth-metal','moth-native','moth-recovery',NO_ALT_HISTORY_ADAPTER,RECOVERY_NATIVE_ADAPTER]}
    apps.update({'ghostty':ROOT/'Build/ComparisonApps/Ghostty.app','alacritty':ROOT/'Build/ComparisonApps/Alacritty.app','iterm':Path('/Applications/iTerm.app'),'terminal':Path('/System/Applications/Utilities/Terminal.app')})
    if baseline_app:apps['moth-before']=baseline_app.resolve()
    return apps


def moth_adapter_settings(adapter):
    history_diagnostic=adapter==NO_ALT_HISTORY_ADAPTER
    renderer_diagnostic=adapter==RECOVERY_NATIVE_ADAPTER
    return {'sessionRecovery':is_recovery_adapter(adapter),'gpuAcceleration':adapter not in NATIVE_RENDERER_ADAPTERS,
            'alternateScreenScrollback':False if history_diagnostic else None,
            'alternateScreenScrollbackSource':'explicit diagnostic override' if history_diagnostic else 'application default; configuration key omitted',
            'diagnostic':history_diagnostic or renderer_diagnostic,
            'role':('diagnostic only; alternate-screen history disabled' if history_diagnostic else
                    'diagnostic only; native renderer with application-default broker/history policy' if renderer_diagnostic else
                    'actual application-default broker/GPU/history policy' if adapter in ('moth-recovery','moth-before') else 'comparison transport/renderer control')}


def moth_manifest_fields(adapters):
    names=[name for name in adapters if name.startswith('moth')]
    return {'mothTransport':{name:('session broker (default application transport)' if name in ('moth-recovery','moth-before') else
                                 'session broker (diagnostic renderer control; native renderer; default history)' if name==RECOVERY_NATIVE_ADAPTER else
                                 'session broker (diagnostic; alternate-screen history disabled)' if is_recovery_adapter(name) else
                                 'direct PTY; recovery disabled') for name in names},
            'mothAdapterSettings':{name:moth_adapter_settings(name) for name in names}}


def moth_configuration(adapter,wrapper):
    # Keep application-default history for both renderer settings. Only the
    # separately named history diagnostic overrides this root setting.
    history='alternateScreenScrollback = false\n' if adapter==NO_ALT_HISTORY_ADAPTER else ''
    return history+f'''fontName = 'Menlo-Regular'
fontSize = 14.0
scrollback = 10000
shell = {json.dumps(str(wrapper))}
showLayoutsOnLaunch = false
closeOnExit = false
[window]
frosted = false
opacity = 1.0
showBorder = false
showStatusBar = false
showTabBar = false
[background]
style = 'solid'
[cursor]
animation = 'noblink'
[updates]
checkAtLaunch = false
[advanced]
loginShell = false
sessionRecovery = {'true' if is_recovery_adapter(adapter) else 'false'}
shellIntegration = false
gpuAcceleration = {'false' if adapter in NATIVE_RENDERER_ADAPTERS else 'true'}
'''


def identity(app):
    info=plistlib.loads((app/'Contents/Info.plist').read_bytes());exe=app/'Contents/MacOS'/info['CFBundleExecutable']
    result={'app':str(app),'version':info.get('CFBundleShortVersionString'),'build':info.get('CFBundleVersion'),'bundleID':info['CFBundleIdentifier'],'executableSHA256':hashlib.sha256(exe.read_bytes()).hexdigest()}
    broker=exe.with_name('MothSessionBroker')
    if broker.is_file():result['sessionBrokerSHA256']=hashlib.sha256(broker.read_bytes()).hexdigest()
    build=app/'Contents/Resources/BuildIdentity.json'
    if build.exists():result['sourceIdentity']=json.loads(build.read_text())
    return result


def prepare_metrics():
    sources=[ROOT/'Moth/Native/MothBenchmark.c',ROOT/'Moth/Native/MothBenchmark.h']
    inputs={'sources':{str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sources},
            'compiler':run('/usr/bin/clang','--version'),'flags':['-O2','-dynamiclib']}
    stamp=METRICS.with_suffix('.build.json')
    if METRICS.exists() and stamp.exists():
        try:
            prior=json.loads(stamp.read_text())
            if prior.get('inputs')==inputs and prior.get('sha256')==hashlib.sha256(METRICS.read_bytes()).hexdigest():return
        except (ValueError,OSError):pass
    METRICS.parent.mkdir(parents=True,exist_ok=True)
    staged=METRICS.with_name(f'metrics-{os.getpid()}.dylib')
    try:
        subprocess.run(['/usr/bin/clang',*inputs['flags'],str(sources[0]),'-o',str(staged)],check=True)
        staged.replace(METRICS)
        save(stamp,{'inputs':inputs,'sha256':hashlib.sha256(METRICS.read_bytes()).hexdigest()})
    finally:
        staged.unlink(missing_ok=True)


def wait_file(path,timeout=90):
    end=time.monotonic()+timeout
    while time.monotonic()<end:
        if path.exists():return json.loads(path.read_text())
        time.sleep(.05)
    raise RuntimeError('Timeout waiting for '+str(path))


def launch(adapter,app,folder,round_number,lines):
    command=shlex.join([sys.executable,str(WORKER),'--folder',str(folder),'--adapter',adapter,'--round',str(round_number),'--lines',str(lines)])
    wrapper=folder/'worker.sh';wrapper.write_text('#!/bin/sh\nexec '+command+'\n');wrapper.chmod(0o755)
    before=state();existing={a['pid'] for a in before['apps'] if a['path']==str(app)}
    owned_window=None;owned_process=False
    if adapter=='terminal':
        owned_window=int(apple('tell application "Terminal"\nactivate\nset t to do script '+as_string('exec '+command)+'\nset font name of t to "Menlo-Regular"\nset font size of t to 14\nset number of columns of t to 100\nset number of rows of t to 30\nreturn id of front window\nend tell'))
    elif adapter=='iterm':
        owned_window=int(apple('tell application "iTerm"\nactivate\nset w to (create window with profile '+as_string(ITERM_PROFILE)+' command '+as_string(command)+')\ntell current session of w\nset columns to 100\nset rows to 30\nend tell\nreturn id of w\nend tell'))
    else:
        params=['/usr/bin/open','-n',str(app),'--stdout',str(folder/'app-stdout.log'),'--stderr',str(folder/'app-stderr.log')]
        if adapter.startswith('moth'):
            config=folder/'config.toml';config.write_text(moth_configuration(adapter,wrapper))
            params+=['--env','MOTH_CONFIG_PATH='+str(config),'--args','--self-test','--external-benchmark']
            if is_recovery_adapter(adapter):params+=['--benchmark-session-recovery']
        elif adapter=='ghostty':
            config=folder/'config.ghostty';config.write_text(f'''font-family = Menlo
font-size = 14
window-width = 100
window-height = 30
window-padding-x = 0
window-padding-y = 0
background-opacity = 1
cursor-style-blink = false
shell-integration = none
scrollback-limit-lines = 10000
auto-update = off
confirm-close-surface = false
quit-after-last-window-closed = true
command = {wrapper}
''')
            params+=['--args','--config-default-files=false','--config-file='+str(config)]
        elif adapter=='alacritty':
            config=folder/'alacritty.toml';config.write_text('''[window]
dimensions = { columns = 100, lines = 30 }
padding = { x = 0, y = 0 }
opacity = 1.0
[font]
size = 14.0
normal = { family = "Menlo", style = "Regular" }
[scrolling]
history = 10000
[cursor]
style = { shape = "Block", blinking = "Off" }
[terminal.shell]
program = '''+json.dumps(str(wrapper))+'\n')
            params+=['--args','--config-file',str(config)]
        subprocess.run(params,check=True)
        owned_process=True
    save(folder/'ownership.json',{'app':str(app),'existingPIDs':sorted(existing),'windowID':owned_window,'ownedProcess':owned_process})
    ready=wait_file(folder/'ready.json')
    # Reassert the grid after the app has finished its startup layout.
    if adapter=='iterm':apple(f'tell application "iTerm"\ntell current session of window id {owned_window}\nset columns to 100\nset rows to 30\nend tell\nend tell')
    if adapter=='iterm':
        actual_profile=apple(f'tell application "iTerm" to get profile name of current session of window id {owned_window}')
        if actual_profile!=ITERM_PROFILE:raise RuntimeError('iTerm did not load the benchmark profile')
        save(folder/'profile-evidence.json',{'name':actual_profile})
    if adapter=='terminal':
        evidence=apple(f'tell application "Terminal"\nset t to selected tab of window id {owned_window}\nreturn {{font name of t,font size of t,number of columns of t,number of rows of t}}\nend tell').split(', ')
        if evidence!=['Menlo-Regular','14','100','30']:raise RuntimeError('Terminal font/grid differs: '+str(evidence))
        save(folder/'profile-evidence.json',{'font':evidence[0],'points':int(evidence[1]),'cols':int(evidence[2]),'rows':int(evidence[3])})
    end=time.monotonic()+10;pid=None
    while time.monotonic()<end:
        current=state();candidates=[a for a in current['apps'] if a['path']==str(app) and (not owned_process or a['pid'] not in existing)]
        if candidates:
            pid=candidates[-1]['pid'];break
        time.sleep(.1)
    if pid is None:raise RuntimeError('Could not identify actual running app bundle')
    state('activate',str(pid));time.sleep(1)
    actual_executable=Path(run('/bin/ps','-p',str(pid),'-o','comm=')).resolve()
    info=plistlib.loads((app/'Contents/Info.plist').read_bytes())
    if actual_executable!=(app/'Contents/MacOS'/info['CFBundleExecutable']).resolve():raise RuntimeError('Running executable differs from selected app')
    check=state()
    if check['frontPID']!=pid or not check['windows'] or check['windows'][0]['pid']!=pid:raise RuntimeError('Benchmark window is not frontmost/uncovered')
    window=next(w for w in check['windows'] if w['pid']==pid)
    save(folder/'launch.json',{'appPID':pid,'workerPID':ready['workerPID'],'windowID':owned_window or window['id'],'stateAtStart':check,'ownedProcess':owned_process})
    return pid,owned_window,owned_process


def end_owned_recovery_sessions(folder):
    endpoint_root=Path('/tmp')/f'moth-sessions-{os.getuid()}'
    for record in (folder/'Sessions').glob('*.json'):
        try:
            data=json.loads(record.read_text());identifier=data['id']
            if str(uuid.UUID(identifier))!=identifier.lower() or record.stem!=identifier:continue
            endpoint=Path(data['socket'])
            if endpoint!=endpoint_root/identifier:continue
            with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as connection:
                connection.settimeout(2);connection.connect(str(endpoint))
                connection.sendall(b'T\0\0\0\0')
        except (ValueError,KeyError,OSError):continue


def trial(adapter,app,folder,round_number,lines,capture):
    folder.mkdir();pid=None;window=None;owned_process=False
    try:
        pid,window,owned_process=launch(adapter,app,folder,round_number,lines)
        stop=folder/'stop-watch'
        observed_window=window or next(w['id'] for w in state()['windows'] if w['pid']==pid)
        watch=subprocess.Popen([str(STATE),'watch',str(pid),str(observed_window),str(folder/'visibility.json'),str(stop)])
        try:
            save(folder/'go.json',{'appPID':pid,'metricsLibrary':str(METRICS)})
            deadline=time.monotonic()+180;last=None
            while time.monotonic()<deadline:
                if (folder/'progress.json').exists():
                    phase=json.loads((folder/'progress.json').read_text())['phase']
                    if phase!=last:print(f'{adapter} round {round_number}: {phase}',flush=True);last=phase
                report=folder/'result.json'
                if report.exists():
                    result=json.loads(report.read_text())
                    if result.get('error'):raise RuntimeError(result['error'])
                    if result.get('complete'):break
                time.sleep(.05)
            else:raise RuntimeError('Trial timed out')
        finally:stop.touch();watch.wait(timeout=10)
        visibility=json.loads((folder/'visibility.json').read_text())
        if visibility['failures']:raise RuntimeError('Visibility, power or thermal validation failed: '+str(visibility['failures']))
        if capture:
            time.sleep(.5)  # Allow presentation to settle outside the timed/parser scope.
            window_id=window or next(w['id'] for w in state()['windows'] if w['pid']==pid)
            if adapter=='iterm':
                text=apple(f'tell application "iTerm" to get contents of current session of window id {window_id}')
                if 'Comparison completed.' not in text:raise RuntimeError('Visible terminal buffer lacks completion text')
                (folder/'final-visible-text.txt').write_text(text+'\n')
            if adapter=='terminal':
                text=apple(f'tell application "Terminal" to get contents of selected tab of window id {window_id}')
                if 'Comparison completed.' not in text:raise RuntimeError('Visible terminal buffer lacks completion text')
                (folder/'final-visible-text.txt').write_text(text+'\n')
            subprocess.run(['/usr/sbin/screencapture','-x','-l',str(window_id),str(folder/'window.png')],check=True)
        result.update(appIdentity=identity(app),actualExecutablePath=run('/bin/ps','-p',str(pid),'-o','comm='),scope=SCOPE,visibility=visibility)
        save(folder/'result.json',result)
        return result
    finally:
        ownership=folder/'ownership.json'
        if ownership.exists() and pid is None:
            own=json.loads(ownership.read_text());window=own['windowID'];owned_process=own['ownedProcess']
            if owned_process:
                candidates=[a for a in state()['apps'] if a['path']==own['app'] and a['pid'] not in own['existingPIDs']]
                if len(candidates)==1:pid=candidates[0]['pid']
        (folder/'release').touch()
        time.sleep(.2)
        if is_recovery_adapter(adapter):end_owned_recovery_sessions(folder)
        if window:
            target='iTerm' if adapter=='iterm' else 'Terminal'
            subprocess.run(['/usr/bin/osascript','-e',f'tell application "{target}" to close window id {window}'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        elif owned_process and pid:
            # Only a newly launched process at the verified bundle path is owned.
            matches=[a for a in state()['apps'] if a['pid']==pid and a['path']==str(app)]
            if matches:os.kill(pid,15)


def fresh_trial(adapter, app, folder, round_number, lines, capture):
    for attempt in range(3):
        try:return trial(adapter,app,folder,round_number,lines,capture)
        except RuntimeError as error:
            if not str(error).startswith(('Visibility, power or thermal validation failed','Benchmark window is not frontmost/uncovered')) or attempt==2:raise
            folder.rename(folder.with_name(folder.name+'-rejected-'+str(time.time_ns())))
            print(f'{adapter} round {round_number}: rejected interrupted trial, retrying',flush=True)
            time.sleep(2)


REPEATED_PAYLOADS = {
    'repeated_sparse_updates': 'sparse_updates',
    'repeated_grid_updates': 'grid_updates',
    'repeated_sparse_after_grid': 'sparse_updates',
}


def validate_repeats(stage, payloads):
    name = stage['name']
    source = REPEATED_PAYLOADS[name]
    if payloads[name] != payloads.get(source) or stage.get('alternateScreen') is not True:
        raise ValueError('Repeated workload differs from original: ' + name)
    samples = stage.get('samples', [])
    if stage.get('sampleCount') != 10 or len(samples) != 10:
        raise ValueError('Expected ten bursts: ' + name)
    for sample in samples:
        duration = sample.get('seconds')
        if (sample.get('response') != '\x1b[3;7R' or type(duration) not in (int, float)
                or not math.isfinite(duration) or duration <= 0):
            raise ValueError('Invalid burst: ' + name)
    median = statistics.median(sample['seconds'] for sample in samples)
    if (stage.get('seconds') != median
            or not math.isclose(stage['mibPerSecond'], stage['bytes'] / 1048576 / median)):
        raise ValueError('Incorrect burst median or throughput: ' + name)


def validate_trial(value, adapter, app_identity, round_number):
    if value.get('complete') is not True or value.get('error'):
        raise ValueError('Incomplete or failed cross-terminal trial')
    if value.get('adapter')!=adapter or value.get('round')!=round_number or value.get('appIdentity')!=app_identity:
        raise ValueError('Cross-terminal trial identity differs')
    if (value.get('cols'),value.get('rows'))!=(100,30):
        raise ValueError('Cross-terminal viewport differs')
    payloads=value['payloads'];stages=value['stages']
    if value.get('protocolVersion') == 2 and not REPEATED_PAYLOADS.keys() <= payloads.keys():
        raise ValueError('Missing repeated workload')
    expected=set(payloads)|{'idle_response','response_after_8k_output'}
    if len(stages)!=len(expected) or {s['name'] for s in stages}!=expected:
        raise ValueError('Missing or duplicate cross-terminal workload')
    for stage in stages:
        metric='mibPerSecond' if stage['name'] in payloads else 'p50Milliseconds'
        if not isinstance(stage.get(metric),(float,int)) or not math.isfinite(stage[metric]) or stage[metric]<=0:
            raise ValueError('Invalid cross-terminal timing')
        if stage['name'] in payloads:
            if stage['bytes']!=payloads[stage['name']]['bytes'] or stage['sha256']!=payloads[stage['name']]['sha256']:
                raise ValueError('Incomplete or differing cross-terminal payload')
            if stage['response']!='\x1b[3;7R':raise ValueError('Invalid cursor-position acknowledgement')
            if stage['name'] in REPEATED_PAYLOADS:
                validate_repeats(stage, payloads)
        elif len(stage['samples'])!=100:raise ValueError('Incomplete response sample count')
    if value['visibility']['failures'] or not value['visibility']['samples']:
        raise ValueError('Invalid visibility/power observation')


def install_iterm_profile(out):
    global ITERM_PROFILE
    token=hashlib.sha256(str(out).encode()).hexdigest()[:12]
    ITERM_PROFILE='Moth comparison '+token
    profile={'Guid':str(uuid.uuid5(uuid.NAMESPACE_URL,str(out))), 'Name':ITERM_PROFILE,
        'Normal Font':'Menlo-Regular 14','Non Ascii Font':'Menlo-Regular 14','Use Non-ASCII Font':False,
        'Horizontal Spacing':1.0,'Vertical Spacing':1.0,'Scrollback Lines':10000,
        'Unlimited Scrollback':False,'Transparency':0.0,'Blur':False,'Blinking Cursor':False,
        'Columns':100,'Rows':30,'ASCII Ligatures':False,'Non-ASCII Ligatures':False}
    content=json.dumps({'Profiles':[profile]},indent=2)+'\n'
    path=Path.home()/'Library/Application Support/iTerm2/DynamicProfiles'/('moth-comparison-'+token+'.json')
    path.parent.mkdir(parents=True,exist_ok=True)
    if path.exists() and path.read_text()!=content:raise RuntimeError('Temporary profile path is occupied by another file')
    path.write_text(content);save(out/'iterm-profile.json',profile);time.sleep(1)
    return path,content


def finish_results(out,report):
    final=out/'results.json'
    save(final,report)
    checkpoint=out/'partial-results.json'
    if checkpoint.is_file() and not checkpoint.is_symlink():
        if json.loads(checkpoint.read_bytes())==json.loads(final.read_bytes())['trials']:
            checkpoint.unlink()


def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--output',type=Path,required=True);parser.add_argument('--runs',type=int,default=5);parser.add_argument('--lines',type=int,default=65536);parser.add_argument('--moth-app',type=Path,default=ROOT/'Build/Moth.app');parser.add_argument('--baseline-app',type=Path);parser.add_argument('--apps',nargs='+',default=['moth-recovery']);parser.add_argument('--capture',action='store_true');parser.add_argument('--resume',action='store_true');parser.add_argument('--allow-dirty',action='store_true')
    args=parser.parse_args();out=args.output.resolve();out.mkdir(parents=True,exist_ok=True)
    if any(out.iterdir()) and not args.resume:parser.error('Use an empty output directory or --resume')
    if args.runs<1 or args.lines<128:parser.error('Positive runs and at least 128 lines required')
    apps=application_paths(args.moth_app,args.baseline_app)
    if 'moth-before' in args.apps and not args.baseline_app:parser.error('moth-before requires --baseline-app')
    for name in args.apps:
        if name.startswith('moth'):
            info=plistlib.loads((apps[name]/'Contents/Info.plist').read_bytes())
            executable=apps[name]/'Contents/MacOS'/info['CFBundleExecutable']
            if b'--external-benchmark' not in executable.read_bytes():parser.error('Selected Moth app lacks the isolated external benchmark launch mode')
            if is_recovery_adapter(name) and b'--benchmark-session-recovery' not in executable.read_bytes():parser.error('Selected Moth app lacks the isolated recovery benchmark launch mode')
    identities={name:identity(apps[name]) for name in args.apps}
    for name,value in identities.items():
        if name.startswith('moth') and value.get('sourceIdentity',{}).get('dirty') is not False and not args.allow_dirty:parser.error('Label development builds with --allow-dirty')
    # Build diagnostics from their current source; never silently reuse a stale helper.
    prepare_metrics()
    hardware=json.loads(run('/usr/sbin/system_profiler','SPHardwareDataType','-json'))['SPHardwareDataType'][0]
    manifest={'protocolVersion':2,'scope':SCOPE,'apps':identities,'runs':args.runs,'lines':args.lines,'font':'Menlo Regular 14 pt','viewport':{'cols':100,'rows':30},'hardware':{k:hardware[k] for k in ('chip_type','machine_model','physical_memory','number_processors')},'osVersion':run('sw_vers','-productVersion'),'osBuild':run('sw_vers','-buildVersion'),'limitations':['DSR acknowledges stream processing, not GPU presentation or visual correctness of every output cell.',HISTORY_LIMITATION,'Main-process CPU/footprint exclude helpers, GPU processes and drawing after the parser barrier; diagnostic only.','App startup is excluded. Installed iTerm2/Terminal versions are compared with isolated official Ghostty/Alacritty releases.']}
    manifest['harnessSHA256']={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in [Path(__file__).resolve(),WORKER,ROOT/'scripts/terminal-comparison-state.swift',METRICS]}
    manifest['cpuDiagnosticUnits']='seconds; proc_pid_rusage Mach ticks converted using mach_timebase_info (older reports omitted this conversion)'
    manifest.update(moth_manifest_fields(args.apps))
    manifest['trialOrder']=[{'round':number,'apps':trial_order(args.apps,number)} for number in range(1,args.runs+1)]
    if (out/'manifest.json').exists() and json.loads((out/'manifest.json').read_text())!=manifest:parser.error('Resume requires the same apps, machine, workload and harness')
    save(out/'manifest.json',manifest)
    profile_path=None;profile_content=None
    if 'iterm' in args.apps:profile_path,profile_content=install_iterm_profile(out)
    awake=subprocess.Popen(['/usr/bin/caffeinate','-di','-w',str(os.getpid())]);trials=[]
    try:
        for round_number in range(1,args.runs+1):
            for adapter in trial_order(args.apps,round_number):
                folder=out/f'{adapter}-{round_number}'
                if args.resume and (folder/'result.json').exists():
                    saved=json.loads((folder/'result.json').read_text())
                    if saved.get('complete') and not saved.get('error') and 'appIdentity' in saved:
                        validate_trial(saved,adapter,identities[adapter],round_number);result=saved
                        print(f'{adapter} round {round_number}: reused validated trial',flush=True)
                    else:
                        folder.rename(folder.with_name(folder.name+'-rejected-'+str(time.time_ns())))
                        result=fresh_trial(adapter,apps[adapter],folder,round_number,args.lines,args.capture)
                else:
                    if folder.exists():folder.rename(folder.with_name(folder.name+'-rejected-'+str(time.time_ns())))
                    result=fresh_trial(adapter,apps[adapter],folder,round_number,args.lines,args.capture)
                validate_trial(result,adapter,identities[adapter],round_number)
                # Identical payloads, executable identities and geometry are mandatory.
                if result['appIdentity']!=identities[adapter]:raise RuntimeError('App changed during comparison')
                if trials and result['payloads']!=trials[0]['payloads']:raise RuntimeError('Payloads differ across trials')
                trials.append(result);save(out/'partial-results.json',trials)
    finally:
        awake.terminate();awake.wait(timeout=5)
        if profile_path and profile_path.exists() and profile_path.read_text()==profile_content:profile_path.unlink()
    rows=[]
    for name in args.apps:
        group=[t for t in trials if t['adapter']==name]
        for workload in [s['name'] for s in group[0]['stages']]:
            stages=[next(s for s in t['stages'] if s['name']==workload) for t in group]
            metric='mibPerSecond' if 'mibPerSecond' in stages[0] else 'p50Milliseconds'
            values=[s[metric] for s in stages]
            rows.append({'app':name,'version':identities[name]['version'],'build':identities[name]['build'],'workload':workload,'metric':metric,'median':statistics.median(values),'min':min(values),'max':max(values),'runs':len(values)})
    finish_results(out,{**manifest,'measuredAtUTC':datetime.datetime.now(datetime.timezone.utc).isoformat(),'trials':trials,'summary':rows})
    with (out/'comparison.csv').open('w',newline='') as f:
        writer=csv.DictWriter(f,fieldnames=list(rows[0]));writer.writeheader();writer.writerows(rows)
    for row in rows:print(f"{row['app']} {row['workload']}: {row['median']:.3f} {row['metric']}")
    print('Results: '+str(out/'results.json'))


if __name__=='__main__':main()
