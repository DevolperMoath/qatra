"""Qatra on a server: a private, password-protected page that downloads with yt-dlp.

Settings (environment): PASSWORD (required), PORT, COOKIES (path of an optional cookies.txt).
"""
import base64
import collections
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
PASSWORD = os.environ.get('PASSWORD', '').strip()
PORT = int(os.environ.get('PORT', '10000'))
COOKIES = os.environ.get('COOKIES', '/etc/secrets/cookies.txt')
YTDLP = os.environ.get('YTDLP', sys.executable + ' -m yt_dlp').split()
ALLOW_PRIVATE = os.environ.get('ALLOW_PRIVATE') == '1'      # tests only
WORK = tempfile.mkdtemp(prefix='qatra-')
KEEP = 30 * 60          # finished files are deleted after this many seconds
MAX_FILE = '1500M'
SESSION = 60 * 24 * 3600


class Refused(Exception):
    """An error whose text is safe to show."""


# ---------------------------------------------------------------- password and session

# The signing key comes from the password, so logins survive restarts and end when it changes
KEY = hashlib.scrypt(PASSWORD.encode() or b'-', salt=b'qatra-session-v1', n=2 ** 14, r=8, p=1) if PASSWORD else b''
WRONG = collections.deque()
LOCK = threading.RLock()


def make_session():
    body = f'{int(time.time()) + SESSION}.{base64.urlsafe_b64encode(os.urandom(12)).decode()}'
    return body + '.' + hmac.new(KEY, body.encode(), 'sha256').hexdigest()


def good_session(value):
    try:
        body, sig = value.rsplit('.', 1)
        fresh = int(body.split('.')[0]) > time.time()
    except ValueError:
        return False
    return hmac.compare_digest(sig.encode(), hmac.new(KEY, body.encode(), 'sha256').hexdigest().encode()) and fresh


def try_password(given):
    """The limit counts everyone together: addresses can be faked, and only one person uses this."""
    with LOCK:
        now = time.time()
        while WRONG and WRONG[0] < now - 300:
            WRONG.popleft()
        if len(WRONG) >= 8:
            return 'محاولات كثيرة غلط. انتظر 5 دقايق.'
        if hmac.compare_digest(given.strip().encode(), PASSWORD.encode()):
            return None
        WRONG.append(now)
    time.sleep(0.6)
    return 'الرقم السري غلط.'


# ---------------------------------------------------------------- yt-dlp

def check_link(text):
    m = re.search(r'https?://\S+', text or '', re.I)
    url = m.group(0).strip('<>"\'،؛') if m else 'https://' + (text or '').strip()
    p = urllib.parse.urlsplit(url)
    if not p.hostname or '.' not in p.hostname or re.search(r'\s', url):
        raise Refused('هذا مو رابط صحيح. لازم يبدأ بـ https')
    if not ALLOW_PRIVATE:
        try:
            found = socket.getaddrinfo(p.hostname, None)
        except OSError:
            raise Refused('ما قدرت أوصل للموقع. تأكد من الرابط.') from None
        if any(not ipaddress.ip_address(a[4][0].split('%')[0]).is_global for a in found):
            raise Refused('هذا الرابط لشبكة خاصة، وما ينفتح من السيرفر.')
    return url


def common():
    a = [*YTDLP, '--ignore-config', '--encoding', 'utf-8', '--no-playlist', '--playlist-items', '1', '--no-warnings',
         '--socket-timeout', '20', '--cache-dir', os.path.join(WORK, 'cache')]
    if os.path.isfile(COOKIES):
        # yt-dlp writes the file back, and the original is read-only
        mine = os.path.join(WORK, 'cookies.txt')
        with LOCK:
            if not os.path.exists(mine):
                shutil.copyfile(COOKIES, mine)
                os.chmod(mine, 0o600)
        a += ['--cookies', mine]
    return a


def explain(err):
    lines = [x for x in err.splitlines() if 'ERROR' in x] or err.splitlines() or ['']
    s = lines[-1].lower()

    def has(*w):
        return any(x in s for x in w)
    if has('drm'):
        return 'المقطع محمي بتشفير DRM، وما ينحمّل.'
    if has('unsupported url'):
        return 'ما لقيت فيديو في هذا الرابط، أو الموقع مو مدعوم.'
    if has('not a bot', 'page needs to be reloaded'):
        return ('يوتيوب رفض السيرفر حتى مع الحساب. جدّد ملف الحساب في Render، أو حمّله من تطبيق قطرة على نت البيت.'
                if os.path.isfile(COOKIES) else 'يوتيوب رفض السيرفر. حط ملف حساب يوتيوب في Render، أو حمّله من تطبيق قطرة على نت البيت.')
    if has('http error 429', 'too many requests'):
        return 'الموقع حظر الطلبات مؤقتًا. انتظر شوي وجرّب مرة ثانية.'
    if has('file is larger than'):
        return 'المقطع كبير على السيرفر. اختر جودة أقل.'
    if has('private video', 'is private'):
        return 'المقطع خاص.'
    if has('log in', 'login', 'sign in', 'cookies', 'members-only', 'authentication'):
        return 'المقطع يحتاج تسجيل دخول.'
    if has('not available in your', 'geo restrict', 'geo-restrict', 'from your location'):
        return 'المقطع غير متاح في بلد السيرفر.'
    if has('no space left'):
        return 'مساحة السيرفر امتلت. انتظر شوي وجرّب.'
    if has('timed out', 'connection refused', 'unreachable', 'failed to resolve', 'name resolution', 'http error 403'):
        return 'الموقع رفض السيرفر أو ما رد. جرّبه من التطبيق.'
    if has('unavailable', 'http error 404', 'has been removed', 'does not exist'):
        return 'المقطع محذوف أو غير متاح.'
    if has('requested format'):
        return 'ما لقيت صيغة مناسبة لهذا المقطع.'
    print('unexplained:', lines[-1][:300], flush=True)
    return 'فشل: ' + lines[-1].replace('ERROR: ', '')[:180]


def info(url):
    try:
        r = subprocess.run([*common(), '--dump-json', '--', url], capture_output=True, text=True, encoding='utf-8',
                           errors='replace', timeout=150)
    except subprocess.TimeoutExpired:
        raise Refused('الموقع تأخر في الرد. جرّب مرة ثانية.') from None
    line = next((x for x in r.stdout.splitlines() if x.startswith('{')), None)
    if r.returncode or not line:
        raise Refused(explain(r.stderr))
    o = json.loads(line)
    if o.get('is_live'):
        raise Refused('هذا بث مباشر. انتظر لين يخلص وينزل كمقطع.')
    video = [f for f in o.get('formats') or [] if (f['vcodec'] != 'none' if f.get('vcodec') else
             f.get('height') or f.get('ext') in ('mp4', 'webm', 'mov', 'mkv', 'flv'))]
    sides = {min(f.get('width') or f['height'], f['height']) for f in video if f.get('height')}
    heights = [s for s in (2160, 1440, 1080, 720, 480, 360) if any(s * .76 < h <= s for h in sides)][:5]
    thumb = o.get('thumbnail') or ''
    return {'url': url, 'title': o.get('title') or 'بدون عنوان', 'site': o.get('webpage_url_domain') or '',
            'duration': o.get('duration'), 'thumb': re.sub('^http:', 'https:', thumb), 'heights': heights,
            'hasVideo': bool(video), 'playlistCount': o.get('playlist_count') or 0}


def num(s):
    try:
        return float(s)
    except ValueError:
        return None


class Job:
    def __init__(self, id, i, kind, height):
        self.id, self.info, self.kind, self.height = id, i, kind, height
        self.dir = os.path.join(WORK, 'job-' + hashlib.sha256(id.encode()).hexdigest()[:20])
        self.view = {'state': 'waiting', 'progress': 0}
        self.proc = self.file = None
        self.stopped = False
        self.ended = None

    def public(self):
        return {'id': self.id, 'i': self.info, 's': {'kind': self.kind, 'height': self.height}, **self.view}

    def args(self):
        a = [*common(), '--newline', '--progress', '--no-mtime', '--trim-filenames', '120', '--max-filesize', MAX_FILE,
             '--concurrent-fragments', '2', '--progress-template',
             'download:QP|%(info.format_id)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s'
             '|%(progress.speed)s|%(progress.eta)s|%(progress.fragment_index)s|%(progress.fragment_count)s',
             '--progress-template', 'postprocess:QW|%(progress.status)s',
             '--print', 'before_dl:QN|%(format_id)s', '--print', 'after_move:QF|%(filepath)s']
        if self.kind == 'audio':      # M4A needs no conversion, which the small free server is slow at
            a += ['-f', 'ba[ext=m4a]/ba/b', '-x', '--audio-format', 'm4a', '-o', '%(title).90B.%(ext)s']
        else:
            res = f'res:{self.height},' if self.height else 'res,'
            a += ['-f', 'bv*+ba/b', '-S', res + 'vcodec:h264,acodec:aac', '--merge-output-format', 'mp4', '--remux-video', 'mp4',
                  '-o', '%(title).90B%(height& {}p|)s.%(ext)s']
        return [*a, '-P', self.dir, '--', self.info['url']]

    def run(self):
        os.makedirs(self.dir, exist_ok=True)
        with LOCK:
            if self.stopped:
                return
            self.view = {'state': 'running', 'progress': 0}
            self.proc = subprocess.Popen(self.args(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                         encoding='utf-8', errors='replace', start_new_session=True)
        errors = []
        reader = threading.Thread(target=lambda: errors.extend(self.proc.stderr), daemon=True)
        reader.start()
        parts, seen, best = 1, [], 0.0
        for line in self.proc.stdout:
            c = line.rstrip('\n').split('|')
            if c[0] == 'QN':
                parts = line.count('+') + 1
            elif c[0] == 'QW':
                best = max(best, .98) if best > .8 else best
                self.view = {'state': 'processing', 'progress': best}
            elif c[0] == 'QF':
                self.file = line.rstrip('\n')[3:]
            elif c[0] == 'QP' and len(c) >= 9:
                done, total, guess, speed, eta, fi, fc = map(num, c[-7:])
                if c[1] not in seen:
                    seen.append(c[1])
                total = total or guess
                f = (done or 0) / total if total else fi / fc if fi is not None and fc else None
                if f is not None:
                    f = min(max(f, 0), 1)
                    best = max(best, f * .97 if parts < 2 else f * .88 if len(seen) < 2 else .88 + f * .09)
                self.view = {'state': 'running', 'progress': best, 'done': done, 'speed': speed, 'eta': eta}
        self.proc.wait()
        reader.join(5)
        self.ended = time.time()
        if self.stopped:
            shutil.rmtree(self.dir, ignore_errors=True)
        elif self.proc.returncode == 0 and self.file and os.path.isfile(self.file):
            self.view = {'state': 'done', 'progress': 1}
        else:
            text = ''.join(errors) or ('ERROR: file is larger than max' if self.proc.returncode == 0 else '')
            shutil.rmtree(self.dir, ignore_errors=True)
            self.view = {'state': 'failed', 'progress': 0, 'msg': explain(text)}

    def stop(self):
        with LOCK:
            self.stopped = True
            self.ended = self.ended or time.time()
            self.view = {'state': 'cancelled', 'progress': 0}
            if self.proc and self.proc.poll() is None:
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


JOBS = collections.OrderedDict()
WAKE = threading.Condition(LOCK)


def worker():
    """One download at a time: the free server has little memory."""
    while True:
        with WAKE:
            job = next((j for j in JOBS.values() if j.view['state'] == 'waiting'), None)
            if job is None:
                WAKE.wait(30)
        if job:
            try:
                job.run()
            except Exception as e:      # keep the queue alive
                print('job failed:', repr(e), flush=True)
                job.ended, job.view = time.time(), {'state': 'failed', 'progress': 0, 'msg': 'صار خطأ في السيرفر. جرّب مرة ثانية.'}
        with LOCK:
            for k in [k for k, j in JOBS.items() if j.ended and j.ended < time.time() - KEEP]:
                shutil.rmtree(JOBS.pop(k).dir, ignore_errors=True)


def api(m):
    t = m.get('t')
    if t == 'jobs':
        with LOCK:
            return {'jobs': [j.public() for j in JOBS.values()]}
    if t == 'info':
        return {'info': info(check_link(str(m.get('url') or '')))}
    id = str(m.get('id') or '')[:64]
    if t == 'start' and id:
        i, h = m.get('info') or {}, m.get('height')
        keep = {k: i.get(k) for k in ('title', 'site', 'duration', 'thumb', 'heights', 'hasVideo', 'playlistCount')}
        job = Job(id, {**keep, 'url': check_link(str(i.get('url') or ''))}, 'audio' if m.get('kind') == 'audio' else 'video',
                  h if isinstance(h, int) else None)
        with WAKE:
            if sum(j.ended is None for j in JOBS.values()) >= 10:
                raise Refused('القائمة ممتلئة. انتظر لين يخلص شي.')
            old = JOBS.pop(id, None)
            if old:
                old.stop()
                shutil.rmtree(old.dir, ignore_errors=True)
            JOBS[id] = job
            WAKE.notify_all()
        return {}
    if t in ('cancel', 'remove') and id in JOBS:
        JOBS[id].stop()
        if t == 'remove':
            with LOCK:
                shutil.rmtree(JOBS.pop(id).dir, ignore_errors=True)
        return {}
    return {}


# ---------------------------------------------------------------- pages

def read(name):
    with open(os.path.join(HERE, name), encoding='utf-8') as f:
        return f.read()


def build_page():
    s = read('ui.html')
    for a, b in ((" script-src 'unsafe-inline'\"", " script-src 'unsafe-inline'; connect-src 'self'; manifest-src 'self'\""),
                 ('</head>', read('web-head.html') + '</head>'), ("<script>\n'use strict';", read('web-bridge.html') + "<script>\n'use strict';")):
        assert s.count(a) == 1, a
        s = s.replace(a, b)
    return s.encode()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 60

    def log_message(self, *a):      # links and addresses stay out of the logs
        pass

    def send(self, code, body=b'', kind='application/json', **headers):
        if isinstance(body, dict):
            body = json.dumps(body).encode()
        self.send_response(code)
        for k, v in {'Content-Type': kind, 'Content-Length': str(len(body)), 'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex',
                     'X-Frame-Options': 'DENY', 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer',
                     **{k.replace('_', '-'): v for k, v in headers.items()}}.items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def signed_in(self):
        for c in (self.headers.get('Cookie') or '').split(';'):
            k, _, v = c.strip().partition('=')
            if k == 'qatra' and good_session(v):
                return True
        return False

    def cookie(self, value, age):
        safe = '; Secure' if self.headers.get('X-Forwarded-Proto') == 'https' else ''
        return f'qatra={value}; Path=/; Max-Age={age}; HttpOnly; SameSite=Lax{safe}'

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == '/healthz':
            return self.send(200, b'ok', 'text/plain')
        if path == '/icon.png':
            with open(os.path.join(HERE, 'icon.png'), 'rb') as f:
                return self.send(200, f.read(), 'image/png')
        if path == '/manifest.json':
            return self.send(200, {'name': 'قطرة', 'short_name': 'قطرة', 'display': 'standalone', 'start_url': '/', 'dir': 'rtl', 'lang': 'ar',
                                   'background_color': '#051a29', 'theme_color': '#084d61',
                                   'icons': [{'src': '/icon.png', 'sizes': '512x512', 'type': 'image/png'}]})
        if path == '/':
            return self.send(200, PAGE if self.signed_in() else LOGIN, 'text/html; charset=utf-8')
        if path.startswith('/file/') and self.signed_in():
            job = JOBS.get(urllib.parse.unquote(path[6:]))
            if job and job.view['state'] == 'done' and os.path.isfile(job.file):
                return self.send_file(job.file)
        self.send(404, 'الملف ما عاد موجود. حمّله مرة ثانية.'.encode(), 'text/plain; charset=utf-8')

    def send_file(self, path):
        size = os.path.getsize(path)
        start, end, code = 0, size - 1, 200
        m = re.fullmatch(r'bytes=(\d*)-(\d*)', self.headers.get('Range') or '')
        if m and (m[1] or m[2]):
            if m[1]:
                start, end = int(m[1]), min(int(m[2] or size), size - 1)
            else:
                start = max(size - int(m[2]), 0)
            if start > end:
                return self.send(416, b'', 'text/plain', Content_Range=f'bytes */{size}')
            code = 206
        name = os.path.basename(path)
        self.send_response(code)
        self.send_header('Content-Type', 'audio/mp4' if name.endswith('.m4a') else 'video/mp4' if name.endswith('.mp4') else 'application/octet-stream')
        self.send_header('Content-Length', str(end - start + 1))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Cache-Control', 'private, no-store')
        self.send_header('Content-Disposition', "attachment; filename*=UTF-8''" + urllib.parse.quote(name))
        if code == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
        self.end_headers()
        if self.command == 'HEAD':
            return
        with open(path, 'rb') as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                b = f.read(min(1 << 17, left))
                if not b:
                    break
                self.wfile.write(b)
                left -= len(b)

    def do_POST(self):
        try:
            n = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            n = -1
        origin = self.headers.get('Origin')
        ok = 0 <= n <= 65536 and (self.headers.get('Content-Type') or '').startswith('application/json') \
            and (not origin or urllib.parse.urlsplit(origin).netloc == self.headers.get('Host'))
        if not ok:
            self.close_connection = True
            return self.send(400, {'error': 'طلب غير صحيح.'})
        try:
            m = json.loads(self.rfile.read(n) or b'{}')
            assert isinstance(m, dict)
        except (ValueError, AssertionError):
            return self.send(400, {'error': 'طلب غير صحيح.'})
        if self.path == '/login':
            bad = try_password(str(m.get('password') or ''))
            return self.send(403, {'error': bad}) if bad else self.send(200, {}, Set_Cookie=self.cookie(make_session(), SESSION))
        if self.path == '/logout':
            return self.send(200, {}, Set_Cookie=self.cookie('', 0))
        if self.path != '/api' or not self.signed_in():
            return self.send(401, {'error': 'سجّل دخولك من جديد.'})
        try:
            self.send(200, api(m))
        except Refused as e:
            self.send(200, {'error': str(e)})
        except (BrokenPipeError, ConnectionResetError):
            raise
        except Exception as e:
            print('api failed:', repr(e), flush=True)
            self.send(500, {'error': 'صار خطأ في السيرفر. جرّب مرة ثانية.'})


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], (ConnectionError, TimeoutError)):
            super().handle_error(request, client_address)


if __name__ == '__main__':
    if len(PASSWORD) < 6:
        sys.exit('PASSWORD must be set to at least 6 characters')
    PAGE, LOGIN = build_page(), read('login.html').encode()
    threading.Thread(target=worker, daemon=True).start()
    print('Qatra is ready on port', PORT, '| YouTube account file:', os.path.isfile(COOKIES), flush=True)
    Server(('0.0.0.0', PORT), Handler).serve_forever()
