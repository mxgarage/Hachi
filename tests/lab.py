"""Loopback-only fixture; never starts an official client or reads credentials."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
from datetime import datetime, timedelta, timezone

# HACHI_APP: test an already-built (e.g. downloaded, signed) Hachi.app instead of build/Hachi.app
APP = Path(os.environ.get('HACHI_APP') or Path(__file__).resolve().parents[1] / 'build/Hachi.app') / 'Contents/MacOS/Hachi'
CASES = dict(approved=(200, {'route': 'lab-approved'}, 'matched'), drift=(200, {'route': 'lab-other'}, 'mismatch'), malformed=(200, 'not-json', 'unknown'), outage=(503, {}, 'unknown'), redirect=(302, {}, 'unknown'), oversize=(200, {'route': 'lab-approved', 'pad': 'x' * 2048}, 'unknown'))
seen = []

class Observer(BaseHTTPRequestHandler):
    def do_GET(self):
        seen.append((self.path, self.headers.get('Authorization'), self.headers.get('Cookie')))
        status, body, _ = CASES.get(self.path.strip('/'), (404, {}, 'unknown'))
        self.send_response(status)
        if status == 302:
            self.send_header('Location', '/approved')
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def log_message(self, *args):
        pass

def run(*args):
    return subprocess.run([str(APP), *args], capture_output=True, text=True, timeout=10)

def status(record, raw=None):
    """Run `status --json` against a synthetic record file (None = no file). Returns (exit code, parsed JSON, stdout)."""
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / 'record.json'
        if record is not None or raw is not None:
            path.write_text(raw if raw is not None else json.dumps(record))
        r = subprocess.run([str(APP), 'status', '--json'], capture_output=True, text=True, timeout=10,
                           env={**os.environ, 'HACHI_STATUS_RECORD': str(path)})
    return r.returncode, json.loads(r.stdout), r.stdout

MAPPED = '::' + 'ffff:'  # IPv4-mapped IPv6 prefix, split so repo hygiene does not read it as a real address

def status_cases():
    now = datetime.now(timezone.utc)
    iso = lambda t: t.strftime('%Y-%m-%dT%H:%M:%SZ')
    good = dict(checked_at=iso(now - timedelta(minutes=5)), checks=5, successes=5,
                observed_ip='203.0.113.10', recorded_prefix='203.0.113')
    def with_(**kw):
        return {**good, **kw}
    # (name, record, raw, expected status, expected exit code)
    cases = [
        ('ok', good, None, 'ok', 0),
        ('ok-ipv6', with_(observed_ip='2001:db8:1:2:3:4:5:6', recorded_prefix='2001:db8:1::/48'), None, 'ok', 0),
        ('attention', with_(observed_ip='198.51.100.7'), None, 'attention', 1),
        ('family-differs', with_(observed_ip='2001:db8:1::1'), None, 'unverified', 2),
        ('ipv4-mapped', with_(observed_ip=MAPPED + '203.0.113.10'), None, 'ok', 0),
        ('ipv4-mapped-other', with_(observed_ip=MAPPED + '198.51.100.7'), None, 'attention', 1),
        ('wide-mask', with_(recorded_prefix='203.0.113.0/16'), None, 'setup_incomplete', 2),
        ('mapped-wide-mask', with_(recorded_prefix=MAPPED + '203.0.113.0/112'), None, 'setup_incomplete', 2),
        ('mapped-mask-24', with_(recorded_prefix=MAPPED + '203.0.113.0/120'), None, 'ok', 0),
        ('loopback-v6', with_(observed_ip='::1', recorded_prefix='2001:db8:1::/48'), None, 'unverified', 2),
        ('stale', with_(checked_at=iso(now - timedelta(days=3))), None, 'stale', 2),
        ('no-file', None, None, 'setup_incomplete', 2),
        ('empty-record', {}, None, 'setup_incomplete', 2),
        ('no-recorded-prefix', {k: v for k, v in good.items() if k != 'recorded_prefix'}, None, 'setup_incomplete', 2),
        ('bad-recorded-prefix', with_(recorded_prefix='not-an-address'), None, 'setup_incomplete', 2),
        ('unstable', with_(successes=4), None, 'unverified', 2),
        ('no-checks', with_(checks=0, successes=0), None, 'unverified', 2),
        ('successes-exceed-checks', with_(successes=6), None, 'unverified', 2),
        ('no-observed', {k: v for k, v in good.items() if k != 'observed_ip'}, None, 'unverified', 2),
        ('bad-observed', with_(observed_ip='999.1.1.1'), None, 'unverified', 2),
        ('no-time', {k: v for k, v in good.items() if k != 'checked_at'}, None, 'unverified', 2),
        ('future-time', with_(checked_at=iso(now + timedelta(hours=2))), None, 'unverified', 2),
        ('malformed', None, 'not-json', 'unverified', 2),
        ('provider-entry-string', None, '{"providers": {"claude": "x"}}', 'unverified', 2),
        ('provider-entry-null', None, '{"providers": {"claude": null}}', 'unverified', 2),
        ('wrong-type', with_(checks='5'), None, 'unverified', 2),
    ]
    for name, record, raw, expected, code in cases:
        rc, out, text = status(record, raw)
        assert (rc, out['status']) == (code, expected), (name, rc, out)
        assert out['schema'] == 1 and out['needs_cloud_check'] == (expected != 'ok'), (name, out)
        assert set(out) - {'providers'} == {'schema', 'status', 'checked_at', 'checks', 'successes', 'observed_prefix', 'recorded_prefix', 'needs_cloud_check'}, out
        # only the first three segments (IPv6: first 48 bits) may appear; the host part never does
        for full in ('203.0.113.10', '198.51.100.7', '2001:db8:1:2:3:4:5:6', '2001:db8:1::1'):
            assert full not in text, (name, text)
    rc, out, _ = status(with_(observed_ip=MAPPED + '203.0.113.10'))
    assert out['observed_prefix'] == '203.0.113', out
    rc, out, _ = status(good)
    assert out['observed_prefix'] == '203.0.113' and out['recorded_prefix'] == '203.0.113', out
    rc, out, _ = status(with_(observed_ip='198.51.100.7'))
    assert out['observed_prefix'] == '198.51.100' and '.7' not in out['observed_prefix'], out
    rc, out, _ = status(with_(observed_ip='2001:db8:1:2:3:4:5:6'))
    assert out['observed_prefix'] == '2001:db8:1::/48', out
    h = subprocess.run([str(APP), 'status', '--help'], capture_output=True, text=True, timeout=10)
    assert h.returncode == 0 and '只读，不修改任何设置' in h.stdout, h
    print(f'PASS: status --json, {len(cases)} cases covering every status; addresses truncated to the first three segments; --help says read-only')
    record_cases()

def record_cases():
    """A precheck writes the record that `status --json` reads (via the --lab-record hook, same code as a real check)."""
    line = lambda host, ip, exp='203.0.113.10': f'{host}: PASS; IP={ip}; expected={exp}; trace=200 TLS=0; observed_route=x'
    cases = [
        ('all-match', 'passed', [line('a', '203.0.113.10'), line('b', '203.0.113.99')], 'ok', 0),
        ('other-exit', 'blocked', [line('a', '198.51.100.7'), line('b', '198.51.100.7')], 'attention', 1),
        ('two-exits', 'blocked', [line('a', '203.0.113.10'), line('b', '198.51.100.7')], 'unverified', 2),
        ('blocked-but-ip-matches', 'blocked', [line('a', '203.0.113.10')], 'unverified', 2),
        ('lookup-failed', 'blocked', [line('a', '203.0.113.10'), line('b', 'unknown')], 'unverified', 2),
        ('bad-fourth-octet', 'passed', [line('a', '203.0.113.999')], 'unverified', 2),
        ('bad-fourth-octet-text', 'passed', [line('a', '203.0.113.invalid')], 'unverified', 2),
        ('one-expected-missing', 'passed', [line('a', '203.0.113.10'), line('b', '203.0.113.10', 'unknown')], 'unverified', 2),
        ('family-differs', 'passed', [line('a', '2001:db8:1::1')], 'unverified', 2),
        ('no-fields', 'passed', ['synthetic check'], 'setup_incomplete', 2),
        ('no-expected', 'passed', ['a: PASS; IP=203.0.113.10'], 'setup_incomplete', 2),
        ('entry-not-run', 'not-run', ['无法运行预检入口'], 'setup_incomplete', 2),
    ]
    now = datetime.now(timezone.utc).timestamp()
    for name, result, lines, expected, code in cases:
        with tempfile.TemporaryDirectory() as d:
            env = {**os.environ, 'HACHI_STATUS_RECORD': str(Path(d) / 'sub/record.json')}
            w = subprocess.run([str(APP), '--lab-record', result, str(now - 60), 'claude'], input='\n'.join(lines),
                               capture_output=True, text=True, timeout=10, env=env)
            assert w.returncode == 0, (name, w)
            raw = (Path(d) / 'sub/record.json').read_text()
            for full in ('203.0.113.10', '203.0.113.99', '198.51.100.7', '2001:db8:1::1'):
                assert full not in raw, (name, raw)  # only prefixes are stored on disk
            r = subprocess.run([str(APP), 'status', '--json'], capture_output=True, text=True, timeout=10, env=env)
            out = json.loads(r.stdout)
            assert (r.returncode, out['status']) == (code, expected), (name, r.returncode, out, raw)
            assert out['providers'] == {'claude': expected}, (name, out)
    # the hook refuses to run without an explicit record path, so it can never write the user's real record
    env = {k: v for k, v in os.environ.items() if k != 'HACHI_STATUS_RECORD'}
    w = subprocess.run([str(APP), '--lab-record', 'passed', str(now), 'claude'], input=line('a', '203.0.113.10'),
                       capture_output=True, text=True, timeout=10, env=env)
    assert w.returncode == 2, w
    # a non-finite timestamp is rejected
    with tempfile.TemporaryDirectory() as d:
        env = {**os.environ, 'HACHI_STATUS_RECORD': str(Path(d) / 'record.json')}
        w = subprocess.run([str(APP), '--lab-record', 'passed', 'nan', 'claude'], input=line('a', '203.0.113.10'),
                           capture_output=True, text=True, timeout=10, env=env)
        assert w.returncode == 2 and not (Path(d) / 'record.json').exists(), w
    # an old flat record is replaced by the per-provider form; concurrent writes keep both providers (lock file)
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / 'record.json'
        path.write_text(json.dumps({'checked_at': '2026-01-01T00:00:00Z', 'checks': 1, 'successes': 1,
                                    'observed_ip': '203.0.113.10', 'recorded_prefix': '203.0.113'}))
        env = {**os.environ, 'HACHI_STATUS_RECORD': str(path)}
        procs = [subprocess.Popen([str(APP), '--lab-record', 'passed', str(now - 60), p], stdin=subprocess.PIPE,
                                  text=True, env=env) for p in ('claude', 'codex') * 10]
        for proc in procs:
            proc.communicate(line('a', '203.0.113.10'), timeout=20)
            assert proc.returncode == 0
        assert set(json.loads(path.read_text())) == {'providers'}, path.read_text()
        r = subprocess.run([str(APP), 'status', '--json'], capture_output=True, text=True, timeout=10, env=env)
        assert json.loads(r.stdout)['providers'] == {'claude': 'ok', 'codex': 'ok'}, r.stdout
    # an old record turns stale
    with tempfile.TemporaryDirectory() as d:
        env = {**os.environ, 'HACHI_STATUS_RECORD': str(Path(d) / 'record.json')}
        subprocess.run([str(APP), '--lab-record', 'passed', str(now - 3 * 86400), 'claude'], input=line('a', '203.0.113.10'),
                       capture_output=True, text=True, timeout=10, env=env, check=True)
        r = subprocess.run([str(APP), 'status', '--json'], capture_output=True, text=True, timeout=10, env=env)
        assert (r.returncode, json.loads(r.stdout)['status']) == (2, 'stale'), r.stdout
    # one provider's check never hides another's: claude attention, then codex ok → still attention
    with tempfile.TemporaryDirectory() as d:
        env = {**os.environ, 'HACHI_STATUS_RECORD': str(Path(d) / 'record.json')}
        def record(provider, ip):
            result = 'passed' if ip == '203.0.113.10' else 'blocked'
            subprocess.run([str(APP), '--lab-record', result, str(now - 60), provider], input=line('a', ip),
                           capture_output=True, text=True, timeout=10, env=env, check=True)
        def overall():
            r = subprocess.run([str(APP), 'status', '--json'], capture_output=True, text=True, timeout=10, env=env)
            return r.returncode, json.loads(r.stdout)
        record('claude', '198.51.100.7'); record('codex', '203.0.113.10')
        rc, out = overall()
        assert (rc, out['status'], out['providers']) == (1, 'attention', {'claude': 'attention', 'codex': 'ok'}), out
        record('claude', '203.0.113.10')
        rc, out = overall()
        assert (rc, out['status'], out['providers']) == (0, 'ok', {'claude': 'ok', 'codex': 'ok'}), out
    print(f'PASS: precheck writes the status record, {len(cases) + 3} cases; providers kept apart; only address prefixes stored on disk')

def main():
    with ThreadingHTTPServer(('127.0.0.1', 0), Observer) as observer:
        port = observer.server_port
        threading.Thread(target=observer.serve_forever, daemon=True).start()
        try:
            for case, (_, _, expected) in CASES.items():
                r = run('--lab-probe', f'http://127.0.0.1:{port}/{case}', 'lab-approved')
                assert r.returncode == 0, (case, r.stderr, r.returncode)
                assert json.loads(r.stdout) == {'status': expected, 'mode': 'synthetic_probe_only'}, (case, r.stdout)
            rejected = (
                f'http://127.0.0.1:{port}/approved?secret=never-send',
                'https://example.invalid/probe',
                f'http://user:pw@127.0.0.1:{port}/approved',
                f'http://127.0.0.1:{port}/approved#x',
                f'http://localhost:{port}/approved',
                'http://127.0.0.1/approved',
                'http://127.0.0.1:0/approved',
            )
            for url in rejected:
                r = run('--lab-probe', url, 'lab-approved')
                assert r.returncode == 2, (url, r.returncode, r.stdout)
            r = run('--lab-probe', f'http://127.0.0.1:{port}/approved', '')
            assert r.returncode == 2, ('empty expected', r.returncode, r.stdout)
            assert seen == [(f'/{case}', None, None) for case in CASES], seen
            print(f'PASS: {len(CASES)} live loopback scenarios, {len(rejected)} rejected URLs, empty expected rejected; no credentials or redirect follows')
        finally:
            observer.shutdown()
    r = run('--lab-probe', f'http://127.0.0.1:{port}/approved', 'lab-approved')
    assert r.returncode == 0 and json.loads(r.stdout)['status'] == 'unknown', r
    print('PASS: closed-port failure never reports matched')
    status_cases()

if __name__ == '__main__':
    main()
