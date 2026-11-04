#!/usr/bin/env python3

# Copyright (c) 2026 Tomáš Cerha <cerha@truecode.cz>
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 2 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.

"""Start or reload local/remote backend applications.

Usage:
  appctl path/to/app.ini

Detects whether the app is already running: if so, it is reloaded; otherwise
it is started in the foreground (streaming logs). This works both locally and
on a remote host — see the [remote] section. Location (local vs remote) is
orthogonal to the backend; either combination is valid.

The systemd backend uses only 'backend', 'service' and 'url' (the unit manages
the process, so module/port/venv/config/type do not apply); the other [app]
options are for the process backends gunicorn and uwsgi.

  [app]
  backend = gunicorn       # gunicorn | uwsgi | systemd (default: gunicorn); any of them
  service = spvc-api       # systemd only: required unit name
  type = wsgi              # gunicorn/uwsgi: wsgi | asgi (default: wsgi)
  module = myapp:app       # gunicorn/uwsgi: required
  port = 8000              # gunicorn/uwsgi: required
  config_env = CONFIG      # gunicorn/uwsgi: env var name passed to the app (default: CONFIG)
  config_file = config.py  # gunicorn/uwsgi: relative to site dir, or absolute (default: config.py)
  venv = myenv             # gunicorn/uwsgi: pyenv name, or path relative to site dir (default: .python-version)
  python_path = lib        # uwsgi only: extra sys.path entry relative to site dir
  url = https://api.example.com  # any: URL shown by appctl.el (default: http://127.0.0.1:<port> when local)

  [remote]                 # optional; rsync sources then start/reload on remote host
  host = tce               # required SSH target
  directory = ~/src/myapp/sites/api  # required; remote equivalent of the local site dir
  src = ~/work/myapp/lib ~/work/pytis/lib  # required; local paths to rsync (space or newline separated)
  dst = ~/src              # required; remote rsync destination (absolute, or relative to directory)

"""

import configparser
import dataclasses
import os
import shlex
import signal
import socket
import subprocess
import sys
from pathlib import Path

# Extra library path needed for PostgreSQL on macOS.
DYLD_LIBRARY_PATH = '/opt/homebrew/opt/postgresql@17/lib/postgresql@17'


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def local_env(**extra):
    env = os.environ.copy()
    env['DYLD_LIBRARY_PATH'] = DYLD_LIBRARY_PATH + ':' + env.get('DYLD_LIBRARY_PATH', '')
    env.pop('PYTHONPATH', None)  # Editable installs use .pth files; inherited PYTHONPATH can shadow packages.
    env.update(extra)
    return env


@dataclasses.dataclass
class RemoteConfig:
    host: str
    directory: str       # raw (not expanded) — expanded by remote shell
    src: list[Path]      # expanded local paths to rsync
    dst: str             # raw remote destination — absolute or relative to directory


@dataclasses.dataclass
class AppConfig:
    directory: Path      # local site directory (where ini lives)
    backend: str         # gunicorn | uwsgi | systemd
    service: str | None  # systemd only: unit name
    # The fields below apply to the process backends (gunicorn/uwsgi) only;
    # for systemd they are None/unused (the unit manages the process).
    app_type: str        # wsgi | asgi
    module: str | None
    port: int | None
    config_env: str
    config_file: str     # relative to site dir, or absolute
    venv: str | None     # pyenv name, or path relative to site dir
    python_path: str | None  # uwsgi only
    remote: RemoteConfig | None


def read_app_ini(filename):
    filename = Path(filename).expanduser().resolve()
    directory = filename.parent
    if not filename.exists():
        die(f"app.ini not found: {filename}")
    config = configparser.ConfigParser()
    config.read(filename)

    def get(section, key, required=False, type=None, default=None):
        value = config[section].get(key, default)
        if required and not value:
            die(f"'{section}.{key}' is required in {filename}")
        return type(value) if type and value is not None else value

    if 'remote' in config:
        src = [Path(s).expanduser() for s in get('remote', 'src', required=True).split()]
        for path in src:
            if not path.exists():
                die(f"'remote.src' path not found in {filename}: {path}")
        remote = RemoteConfig(
            host=get('remote', 'host', required=True),
            directory=get('remote', 'directory', required=True),
            src=src,
            dst=get('remote', 'dst', required=True),
        )
    else:
        remote = None

    backend = get('app', 'backend', default='gunicorn')
    if backend not in BACKENDS:
        die(f"'app.backend' must be one of {', '.join(BACKENDS)} in {filename}")
    process_backend = backend in ('gunicorn', 'uwsgi')

    venv = get('app', 'venv')
    if process_backend and not venv:
        if remote:
            die(f"'app.venv' is required for a remote {backend} backend in {filename}")
        version_file = directory / '.python-version'
        if not version_file.exists():
            die(f"Missing .python-version in {directory} and no 'venv' in {filename}")
        venv = version_file.read_text().strip()

    return AppConfig(
        directory=directory,
        app_type=get('app', 'type', default='wsgi'),
        backend=backend,
        module=get('app', 'module', required=process_backend),
        port=get('app', 'port', type=int, required=process_backend),
        service=get('app', 'service', required=backend == 'systemd'),
        config_env=get('app', 'config_env', default='CONFIG'),
        config_file=get('app', 'config_file', default='config.py'),
        venv=venv,
        python_path=get('app', 'python_path'),
        remote=remote,
    )


class AppCtl:
    """Base for running an app; shared config, sync and run orchestration.

    Local vs remote is orthogonal to the backend and handled here through
    ``self.remote``. Subclasses implement the backend-specific pieces; the
    default implementations of ``_is_running``/``_start``/``_reload`` cover the
    process backends (gunicorn, uwsgi) that manage a PID file, while the
    systemd backend overrides them.
    """

    def __init__(self, config):
        self.config = config
        self.remote = config.remote
        # String site dir used to build commands (local path or raw remote path).
        self.site_dir = self.remote.directory if self.remote else str(config.directory)

    # -- location helpers ----------------------------------------------------

    def _sync(self):
        """Rsync git-tracked files of each remote.src to the remote host."""
        remote = self.remote
        dst = (remote.dst if remote.dst.startswith(('/', '~'))
               else f'{remote.directory}/{remote.dst}')
        for src in remote.src:
            print(f"Syncing {src} → {remote.host}:{dst}/{src.name}")
            files = '\n'.join(f'{src.name}/{f}' for f in subprocess.run(
                ['git', '-C', str(src), 'ls-files'], capture_output=True, text=True, check=True
            ).stdout.splitlines())
            subprocess.run(['rsync', '-a', '--delete', '--info=flist0,stats0,name1',
                            '--files-from=-', str(src.parent) + '/', f'{remote.host}:{dst}/'],
                           input=files, text=True, check=True)

    def _ssh_exec(self, cmd, tty=False):
        """Replace this process with an ssh session running cmd on the remote."""
        opts = ['-o', 'ForwardX11=no']  # Silence "X11 forwarding request failed".
        args = opts + (['-t'] if tty else []) + [self.remote.host, cmd]
        os.execlp('ssh', 'ssh', *args)

    def _ssh_probe(self, cmd):
        """Run cmd over ssh, discard output, return its exit code."""
        return subprocess.run(['ssh', self.remote.host, cmd],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode

    def _slug(self):
        return self.site_dir.replace('/', '-').strip('-')

    def _legacy_pid_file(self):
        return f'/tmp/appctl-{self._slug()}.pid'

    def _pid_file(self):
        if self.remote:
            return self._legacy_pid_file()
        # Not in /tmp: macOS deletes files there which were not accessed for
        # 3 days, while the server writes its PID file only on start and reload.
        return os.path.expanduser(f'~/.cache/appctl/{self._slug()}.pid')

    def _config_file(self):
        cf = self.config.config_file
        if cf.startswith(('/', '~')):
            return cf
        return f'{self.site_dir}/{cf}'

    def _venv_bin(self):
        venv = self.config.venv
        if '/' not in venv and not venv.startswith('~'):
            path = f'~/.pyenv/versions/{venv}/bin'         # pyenv name
        elif venv.startswith(('/', '~')):
            path = f'{venv}/bin'                           # absolute path
        elif self.remote:
            path = f'{self.site_dir}/{venv}/bin'           # relative to remote site dir
        else:
            path = f'{self.config.directory}/{venv}/bin'   # relative to local site dir
        # os.execve won't expand ~, but the remote shell will.
        return path if self.remote else os.path.expanduser(path)

    def run(self):
        if self.remote:
            self._sync()
        if self._is_running():
            self._reload()
        else:
            self._start()

    # -- process backends (gunicorn/uwsgi); systemd overrides these ----------

    def _build_args(self):
        """Return (argv, env) to launch the app. Implemented by subclasses."""
        raise NotImplementedError

    def _is_running(self):
        pf = self._pid_file()
        if self.remote:
            return self._ssh_probe(f'kill -0 $(cat {shlex.quote(pf)} 2>/dev/null) 2>/dev/null') == 0
        path = Path(pf)
        if not path.exists():
            return False
        try:
            os.kill(int(path.read_text().strip()), 0)
            return True
        except (ProcessLookupError, ValueError):
            path.unlink(missing_ok=True)  # Stale PID file — treat as not running.
            return False

    def _local_port_holders(self):
        """Return {pid: command name} of the processes listening on the local port.

        A tracked instance is caught earlier by '_is_running' (via the PID
        file), so a listener here means an untracked one — e.g. a server
        orphaned by an Emacs crash or one whose PID file was lost — which
        would otherwise just make the new process fail to bind.  The result
        is non-empty ({'?': 'another process'}) when the port is taken, but
        the holders can not be determined.
        """
        port = self.config.port
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.settimeout(0.2)
            if probe.connect_ex(('127.0.0.1', port)) != 0:
                return {}
        holders = {}
        try:
            out = subprocess.run(['lsof', '-nP', f'-iTCP:{port}', '-sTCP:LISTEN', '-Fpc'],
                                 capture_output=True, text=True).stdout
        except OSError:
            out = ''
        pid = None
        for line in out.splitlines():
            if line.startswith('p'):
                pid = line[1:]
            elif line.startswith('c') and pid:
                holders[pid] = line[1:]
        return holders or {'?': 'another process'}

    def _adopt(self, holders):
        """Recreate the lost PID file if 'holders' are our own server.

        The server is recognized by the PID file in its command line (the
        current or the legacy one).  Its master process is the holder whose
        parent is not a holder itself (the workers share the listening socket).
        Returns True if the PID file was recreated.
        """
        try:
            out = subprocess.run(['ps', '-o', 'pid=,ppid=,command=', '-p', ','.join(holders)],
                                 capture_output=True, text=True).stdout
        except OSError:
            return False
        procs = {}
        for line in out.splitlines():
            pid, ppid, command = line.split(None, 2)
            procs[pid] = (ppid, command)
        pid_files = (self._pid_file(), self._legacy_pid_file())
        masters = [pid for pid, (ppid, command) in procs.items()
                   if ppid not in procs and any(f' {pf} ' in command + ' ' for pf in pid_files)]
        if len(masters) != 1:
            return False
        print(f"Adopting the running server (pid {masters[0]}), its PID file was lost")
        path = Path(self._pid_file())
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(masters[0] + '\n')
        return True

    def _start(self):
        args, env = self._build_args()
        if self.remote:
            print(f"Starting {self.config.app_type} app {self.config.module} "
                  f"on {self.remote.host}:{self.config.port}")
            env_str = ' '.join(f'{k}={shlex.quote(v)}' for k, v in env.items())
            self._ssh_exec(env_str + ' ' + ' '.join(shlex.quote(a) for a in args), tty=True)
        else:
            holders = self._local_port_holders()
            if holders:
                if '?' not in holders and self._adopt(holders):
                    self._reload()
                    return
                holder = ('another process' if '?' in holders else
                          ', '.join(f'PID {p} ({c})' for p, c in holders.items()))
                die(f"Port {self.config.port} is already in use by {holder}. "
                    f"Stop it (e.g. 'kill <pid>') and try again.")
            Path(self._pid_file()).parent.mkdir(parents=True, exist_ok=True)
            print(f"Starting {self.config.app_type} app {self.config.module} "
                  f"on http://127.0.0.1:{self.config.port}")
            os.execve(args[0], args, local_env(**env))

    def _reload(self):
        pf = self._pid_file()
        if self.remote:
            print(f"Reloading {self.config.module} on {self.remote.host}")
            self._ssh_exec(f'kill -HUP $(cat {shlex.quote(pf)})')
        else:
            pid = int(Path(pf).read_text().strip())
            print(f"Reloading {self.config.module} (pid {pid})")
            os.kill(pid, signal.SIGHUP)


class GunicornCtl(AppCtl):
    BACKEND = 'gunicorn'

    def _build_args(self):
        config = self.config
        config_file = self._config_file()
        args = [
            f'{self._venv_bin()}/gunicorn',
            '--bind', f'127.0.0.1:{config.port}',
            '--workers', '2',
            '--timeout', '30',
            '--worker-tmp-dir', '/tmp',
            '--pid', self._pid_file(),
            '--access-logfile', '-',
            '--error-logfile', '-',
        ]
        if config.app_type == 'asgi':
            args += ['--worker-class', 'uvicorn.workers.UvicornWorker']
        args.append(config.module)
        return args, {'PYTHONOPTIMIZE': '0', 'PYTHONUNBUFFERED': '1',
                      config.config_env: config_file}


class UwsgiCtl(AppCtl):
    BACKEND = 'uwsgi'

    def _build_args(self):
        config = self.config
        config_file = self._config_file()
        args = [
            f'{self._venv_bin()}/uwsgi',
            '--http', f':{config.port}',
            '--module', config.module,
            '--master',
            '--processes', '1',
            '--pidfile', self._pid_file(),
        ]
        if config.python_path:
            args += ['--python-path', f'{self.site_dir}/{config.python_path}']
        args += ['--optimize', '0',
                 '--route-run', f'addvar:{config.config_env}={config_file}']
        return args, {'PYTHONOPTIMIZE': '0', 'PYTHONUNBUFFERED': '1',
                      config.config_env: config_file}


class SystemdCtl(AppCtl):
    BACKEND = 'systemd'

    def _is_running(self):
        cmd = f'systemctl is-active --quiet {self.config.service}'
        if self.remote:
            return self._ssh_probe(cmd) == 0
        return subprocess.run(shlex.split(cmd),
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

    # Unlike a process backend there is no foreground server to keep alive, so
    # both start and reload restart the unit and then follow its journal.

    def _restart(self, verb):
        service = self.config.service
        where = f" on {self.remote.host}" if self.remote else ""
        print(f"{verb} {service} service{where}")
        # -o cat drops the syslog prefix (timestamp/host/unit) so tracebacks in
        # the output stay parsable (File lines at the start of the line).
        cmd = f'sudo systemctl restart {service} && sudo journalctl -u {service} -f -o cat'
        if self.remote:
            self._ssh_exec(cmd, tty=True)  # TTY for the sudo password prompt.
        else:
            os.execvp('sh', ['sh', '-c', cmd])

    def _start(self):
        self._restart('Starting')

    def _reload(self):
        self._restart('Reloading')


BACKENDS = {cls.BACKEND: cls for cls in AppCtl.__subclasses__()}


def main():
    argv = sys.argv[1:]
    if len(argv) != 1 or argv[0] in ('-h', '--help'):
        die(__doc__.strip())
    config = read_app_ini(argv[0])
    BACKENDS[config.backend](config).run()


if __name__ == '__main__':
    main()
