#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

"""Capture isolated website examples with macOS window shadows. Requires Screen Recording permission."""
import argparse,json,os,shutil,subprocess,tempfile,time
from datetime import datetime,timedelta,timezone
from pathlib import Path
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output',required=True,type=Path)
parser.add_argument('--vector-inputs',type=Path)
parser.add_argument('--video-tour',action='store_true')
parser.add_argument('--background-input',type=Path)
parser.add_argument('--lead-in',type=float,default=60,help='Seconds of advance notice before opening the capture app (default: 60).')
args=parser.parse_args()
repo=Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='moth-site-capture-',dir='/private/tmp') as directory:
    root=Path(directory);app=root/'Moth Site Examples.app';captures=root/'captures';captures.mkdir()
    subprocess.run(['ditto',str(repo/'Build/Moth.app'),str(app)],check=True)
    subprocess.run(['/usr/libexec/PlistBuddy','-c',f'Set CFBundleIdentifier dev.getmoth.Moth.site-examples.{os.getpid()}',str(app/'Contents/Info.plist')],check=True)
    subprocess.run(['codesign','--force','--deep','--sign','-',str(app)],check=True,capture_output=True)
    recorder_binary=root/'record-window'
    if args.video_tour:
        subprocess.run(['xcrun','swiftc','-parse-as-library','-O',str(repo/'scripts/record-window.swift'),'-o',str(recorder_binary),'-framework','ScreenCaptureKit','-framework','AVFoundation'],check=True)
    # The fixture dispatcher can read only files under its temporary configuration directory.
    web=repo.parent/'moth-web';shutil.copyfile(web/'assets-source/aircraft.png',root/'aircraft.png')
    command=['/usr/bin/open','-n','-W',str(app),'--stdout',str(root/'stdout.log'),'--stderr',str(root/'stderr.log'),'--env',f'MOTH_CONFIG_PATH={root}/config.toml','--env',f'MOTH_SITE_SCREENSHOT_DIR={captures}']
    if args.video_tour:
        if not args.background_input:raise ValueError('Supply background parameters for the video tour')
        project=root/'Project';project.mkdir()
        git_env={**os.environ,'HOME':str(root),'GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':'/dev/null','GIT_AUTHOR_NAME':'Example Developer','GIT_AUTHOR_EMAIL':'developer@example.com','GIT_COMMITTER_NAME':'Example Developer','GIT_COMMITTER_EMAIL':'developer@example.com'}
        def git(*arguments):subprocess.run(['git','-C',str(project),*arguments],env=git_env,check=True,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
        git('init','-q','-b','main')
        for index,message in enumerate(['Create project workspace','Add colour profiles','Save window layouts','Polish keyboard navigation']):
            (project/'project.toml').write_text(f'name = "studio"\nrevision = {index+1}\n')
            git('add','.');git('commit','-qm',message)
        git('checkout','-qb','docs')
        (project/'README.md').write_text('# Studio\n\nA workspace for everyday projects.\n')
        git('add','.');git('commit','-qm','Document the project setup')
        git('checkout','-q','main')
        (project/'colours.toml').write_text('background = "181C1A"\nforeground = "E1E7E0"\n')
        git('add','.');git('commit','-qm','Refine the charcoal palette')
        git('merge','--no-ff','-qm','Merge project documentation','docs')
        movie_inputs=root/'MovieInputs';movie_inputs.mkdir()
        for name in ['progress.py','glyphs.py','cursors.py','journal.md']:shutil.copyfile(web/'assets-source/feature-demo'/name,movie_inputs/name)
        shutil.copyfile(args.background_input,movie_inputs/'background.json')
        command+=['--env',f'MOTH_VIDEO_INPUT_DIR={movie_inputs}']
    if args.vector_inputs:
        inputs=root/'Inputs';inputs.mkdir()
        for name in ['before.toml','appearance.toml','nerd-fonts.txt']:shutil.copyfile(args.vector_inputs/name,inputs/name)
        command+=['--env',f'MOTH_VECTOR_INPUT_DIR={inputs}']
    command+=['--args','--self-test','--site-screenshots','--native-window-capture']
    if args.video_tour:command+=['--video-tour']
    elif args.vector_inputs:command+=['--vector-reference']
    if args.lead_in < 0:raise ValueError('The capture lead-in must be nonnegative')
    starts=(datetime.now(timezone.utc)+timedelta(seconds=args.lead_in)).isoformat(timespec='seconds').replace('+00:00','Z')
    print(f'Capture app opens at {starts}; recording will then run for approximately one minute.',flush=True)
    time.sleep(args.lead_in)
    process=subprocess.Popen(command);seen=set();deadline=time.monotonic()+180
    try:
        while process.poll() is None:
            if time.monotonic()>deadline:raise TimeoutError('Website capture timed out')
            movie_request=captures/'window-recording-request.json'
            if movie_request.exists():
                movie=json.loads(movie_request.read_text());movie_path=Path(movie['path'])
                if movie_path.parent!=captures or movie_path.suffix!='.mov':raise ValueError('Unexpected movie path')
                if movie_path not in seen:
                    seen.add(movie_path)
                    recorder=subprocess.Popen([str(recorder_binary),str(movie['windowID']),str(movie_path),str(movie['seconds']+1),str(movie_path.with_suffix('.started'))],stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
                    _,errors=recorder.communicate(timeout=movie['seconds']+20)
                    if recorder.returncode:raise RuntimeError(errors.decode())
                    movie_path.with_suffix('.done').touch()
                    print(f'Recorded {movie_path.name}',flush=True)
            request=captures/'window-capture-request.json'
            if request.exists():
                data=json.loads(request.read_text());path=Path(data['path'])
                if path.parent!=captures:raise ValueError('Unexpected capture path')
                if path not in seen:
                    seen.add(path);time.sleep(.25)
                    # Omit -o: the system supplies its own transparent corners and window shadow.
                    subprocess.run(['/usr/sbin/screencapture','-x','-l',str(data['windowID']),str(path)],check=True)
                    print(f'Captured {path.name}',flush=True)
            time.sleep(.05)
        if process.returncode:raise RuntimeError((root/'stderr.log').read_text())
        if not (captures/'manifest.json').exists():raise RuntimeError((root/'stderr.log').read_text())
        args.output.mkdir(parents=True,exist_ok=True)
        for source in captures.iterdir():
            if source.suffix in ('.mov','.png','.json') and source.name not in ('window-capture-request.json','window-recording-request.json'):shutil.copyfile(source,args.output/source.name)
    except Exception:
        diagnostics=args.output/'incomplete';diagnostics.mkdir(parents=True,exist_ok=True)
        for source in captures.iterdir():
            if source.suffix in ('.mov','.png','.json'):shutil.copyfile(source,diagnostics/source.name)
        raise
    finally:
        if process.poll() is None:process.terminate()
