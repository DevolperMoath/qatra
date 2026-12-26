"""Qatra's iPhone engine: yt-dlp running inside the app.

There is no ffmpeg and no way to start other programs on iOS, so this picks formats that
Apple's own frameworks can open; the Swift side joins picture and sound afterwards.
"""
import hashlib
import json
import os
import ssl
import sys
import threading
import urllib.request

import _qatra

STATE = {}
CANCELLED = set()
LOCK = threading.RLock()


def dispatch(name, payload):
    try:
        return json.dumps({'ok': COMMANDS[name](**json.loads(payload))})
    except BaseException as e:   # nothing may escape into Swift
        if type(e).__name__ == 'DownloadCancelled':
            return json.dumps({'cancelled': True})
        text = str(e) or type(e).__name__
        return json.dumps({'error': text if 'ERROR' in text else 'ERROR: ' + text})


# ---------------------------------------------------------------- start and update

def _key(v):
    return tuple(int(x) for x in v.split('.') if x.isdigit())


def start(data):
    """Loads yt-dlp: a newer downloaded copy if there is one, otherwise the bundled one."""
    with LOCK:
        if 'version' in STATE:
            return STATE['version']
        from importlib.metadata import version
        STATE['dir'] = os.path.join(data, 'engine')
        os.makedirs(STATE['dir'], exist_ok=True)
        bundled, extra = version('yt-dlp'), []
        current = os.path.join(STATE['dir'], 'current.json')
        try:
            with open(current) as f:
                cur = json.load(f)
            files = [os.path.join(STATE['dir'], n) for n in cur['files']]
            if _key(cur['version']) > _key(bundled) and all(map(os.path.isfile, files)):
                extra = files
        except (OSError, ValueError, KeyError):
            pass
        sys.path[:0] = extra
        try:
            _load()
        except Exception:
            if not extra:
                raise
            # The downloaded copy is broken: go back to the bundled one
            for p in extra:
                sys.path.remove(p)
            for m in [m for m in sys.modules if m.split('.')[0] in ('yt_dlp', 'yt_dlp_ejs')]:
                del sys.modules[m]
            os.remove(current)
            _load()
        from yt_dlp.version import __version__
        STATE['version'] = __version__
        return __version__


def _load():
    import yt_dlp  # noqa: F401
    import yt_dlp.extractor.youtube  # noqa: F401
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
    from yt_dlp.extractor.youtube.jsc.provider import register_preference, register_provider
    from yt_dlp.extractor.youtube.pot._provider import BuiltinIEContentProvider

    @register_provider
    class AppleJCP(EJSBaseJCP, BuiltinIEContentProvider):
        """Solves YouTube's JavaScript challenges with the JavaScriptCore built into iOS."""
        PROVIDER_NAME = 'apple'
        JS_RUNTIME_NAME = 'apple'

        def is_available(self, /):
            return self._available

        def _run_js_runtime(self, stdin, /):
            return _qatra.js(stdin)

    register_preference(AppleJCP)(lambda provider, requests: 2000)


def _get(url):
    import certifi
    ctx = ssl.create_default_context(cafile=certifi.where())
    with urllib.request.urlopen(url, timeout=60, context=ctx) as r:
        return r.read()


def update():
    meta = json.loads(_get('https://pypi.org/pypi/yt-dlp/json'))
    new = meta['info']['version']
    if _key(new) <= _key(STATE['version']):
        return {'version': new, 'changed': False}
    want = [meta]
    for req in meta['info']['requires_dist'] or []:
        spec = req.split(';')[0].replace(' ', '')
        if spec.startswith('yt-dlp-ejs=='):
            want.append(json.loads(_get(f'https://pypi.org/pypi/yt-dlp-ejs/{spec.split("==")[1]}/json')))
    names = []
    for m in want:
        w = next(u for u in m['urls'] if u['filename'].endswith('-none-any.whl'))
        blob = _get(w['url'])
        if hashlib.sha256(blob).hexdigest() != w['digests']['sha256']:
            raise RuntimeError('update arrived damaged')
        name = os.path.basename(w['filename'])
        with open(os.path.join(STATE['dir'], name), 'wb') as f:
            f.write(blob)
        names.append(name)
    tmp = os.path.join(STATE['dir'], 'current.tmp')
    with open(tmp, 'w') as f:
        json.dump({'version': new, 'files': names}, f)
    os.replace(tmp, os.path.join(STATE['dir'], 'current.json'))
    for n in os.listdir(STATE['dir']):
        if n.endswith('.whl') and n not in names:
            os.remove(os.path.join(STATE['dir'], n))
    return {'version': new, 'changed': True}


# ---------------------------------------------------------------- choosing formats

APPLE_VIDEO = ('avc', 'h264', 'hev', 'hvc', 'h265', 'mp4v')


def _has(f, k):
    return f.get(k) not in (None, 'none')


def _hls(f):
    return 'm3u8' in (f.get('protocol') or '')


def _video_ok(f):
    if f.get('has_drm') or f.get('vcodec') == 'none':
        return False
    v = (f.get('vcodec') or '').lower()
    return (f.get('ext') in ('mp4', 'mov', 'm4v')) and (not v or v.startswith(APPLE_VIDEO))


def _audio_ok(f):
    return not f.get('has_drm') and f.get('acodec') != 'none' and f.get('vcodec') == 'none' \
        and f.get('ext') in ('m4a', 'mp3', 'mp4')


def _side(f):
    h, w = f.get('height') or 0, f.get('width') or 0
    return min(h, w) if h and w else h


def choose(formats, kind, height):
    """formats is sorted worst to best. Returns the one or two formats to download."""
    audio = [f for f in formats if _audio_ok(f)]
    audio.sort(key=lambda f: not _hls(f))
    # A file that already holds both; an unknown codec counts as present
    both = [f for f in formats if _video_ok(f) and f.get('acodec') != 'none']
    only = [f for f in formats if _video_ok(f) and f.get('acodec') == 'none'] if audio else []
    if kind == 'audio':
        pick = audio or both
        return [max(enumerate(pick), key=lambda p: (not _hls(p[1]), p[0]))[1]] if pick else []

    def rank(p):
        i, f = p
        s = _side(f)
        fits = not height or s <= height * 1.05
        return (fits, s if fits else -s, not _hls(f), _has(f, 'vcodec'), i)
    pool = list(enumerate(both + only))
    if not pool:
        silent = [f for f in formats if _video_ok(f)]
        return silent[-1:]
    # At the same size prefer one file over two
    best = max(pool, key=lambda p: rank(p)[:3] + (p[0] < len(both), p[0]))[1]
    if best.get('acodec') != 'none':
        return [best]
    # HLS pieces are usually MPEG-TS, which can't be joined here: take a complete file if there is one
    if _hls(best) and both:
        return [max(enumerate(both), key=lambda p: rank(p)[:3])[1]]
    return [best, audio[-1]]


# ---------------------------------------------------------------- info and download

class Log:
    def debug(self, m): pass
    def info(self, m): pass
    def warning(self, m): pass
    def error(self, m): pass


def _options(**kw):
    return {
        'quiet': True, 'no_warnings': True, 'logger': Log(), 'noplaylist': True, 'playlist_items': '1',
        'socket_timeout': 20, 'cachedir': os.path.join(STATE['dir'], 'cache'), 'fixup': 'never',
        'js_runtimes': {}, 'color': 'never', 'noprogress': True, **kw}


def _first(info):
    if info.get('_type') == 'playlist':
        n = info.get('playlist_count') or 0
        info = next(iter(info.get('entries') or []), None)
        if not info:
            raise RuntimeError('ERROR: Unsupported URL')
        info['playlist_count'] = n
    return info


def info(url):
    import yt_dlp
    with yt_dlp.YoutubeDL(_options(format=lambda ctx: iter(ctx['formats'][-1:]))) as y:
        i = _first(y.extract_info(url, download=False))
        fs = i.get('formats') or [i]
        good = [f for f in fs if _video_ok(f)]
        sound = [f for f in fs if _audio_ok(f)]
        if not good and not sound and not i.get('is_live'):
            raise RuntimeError('ERROR: DRM' if any(f.get('has_drm') for f in fs) else 'ERROR: Requested format is not available')
        keep = ('title', 'duration', 'thumbnail', 'webpage_url_domain', 'is_live', 'playlist_count')
        out = {k: i.get(k) for k in keep if i.get(k) is not None}
        out['formats'] = [{k: f.get(k) for k in ('width', 'height', 'vcodec', 'ext') if f.get(k) is not None} for f in good]
        return json.dumps(out)


def download(job, url, kind, height, folder):
    import yt_dlp
    from yt_dlp.utils import DownloadCancelled
    CANCELLED.discard(job)
    done = []

    def check():
        if job in CANCELLED:
            raise DownloadCancelled

    def hook(d):
        check()
        i = d.get('info_dict') or {}
        if d['status'] == 'finished':
            done.append({'path': d['filename'], 'video': i.get('vcodec') != 'none', 'audio': i.get('acodec') != 'none'})
        cells = [i.get('format_id')] + [d.get(k) for k in (
            'downloaded_bytes', 'total_bytes', 'total_bytes_estimate', 'speed', 'eta', 'fragment_index', 'fragment_count')]
        _qatra.emit(job, 'QP|' + '|'.join('NA' if c is None else str(c) for c in cells))

    def pick(ctx):
        chosen = choose([dict(f) for f in ctx['formats']], kind, height)
        if chosen:
            _qatra.emit(job, 'QN|' + '+'.join('x' for _ in chosen))
        yield from chosen

    os.makedirs(folder, exist_ok=True)
    opts = _options(format=pick, progress_hooks=[hook], updatetime=False, overwrites=True,
                    outtmpl=os.path.join(folder.replace('%', '%%'), '%(format_id).40B.%(ext)s'))
    with yt_dlp.YoutubeDL(opts) as y:
        i = _first(y.extract_info(url, download=True))
        check()
        name = yt_dlp.utils.sanitize_filename(i.get('title') or 'video').strip('. ') or 'video'
    if not done:
        raise RuntimeError('ERROR: Requested format is not available')
    for f in done:   # MPEG-TS is not something Apple's frameworks open from a file
        with open(f['path'], 'rb') as h:
            f['ts'] = h.read(1) == b'G'
    while len(name.encode()) > 150:
        name = name[:-1]
    return {'files': done, 'name': name.strip()}


def cancel(job):
    CANCELLED.add(job)
    return True


COMMANDS = {'start': start, 'update': update, 'info': info, 'download': download, 'cancel': cancel}
