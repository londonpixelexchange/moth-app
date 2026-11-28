#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run historical and feature benchmarks, keeping build identity and baseline deltas."""
import argparse
import csv
import datetime
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]
RENDER_STAGES = ['render_'+name for name in ('cached_grid','changing_styles_unicode','scrollback','inline_images','synchronized_output')]
FEATURE_STAGES = set(RENDER_STAGES+['shell_command_batch','keyboard_legacy','keyboard_kitty','parse_styled_unicode_sync'])
LEGACY_METRICS = {
    'startup': [('processToReadySeconds','seconds',False),('mainToReadySeconds','seconds',False)],
    'idle_visible': [('cpuPercentOneCore','% of one core',False),('physicalFootprintMedianBytes','bytes',False),('interruptWakeupsPerSecond','wakeups/s',False)],
    'idle_minimized': [('cpuPercentOneCore','% of one core',False),('physicalFootprintMedianBytes','bytes',False)],
    'idle_effects_disabled_after_use': [('cpuPercentOneCore','% of one core',False),('physicalFootprintMedianBytes','bytes',False)],
    'output_plain': [('mibPerSecond','MiB/s',True),('cpuSeconds','seconds',False)],
    'output_ansi': [('mibPerSecond','MiB/s',True),('cpuSeconds','seconds',False)],
    'render_visible_grid': [('meanMilliseconds','ms (CPU bitmap)',False)],
}

def write_json(path, value):
    path.write_text(json.dumps(value,indent=2,sort_keys=True,allow_nan=False)+'\n')

def finite(value):
    return isinstance(value,(float,int)) and not isinstance(value,bool) and math.isfinite(value)

def validate_feature(trial, identity, info, renderer, shell, frames, warmup, render_target="drawable", extended=False):
    if not trial.get('complete') or trial.get('error') or trial.get('phase') != 'complete':
        raise ValueError('Incomplete feature trial')
    if (trial.get('version'),str(trial.get('build')),trial.get('commit'),trial.get('dirty')) != (info['CFBundleShortVersionString'],str(info['CFBundleVersion']),identity['commit'],identity['dirty']):
        raise ValueError('Feature trial build identity differs from the selected app')
    if trial.get('protocolVersion') != 1 or trial.get('suite') != 'features' or trial.get('renderer') != renderer or trial.get('shellIntegration') is not shell or trial.get('framesPerWorkload') != frames or trial.get('warmupFrames') != warmup:
        raise ValueError('Feature trial settings differ from the requested protocol')
    if trial.get("renderTarget","drawable") != render_target: raise ValueError("Feature render target differs from requested protocol")
    stages = trial.get('stages',[])
    if trial.get('extendedWorkloads',False) != extended: raise ValueError('Feature extended-workload protocol differs')
    expected = FEATURE_STAGES | ({'render_unique_text','render_sparse_dirty'} if extended else set())
    if len(stages) != len(expected) or {s['name'] for s in stages} != expected:
        raise ValueError('Missing or duplicate feature workload')
    for stage in stages:
        if stage['name'].startswith('render_'):
            if stage['samples'] != frames or stage['warmupFrames'] != warmup:
                raise ValueError('Incomplete frame sample count')
            if renderer == 'metal' and stage['metalFrames'] < frames:
                raise ValueError('Metal fallback cannot count as GPU rendering')
            for metric in ['feed','renderWall']+(['submission','gpuDevice'] if renderer == 'metal' else [])+[key for key in ('renderWork','drawableWait') if key in stage]:
                stats = stage[metric]
                if not all(finite(stats[k]) and stats[k] >= 0 for k in ('meanMilliseconds','p50Milliseconds','p95Milliseconds','maxMilliseconds')):
                    raise ValueError('Invalid timing distribution')
                if not stats['p50Milliseconds'] <= stats['p95Milliseconds'] <= stats['maxMilliseconds']:
                    raise ValueError('Invalid timing percentiles')
            if 'referenceMeanError' in stage:
                if not finite(stage['referenceMeanError']) or not 0 <= stage['referenceMeanError'] < 0.003 or not finite(stage['referenceMismatchFraction']) or not 0 <= stage['referenceMismatchFraction'] < 0.005 or stage['verifiedPixels'] <= 0: raise ValueError('GPU pixels differ from native reference')
            if renderer == 'metal' and stage['name'] == 'render_cached_grid' and (stage['rasterizedRows'] != 0 or stage.get('rasterizedMasks',0) != 0):
                raise ValueError('Cached repaint did not reuse its row cache')
        elif stage['name'].startswith('keyboard_'):
            if not finite(stage['eventsPerSecond']) or stage['eventsPerSecond'] <= 0:
                raise ValueError('Invalid keyboard throughput')
        elif stage['name'] == 'parse_styled_unicode_sync':
            if not finite(stage['mibPerSecond']) or stage['mibPerSecond'] <= 0:
                raise ValueError('Invalid parser throughput')
        elif not finite(stage['commandsPerSecond']) or stage['commandsPerSecond'] <= 0:
            raise ValueError('Invalid shell throughput')

def median_values(trials, name, key):
    values = []
    for trial in trials:
        stage = trial if name == 'startup' else next((s for s in trial['stages'] if s['name'] == name),{})
        value = stage.get(key)
        if finite(value): values.append(value)
    return statistics.median(values) if values else None

def delta(before, after, higher_better):
    absolute = after-before
    percent = absolute/abs(before)*100 if before else None
    improvement = (-percent if not higher_better else percent) if percent is not None else None
    return {'baselineMedian':before,'currentMedian':after,'absoluteChange':absolute,'percentChange':percent,'improvementPercent':improvement}

def compare_legacy(previous, current):
    """Observed deltas remain labelled when environment differences confound them."""
    if not previous.get('trials') or not current.get('trials'):
        raise ValueError('Both legacy reports must contain trials')
    if not all(t.get('complete') and not t.get('error') for t in previous['trials']+current['trials']):
        raise ValueError('Cannot compare incomplete historical trials')
    def app_identity(report):
        first=report['trials'][0]
        return {'version':first.get('version','unknown'),'build':str(first.get('build','unknown')),
                **report.get('releaseIdentity',{}),'executableSHA256':report.get('executableSHA256'),'terminalRenderer':first.get('terminalRenderer','metal')}
    old_app,new_app=app_identity(previous),app_identity(current)
    identities={prefix+key[0].upper()+key[1:]:value for prefix,identity in [('baseline',old_app),('current',new_app)] for key,value in identity.items()}
    reasons = []
    if previous.get('hardware') != current.get('hardware'): reasons.append('hardware or OS differs')
    for key in ('quickWorkloadValidation','idleVisibleSeconds','idleMinimizedSeconds','warmupSeconds','scope','payloads'):
        if previous.get('method',{}).get(key) != current.get('method',{}).get(key): reasons.append('legacy protocol differs: '+key)
    rows = []
    for mode in sorted({t['mode'] for t in previous['trials']} & {t['mode'] for t in current['trials']}):
        old = [t for t in previous['trials'] if t['mode'] == mode]
        new = [t for t in current['trials'] if t['mode'] == mode]
        mode_reasons = list(reasons)
        for key in ('windowWidthPoints','windowHeightPoints','backingScale','terminalCols','terminalRows','scrollbackLimit','font','fontSize','reduceMotion','reduceTransparency','lowPowerMode'):
            a = {json.dumps(t.get(key),sort_keys=True) for t in old}
            b = {json.dumps(t.get(key),sort_keys=True) for t in new}
            if len(a)>1 or len(b)>1: mode_reasons.append('configuration varies between trials: '+key)
            elif a != b: mode_reasons.append('configuration differs: '+key)
        for name, metrics in LEGACY_METRICS.items():
            for key,unit,higher in metrics:
                before,after = median_values(old,name,key),median_values(new,name,key)
                if before is None or after is None: continue
                rows.append({**identities,'mode':mode,'workload':name,'metric':key,'unit':unit,'higherIsBetter':higher,
                             'baselineRuns':len(old),'currentRuns':len(new),'strictlyComparable':not mode_reasons,
                             'caveats':mode_reasons,**delta(before,after,higher)})
    return {'baselineApp':old_app,'currentApp':new_app,'baselineIdentity':previous.get('releaseIdentity'),'baselineMeasuredAtUTC':previous.get('measuredAtUTC'),
            'currentIdentity':current.get('releaseIdentity'),'summaryMethod':'Difference between per-mode trial medians; observed deltas, not causal attribution. Positive improvementPercent is better. A zero baseline has no percentage change.',
            'rows':rows}

def compare_features(trials):
    rows=[]
    targets={t.get('renderTarget','drawable') for t in trials}
    if len(targets)>1: raise ValueError('Cannot compare mixed offscreen and drawable targets')
    target=next(iter(targets),'drawable')
    for shell in (False,True):
        native=[t for t in trials if t['renderer']=='native' and t['shellIntegration'] is shell]
        metal=[t for t in trials if t['renderer']=='metal' and t['shellIntegration'] is shell]
        groups=native+metal
        names=sorted(set.intersection(*({s['name'] for s in t['stages'] if s['name'].startswith('render_')} for t in groups))) if groups else []
        for key in ('pixelsWide','pixelsHigh','backingScale','cols','rows','font','fontSize','lowPowerMode'):
            if len({json.dumps(t.get(key),sort_keys=True) for t in groups})>1: raise ValueError('Feature comparison configuration differs: '+key)
        for name in names:
            def median_render(group):
                return statistics.median(next(s for s in t['stages'] if s['name']==name)['renderWall']['p50Milliseconds'] for t in group)
            if native and metal:
                stages=[next(s for s in t['stages'] if s['name']==name) for t in groups]
                if all('contentSHA256' in s for s in stages) and len({(s['contentSHA256'],s.get('viewportRow')) for s in stages})>1: raise ValueError('Feature workload content or viewport differs: '+name)
                rows.append({'comparison':'metal_vs_native','shellIntegration':shell,'workload':name,'unit':'ms',
                             'renderTarget':target,'scope':('Matched offscreen completion: CPU bitmap versus GPU texture; includes GPU submission and completion; excludes presentation for both.' if target=='offscreen' else 'Drawable-mode diagnostic: Metal includes GPU completion and drawable acquisition, native uses an offscreen bitmap. These have different presentation scope; not a direct screen-speed comparison.'),
                             **delta(median_render(native),median_render(metal),False)})
    for renderer in ('native','metal'):
        off=[t for t in trials if t['renderer']==renderer and not t['shellIntegration']]
        on=[t for t in trials if t['renderer']==renderer and t['shellIntegration']]
        if off and on:
            rows.append({'comparison':'shell_integration_on_vs_off','renderer':renderer,'workload':'shell_command_batch','unit':'commands/s',
                         **delta(median_values(off,'shell_command_batch','commandsPerSecond'),median_values(on,'shell_command_batch','commandsPerSecond'),True)})
    return rows

def hardware():
    def command(*args): return subprocess.check_output(args,text=True).strip()
    data=json.loads(command('/usr/sbin/system_profiler','SPHardwareDataType','-json'))['SPHardwareDataType'][0]
    amount,unit=data['physical_memory'].split()
    return {'macOS':command('sw_vers','-productVersion'),'build':command('sw_vers','-buildVersion'),'architecture':platform.machine(),
            'model':data['machine_model'],'cpu':data['chip_type'],'memoryBytes':int(float(amount)*{'GB':1024**3,'TB':1024**4}[unit]),
            'logicalCPUs':int(data['number_processors'].split(':')[0].removeprefix('proc '))}

def latest_baseline():
    candidates=[]
    for path in (REPO/'Build/Benchmarks').rglob('results.json'):
        try:
            data=json.loads(path.read_text())
            if data.get('trials') and data.get('method',{}).get('quickWorkloadValidation') is False and data.get('releaseIdentity') and all(t.get('complete') for t in data['trials']):
                candidates.append((data.get('measuredAtUTC',''),path))
        except (OSError,ValueError,TypeError): pass
    return max(candidates)[1] if candidates else None

def run_trial(app, folder, renderer, shell, run, frames, warmup, identity, info, binary_hash, render_target="drawable", extended=False):
    report=folder/'result.json'
    with tempfile.TemporaryDirectory(prefix='moth-feature-bench-') as temp:
        root=Path(temp)
        params=['/usr/bin/open','-n','-W',str(app),'--stdout',str(folder/'stdout.log'),'--stderr',str(folder/'stderr.log')]
        env={'MOTH_CONFIG_PATH':str(root/'config.toml'),'MOTH_BENCH_RESULT':str(report),'MOTH_BENCH_SUITE':'features',
             'MOTH_FEATURE_GPU':'1' if renderer == 'metal' else '0','MOTH_FEATURE_SHELL':'1' if shell else '0',
             'MOTH_FEATURE_FRAMES':str(frames),'MOTH_FEATURE_WARMUP':str(warmup),'MOTH_FEATURE_TARGET':render_target,'MOTH_FEATURE_EXTENDED':'1' if extended else '0'}
        for key,value in env.items(): params += ['--env',key+'='+value]
        launch=subprocess.Popen(params+['--args','--benchmark'])
        last_phase=None; trial={}; actual_executable=None; startup_activation=None
        try:
            deadline=time.monotonic()+190
            while time.monotonic()<deadline:
                if report.exists():
                    try: trial=json.loads(report.read_text())
                    except ValueError: time.sleep(.05); continue
                    if actual_executable is None and isinstance(trial.get('pid'),int):
                        actual_executable=Path(subprocess.check_output(['/bin/ps','-p',str(trial['pid']),'-o','comm='],text=True).strip()).resolve()
                        if actual_executable != (app/'Contents/MacOS/Moth').resolve(): raise RuntimeError('Launched app executable differs from selected benchmark build')
                        # LaunchServices can leave a newly opened instance behind
                        # another app. Activate only this fresh result's verified
                        # PID, once during shell startup; never steer timed frames.
                        activation_tool=REPO/'Build/ComparisonTools/state'
                        if activation_tool.is_file() and trial.get('phase') in ('shell_ready','shell_command_batch'):
                            subprocess.run([str(activation_tool),'activate',str(trial['pid'])],stdout=subprocess.DEVNULL,check=True)
                            startup_activation={'pid':trial['pid'],'phase':trial['phase'],'policy':'one activation during startup; no timed-frame focus steering'}
                    if trial.get('phase') != last_phase:
                        last_phase=trial.get('phase');print(f'features {renderer}, shell={shell}, run {run}: {last_phase}',flush=True)
                    if trial.get('error'): raise RuntimeError(trial['error'])
                    if trial.get('complete'): break
                if launch.poll() is not None: raise RuntimeError('Feature benchmark exited early: '+(folder/'stderr.log').read_text())
                time.sleep(.05)
            else: raise RuntimeError('Feature benchmark timed out')
            if launch.wait(timeout=10) != 0: raise RuntimeError('Feature benchmark exited unsuccessfully')
            validate_feature(trial,identity,info,renderer,shell,frames,warmup,render_target,extended)
            trial.update(run=run,executableSHA256=binary_hash,actualExecutablePath=str(actual_executable),measuredAtUTC=datetime.datetime.now(datetime.timezone.utc).isoformat())
            if startup_activation: trial['startupActivation']=startup_activation
            write_json(report,trial)
            return trial
        finally:
            if launch.poll() is None:
                pid=trial.get('pid')
                if isinstance(pid,int):
                    try:
                        actual=subprocess.check_output(['/bin/ps','-p',str(pid),'-o','comm='],text=True).strip()
                        if Path(actual).resolve() == (app/'Contents/MacOS/Moth').resolve(): os.kill(pid,15)
                    except (subprocess.CalledProcessError,ProcessLookupError): pass
                launch.terminate(); launch.wait(timeout=10)

def write_csv(path, rows):
    if not rows: return
    with path.open('w',newline='') as file:
        writer=csv.DictWriter(file,fieldnames=sorted(set().union(*(r.keys() for r in rows))))
        writer.writeheader(); writer.writerows(rows)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app',type=Path,default=REPO/'Build/Moth.app')
    parser.add_argument('--runs',type=int,default=3)
    parser.add_argument('--frames',type=int,default=60)
    parser.add_argument('--warmup',type=int,default=10)
    parser.add_argument('--baseline',type=Path,help='Historical results.json; otherwise selects the latest saved legacy benchmark')
    parser.add_argument('--output',type=Path)
    parser.add_argument('--extended',action='store_true',help='Also test unique text and native dirty-row repainting')
    parser.add_argument('--features-only',action='store_true',help='Isolate feature/renderer measurements without repeating legacy startup, PTY and idle trials')
    parser.add_argument('--render-target',choices=['drawable','offscreen'],default='drawable',help='GPU presentation target; offscreen matches native bitmap completion and excludes presentation for both')
    parser.add_argument('--resume',action='store_true',help='Reuse validated completed trials from an interrupted run of the same app and protocol')
    parser.add_argument('--allow-dirty',action='store_true',help='Explicitly allow a development build; retains dirty flag and executable hash')
    parser.add_argument('--quick',action='store_true',help='Smoke test: shorter feature samples and no legacy idle sampling; not comparable to full historical runs')
    args=parser.parse_args()
    if args.runs<1 or not 5<=args.frames<=500 or not 2<=args.warmup<=100: parser.error('runs >= 1, frames 5–500, warmup 2–100 are required')
    if args.features_only and args.baseline: parser.error('--features-only excludes legacy comparisons; do not pass --baseline')
    app=args.app.resolve();info=plistlib.loads((app/'Contents/Info.plist').read_bytes())
    identity=json.loads((app/'Contents/Resources/BuildIdentity.json').read_text())
    if identity.get('dirty') is not False and not args.allow_dirty: parser.error('Use --allow-dirty to measure this development build')
    subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
    binary_hash=hashlib.sha256((app/'Contents/MacOS/Moth').read_bytes()).hexdigest()
    output=args.output or REPO/'Build/Benchmarks'/('features-'+datetime.datetime.now().strftime('%Y%m%d-%H%M%S'))
    output=output.resolve()
    output.mkdir(parents=True,exist_ok=True)
    if any(output.iterdir()) and not args.resume: parser.error('Use an empty output directory or --resume to avoid mixing builds or trials')
    saved_manifest=json.loads((output/'run-manifest.json').read_text()) if args.resume and (output/'run-manifest.json').exists() else None
    baseline=None if args.features_only else args.baseline or (Path(saved_manifest['baseline']) if saved_manifest and saved_manifest.get('baseline') else latest_baseline())
    frames,warmup=(8,2) if args.quick else (args.frames,args.warmup)
    manifest={'protocolVersion':1,'version':info['CFBundleShortVersionString'],'build':str(info['CFBundleVersion']),
              'releaseIdentity':identity,'executableSHA256':binary_hash,'hardware':hardware(),'runs':args.runs,
              'frames':frames,'warmup':warmup,'quick':args.quick,'renderTarget':args.render_target,'extendedWorkloads':args.extended,'baseline':str(baseline.resolve()) if baseline else None}
    if args.features_only: manifest['legacyMeasurementsIncluded']=False
    if saved_manifest and saved_manifest != manifest: parser.error('Resume requires the same app executable, machine, baseline and benchmark protocol')
    write_json(output/'run-manifest.json',manifest)
    print(f"Moth {manifest['version']} build {manifest['build']}, {identity['commit']}{' (dirty)' if identity['dirty'] else ''}; SHA256 {binary_hash}",flush=True)
    command=[sys.executable,str(REPO/'scripts/run-benchmarks.py'),'--app',str(app),'--runs',str(args.runs),'--output',str(output/'legacy')]
    if args.allow_dirty: command.append('--allow-dirty')
    if args.quick: command.append('--quick')
    if args.resume and (output/'legacy/run-manifest.json').exists(): command.append('--resume')
    if not args.features_only: subprocess.run(command,check=True)
    trials=[];awake=subprocess.Popen(['/usr/bin/caffeinate','-di','-w',str(os.getpid())])
    try:
        for run in range(1,args.runs+1):
            cases=[('native',False),('metal',False),('native',True),('metal',True)]
            if run%2 == 0: cases.reverse()
            for renderer,shell in cases:
                folder=output/f'{renderer}-shell-{int(shell)}-{run}'
                if args.resume and (folder/'result.json').exists():
                    saved=json.loads((folder/'result.json').read_text())
                    if saved.get('complete') and not saved.get('error'):
                        validate_feature(saved,identity,info,renderer,shell,frames,warmup,args.render_target,args.extended)
                        if saved.get('executableSHA256') != binary_hash or saved.get('run') != run: raise ValueError('Saved feature trial identity mismatch')
                        trials.append(saved);print(f'features {renderer}, shell={shell}, run {run}: reused validated trial',flush=True);continue
                if folder.exists(): folder.rename(folder.with_name(folder.name+'-rejected-'+datetime.datetime.now().strftime('%Y%m%dT%H%M%S%f')))
                folder.mkdir()
                trials.append(run_trial(app,folder,renderer,shell,run,frames,warmup,identity,info,binary_hash,args.render_target,args.extended))
    finally:
        awake.terminate();awake.wait(timeout=5)
    if hashlib.sha256((app/'Contents/MacOS/Moth').read_bytes()).hexdigest()!=binary_hash: raise RuntimeError('App executable changed during measurement')
    legacy=None if args.features_only else json.loads((output/'legacy/results.json').read_text())
    comparison=({'rows':[],'unavailableReason':'Legacy measurements were explicitly skipped; external PTY throughput is measured separately.'} if args.features_only else
                compare_legacy(json.loads(baseline.read_text()),legacy) if baseline else {'rows':[],'unavailableReason':'No previous saved benchmark was found; no historical difference can be calculated.'})
    write_json(output/'comparison.json',comparison)
    write_csv(output/'comparison.csv',[{**row,'caveats':'; '.join(row['caveats'])} for row in comparison['rows']])
    feature_comparison=compare_features(trials)
    write_csv(output/'feature-comparison.csv',feature_comparison)
    result={**manifest,'measuredAtUTC':datetime.datetime.now(datetime.timezone.utc).isoformat(),'legacy':legacy,'featureTrials':trials,'featureComparison':feature_comparison,'comparison':comparison}
    write_json(output/'results.json',result)
    rows=[]
    for trial in trials:
        for stage in trial['stages']:
            row={k:trial[k] for k in ('version','build','commit','dirty','executableSHA256','renderer','shellIntegration','run')}
            for key,value in stage.items():
                if isinstance(value,dict): row.update({key+'.'+k:v for k,v in value.items()})
                else: row[key]=value
            rows.append(row)
    write_csv(output/'feature-measurements.csv',rows)
    for row in comparison['rows']:
        if row['metric'] in ('mibPerSecond','cpuPercentOneCore','meanMilliseconds','physicalFootprintMedianBytes'):
            pct='n/a (zero baseline)' if row['percentChange'] is None else f"{row['percentChange']:+.1f}%"
            caveat='' if row['strictlyComparable'] else ' [environment/protocol differs]'
            print(f"{row['mode']} {row['workload']} {row['metric']}: {row['baselineMedian']:.3f} → {row['currentMedian']:.3f} {row['unit']} ({pct}){caveat}")
    print('Results: '+str(output/'results.json'),flush=True)

if __name__=='__main__': main()
