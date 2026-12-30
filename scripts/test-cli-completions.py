#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise CLI completions in disposable shells and a same-user control fixture."""
import contextlib,json,os,pty,re,select,shlex,socket,struct,subprocess,tempfile,threading,time,unittest
from pathlib import Path

ROOT=Path(__file__).resolve().parents[1]
APP=Path(os.environ.get('MOTH_TEST_APP',ROOT/'Build/Moth.app'))
CLI=APP/'Contents/MacOS/Moth'

class CompletionTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(prefix='moth-completion-',dir='/private/tmp')
        self.root=Path(self.tmp.name);self.socket=self.root/'control.sock'
        self.env={'HOME':str(self.root),'ZDOTDIR':str(self.root),'PATH':'/usr/bin:/bin:/usr/sbin:/sbin',
                  'MOTH_CLI':str(CLI),'MOTH_SOCKET':str(self.socket),'TERM':'xterm-256color','LANG':'en_US.UTF-8','SHELL_SESSION_HISTORY':'0'}
    def tearDown(self):self.tmp.cleanup()
    def cli(self,*args):return subprocess.run([str(CLI),*args],env=self.env,cwd=self.root,text=True,capture_output=True,timeout=3)
    def rows(self,kind,command=''):
        result=self.cli('__complete',kind,command,'');self.assertEqual(result.returncode,0,result.stderr)
        return [line.split('\t',1)[0] for line in result.stdout.splitlines()]
    def script(self,shell):
        result=self.cli('completions',shell);self.assertEqual(result.returncode,0,result.stderr)
        path=self.root/('completion.'+shell);path.write_text(result.stdout);return path
    @contextlib.contextmanager
    def server(self,reply,stall=False):
        listener=socket.socket(socket.AF_UNIX);listener.bind(str(self.socket));os.chmod(self.socket,0o600);listener.listen(4);listener.settimeout(.1)
        stopped=threading.Event();requests=[]
        def run():
            while not stopped.is_set():
                try:connection,_=listener.accept()
                except socket.timeout:continue
                except OSError:return
                with connection:
                    connection.settimeout(1)
                    if stall:stopped.wait(.7);continue
                    def exact(count):
                        data=b''
                        while len(data)<count:
                            chunk=connection.recv(count-len(data))
                            if not chunk:raise EOFError()
                            data+=chunk
                        return data
                    try:
                        header=exact(5);request=json.loads(exact(struct.unpack('!I',header[1:])[0]));requests.append(request)
                        body=json.dumps({'ok':True,**reply}).encode();connection.sendall(b'R'+struct.pack('!I',len(body))+body)
                    except (OSError,EOFError):pass
        worker=threading.Thread(target=run,daemon=True);worker.start()
        try:yield requests
        finally:stopped.set();listener.close();worker.join(timeout=1)
    def test_commands_match_help(self):
        expected=set(re.findall(r'^  ([a-z][a-z-]+)\b',self.cli('--help').stdout,re.M))
        self.assertEqual(set(self.rows('commands')),expected)
        self.assertEqual(set(self.rows('options','send-text')),{'--pane','--submit','--socket','--'})
        self.assertEqual(set(self.rows('options','list-panes')),{'--socket'})
        self.assertEqual(self.rows('directions'),['right','down'])
        self.assertEqual(self.rows('shells'),['zsh','bash'])
    def test_scripts_parse_and_invalid_shell_fails(self):
        for shell in ['zsh','bash']:
            result=subprocess.run(['/bin/'+shell,'-n',str(self.script(shell))],capture_output=True,text=True)
            self.assertEqual(result.returncode,0,result.stderr)
        self.assertNotEqual(self.cli('completions','unknown').returncode,0)
    def test_target_queries_preserve_names_and_deduplicate_tabs(self):
        reply={'panes':[{'id':'pane-one','tab':'tab-one','title':'Main\x1b\n shell'},{'id':'pane-two','tab':'tab-one','title':'Other'}],
               'layouts':[{'id':'layout-one','name':'Work Project'},{'id':'layout-two','name':'Quoted "Project"'},{'name':'bad\nname'}],
               'sessions':[{'id':'session-one','name':'Build job'}]}
        with self.server(reply) as requests:
            self.assertEqual(self.rows('panes'),['pane-one','pane-two'])
            self.assertEqual(self.rows('tabs'),['tab-one'])
            self.assertEqual(self.rows('layouts'),['Work Project','Quoted "Project"'])
            self.assertEqual(self.rows('sessions'),['session-one'])
            self.assertEqual([item['command'] for item in requests],['list-panes','list-panes','list-layouts','list-sessions'])
    def test_offline_and_busy_app_stay_responsive(self):
        before=time.monotonic();self.assertEqual(self.rows('sessions'),[]);self.assertLess(time.monotonic()-before,1.5)
        with self.server({},stall=True):
            before=time.monotonic();self.assertEqual(self.rows('panes'),[]);self.assertLess(time.monotonic()-before,1.5)
    def bash_complete(self,words):
        script=self.script('bash')
        code='source "$1";COMP_WORDS=('+shlex.join(words)+');COMP_CWORD='+str(len(words)-1)+';_moth_complete;printf "%s\\0" "${COMPREPLY[@]}"'
        result=subprocess.run(['/bin/bash','--noprofile','--norc','-c',code,'bash',str(script)],env=self.env,cwd=self.root,capture_output=True,timeout=3)
        self.assertEqual(result.returncode,0,result.stderr.decode())
        return [value.decode() for value in result.stdout.split(b'\0') if value]
    def test_bash_socket_paths(self):
        (self.root/'control directory').mkdir()
        with self.server({}):
            for prefix in (['moth'],['moth','list-panes']):
                with self.subTest(prefix=prefix):
                    matches=self.bash_complete(prefix+['--socket','control'])
                    self.assertCountEqual(matches,['control.sock','control directory'])
            self.assertEqual(self.bash_complete(['moth','--socket','control.sock','control']),['control directory'])
    def test_bash_completes_commands_keys_and_quoted_layout_names(self):
        self.assertEqual(self.bash_complete(['moth','sp']),['split-pane'])
        self.assertEqual(self.bash_complete(['moth','send-keys','--','En']),['Enter'])
        with self.server({'layouts':[{'name':'Work Project'},{'name':'Quoted "Project"'}]}):
            self.assertEqual(self.bash_complete(['moth','restore-layout','--name','Work']),['Work Project'])
    def test_actual_zsh_tab_completion(self):
        script=self.script('zsh');master,slave=pty.openpty()
        process=subprocess.Popen(['/bin/zsh','-d','-f','-i'],stdin=slave,stdout=slave,stderr=slave,env=self.env,cwd=self.root,close_fds=True);os.close(slave)
        transcript=bytearray()
        def until(marker):
            deadline=time.monotonic()+5
            while marker not in transcript and time.monotonic()<deadline:
                if select.select([master],[],[],.1)[0]:
                    try:transcript.extend(os.read(master,65536))
                    except OSError:break
            self.assertIn(marker,transcript,transcript.decode(errors='replace'))
        try:
            setup='SAVEHIST=0;PS1="MOTH-COMP> ";source '+shlex.quote(str(script))+';_moth_probe(){ print -r -- "\\nBUFFER:$BUFFER";BUFFER="";zle reset-prompt;};zle -N _moth_probe;bindkey "^G" _moth_probe;print READY\n'
            os.write(master,setup.encode());until(b'READY\r\n');transcript.clear()
            os.write(master,b'moth sp\t\x07');until(b'BUFFER:moth split-pane ')
            transcript.clear();os.write(master,b'moth send-keys -- En\t\x07');until(b'BUFFER:moth send-keys -- Enter ')
        finally:
            os.write(master,b'\x03exit\n')
            try:process.wait(timeout=2)
            except subprocess.TimeoutExpired:process.kill();process.wait()
            os.close(master)

if __name__=='__main__':unittest.main(verbosity=2)
