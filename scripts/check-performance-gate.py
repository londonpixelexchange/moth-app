#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Enforce the next-release throughput gate against Ghostty and Alacritty."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import plistlib
import random
import statistics

WORKLOADS=('plain_alternate','ansi_alternate','unicode_alternate')
COMPETITORS=('ghostty','alacritty')


def require(condition,message):
    if not condition:raise ValueError(message)


def evaluate(report,candidate='moth-metal',app=None,baseline=None):
    cached = baseline is not None
    provenance = {'comparisonMode':'same-session paired rounds'}
    if cached:
        for key in ('protocolVersion','runs','lines','font','viewport','hardware','osVersion','osBuild'):
            require(report.get(key) is not None and report.get(key)==baseline.get(key),'Cached baseline differs or is missing: '+key)
        require(isinstance(report.get('harnessSHA256'),dict) and isinstance(baseline.get('harnessSHA256'),dict),'Missing cached worker identity')
        worker='scripts/terminal-comparison-worker.py'
        require(report.get('harnessSHA256',{}).get(worker) is not None and report['harnessSHA256'][worker]==baseline.get('harnessSHA256',{}).get(worker),'Cached baseline uses a different worker')
        require(all(name in baseline.get('apps',{}) for name in COMPETITORS),'Cached baseline is missing competitors')
        provenance={'comparisonMode':'independent samples from cached competitor session','candidateMeasuredAtUTC':report.get('measuredAtUTC'),'baselineMeasuredAtUTC':baseline.get('measuredAtUTC'),'caveat':'Separate sessions may differ in unmeasured background activity; identical recorded hardware/protocol/power/thermal settings are required.'}
        report={**report,'apps':{**report['apps'],**{name:baseline['apps'][name] for name in COMPETITORS}},'trials':[{**t,'measurementSource':'candidate'} for t in report.get('trials',[]) if t.get('adapter')==candidate]+[{**t,'measurementSource':'cached baseline'} for t in baseline.get('trials',[]) if t.get('adapter') in COMPETITORS]}
    require(report.get('protocolVersion') in (1, 2),'Unsupported comparison protocol')
    require(report.get('runs',0)>=5,'At least five complete rounds are required')
    names=(candidate,*COMPETITORS)
    require(all(name in report.get('apps',{}) for name in names),'Candidate, Ghostty and Alacritty must all be measured')
    if app:
        require(candidate=='moth-recovery' and report.get('mothTransport',{}).get(candidate)=='session broker (default application transport)',
                'Release acceptance requires the default session-broker transport (moth-recovery)')
        info=plistlib.loads((app/'Contents/Info.plist').read_bytes())
        sha=hashlib.sha256((app/'Contents/MacOS'/info['CFBundleExecutable']).read_bytes()).hexdigest()
        identity=report['apps'][candidate]
        require(identity.get('executableSHA256')==sha,'Benchmark did not measure this exact app executable')
        require((identity.get('version'),str(identity.get('build')))==(info['CFBundleShortVersionString'],str(info['CFBundleVersion'])),'Benchmark version/build differs from this app')
        source=json.loads((app/'Contents/Resources/BuildIdentity.json').read_text())
        require(identity.get('sourceIdentity')==source,'Benchmark source identity differs from this app')
        require(source.get('dirty') is False,'Release acceptance requires a clean source build')
    values={name:{} for name in names};payloads=None
    for trial in report.get('trials',[]):
        name=trial.get('adapter')
        if name not in values:continue
        require(trial.get('complete') is True and not trial.get('error'),'Incomplete comparison trial')
        require(trial.get('appIdentity')==report['apps'][name],'Mixed app identities in comparison')
        require((trial.get('cols'),trial.get('rows'))==(100,30),'Unexpected viewport')
        visibility=trial.get('visibility',{})
        require(not visibility.get('failures') and visibility.get('samples'),'Missing or rejected foreground observations')
        require(all(s.get('thermalState')==0 and s.get('lowPowerMode') is False for s in visibility['samples']),'Gate requires nominal thermal state and Low Power Mode off')
        require(all(s.get('frontPID')==trial.get('appPID') and s.get('topWindowPID')==trial.get('appPID') for s in visibility['samples']),'Window was not in front')
        if payloads is None:payloads=trial['payloads']
        require(trial.get('payloads')==payloads,'Payloads differ across apps or rounds')
        round_number=trial['round'];require(round_number not in values[name],'Duplicate app/round')
        stages={stage['name']:stage for stage in trial['stages']}
        require(len(stages)==len(trial['stages']),'Duplicate workload')
        values[name][round_number]={}
        for workload in WORKLOADS:
            require(workload in stages,'Missing workload '+workload)
            stage=stages[workload]
            require(stage.get('response')=='\x1b[3;7R','Missing cursor response')
            require(stage.get('sha256')==payloads[workload]['sha256'] and stage.get('bytes')==payloads[workload]['bytes'],'Payload bytes/hash mismatch')
            seconds=stage.get('seconds');rate=stage.get('mibPerSecond')
            require(isinstance(seconds,(int,float)) and math.isfinite(seconds) and seconds>0,'Invalid elapsed time')
            require(isinstance(rate,(int,float)) and math.isfinite(rate) and rate>0,'Invalid throughput')
            require(math.isclose(rate,stage['bytes']/1048576/seconds,rel_tol=1e-9),'Throughput arithmetic differs')
            values[name][round_number][workload]=rate
    rounds=sorted(values[candidate])
    require(rounds==list(range(1,report['runs']+1)),'Missing candidate rounds')
    require(all(sorted(values[name])==rounds for name in names),'Apps must have identical complete round sets')
    rows=[]
    for competitor in COMPETITORS:
        for workload in WORKLOADS:
            a=[values[candidate][r][workload] for r in rounds];b=[values[competitor][r][workload] for r in rounds]
            ratio=statistics.median(a)/statistics.median(b)
            rng=random.Random(0);boot=[]
            for _ in range(5000):
                sample=[rng.randrange(len(rounds)) for _ in rounds]
                other=[rng.randrange(len(rounds)) for _ in rounds] if cached else sample
                boot.append(statistics.median(a[i] for i in sample)/statistics.median(b[i] for i in other))
            boot.sort();low,high=boot[int(len(boot)*.025)],boot[int(len(boot)*.975)]
            rows.append({'competitor':competitor,'workload':workload,'candidateMedianMiBPerSecond':statistics.median(a),'competitorMedianMiBPerSecond':statistics.median(b),'ratio':ratio,'bootstrap95PercentRatioInterval':[low,high],'passes':ratio>1 and low>1})
    return {'status':'MET' if all(r['passes'] for r in rows) else 'NOT MET','candidate':report['apps'][candidate],'rounds':len(rounds),'rows':rows,'provenance':provenance,'method':'Median throughput ratio; deterministic '+('independent-sample' if cached else 'paired-round')+' percentile bootstrap, 5000 resamples, 95% interval. Every required workload must beat each competitor with interval lower bound >1.','scope':'Bulk PTY/parser completion only. Other correctness, latency, graphics, idle and release checks remain required.','releaseAutomaticallyAuthorized':False}


def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--report',type=Path,required=True);parser.add_argument('--app',type=Path);parser.add_argument('--candidate',default='moth-metal');parser.add_argument('--baseline-report',type=Path);parser.add_argument('--output',type=Path)
    args=parser.parse_args()
    try:result=evaluate(json.loads(args.report.read_text()),args.candidate,args.app,json.loads(args.baseline_report.read_text()) if args.baseline_report else None)
    except (ValueError,KeyError,OSError) as error:parser.exit(2,'Invalid acceptance report: '+str(error)+'\n')
    if args.output:args.output.write_text(json.dumps(result,indent=2)+'\n')
    print('Release throughput gate: '+result['status'])
    for row in result['rows']:print(f"{row['workload']} vs {row['competitor']}: {row['ratio']:.3f}x; 95% interval {row['bootstrap95PercentRatioInterval']}; {'PASS' if row['passes'] else 'FAIL'}")
    raise SystemExit(0 if result['status']=='MET' else 1)

if __name__=='__main__':main()
