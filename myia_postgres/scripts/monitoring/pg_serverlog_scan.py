#!/usr/bin/env python3
"""Read-only scan of a `docker logs -t postgres_production` dump.

The lane needs the same reading every 12 h (skill pg-sweep, sections 1b/1c):
statement timeouts, lock waits named by log_lock_waits, killed backends, auth
failures on guessed roles, protocol probes, per-hour picture. This tool makes
that reading deterministic instead of re-written each cycle.

Usage (Windows host, Git Bash or PowerShell):

    docker logs -t --since 2026-12-13T07:30:00Z postgres_production > .tmp\\pg-prod-log.txt 2>&1
    python -I myia_postgres\\scripts\\monitoring\\pg_serverlog_scan.py .tmp\\pg-prod-log.txt

    python -I myia_postgres\\scripts\\monitoring\\pg_serverlog_scan.py --self-test

Read-only: it opens a text file and prints. It never talks to PostgreSQL.
Exit codes: 0 = dump parsed (whatever it contains), 1 = self-test failed,
2 = usage error or no line looked like a `docker logs -t` PostgreSQL entry.

Coverage note: when the dump starts mid-entry the first continuation lines are
ignored. DETAIL/STATEMENT/HINT/CONTEXT/QUERY lines are attached to the entry of
the same pid (docker prints one line per field, each with its own timestamp).
"""

import collections
import datetime
import re
import sys
import tempfile

# log_line_prefix is '%m [%p] ' up to 2026-12-23, '%m [%p] app=%a ' from then on
# (the application name is empty for a session that sent none: "app= LOG: ...").
HEAD = re.compile(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?Z '
    r'\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)? UTC \[(\d+)\] (?:app=(\S*) )?([A-Z]+):\s+(.*)$'
)
ATTACHED_LEVELS = ('DETAIL', 'HINT', 'QUERY', 'CONTEXT', 'STATEMENT')
# `docker logs -t` stamps the continuation lines of a multi-line field as well
DOCKER_PREFIX = re.compile(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s*')

PATTERNS = [
    ('statement_timeout', re.compile(r'canceling statement due to statement timeout')),
    ('lock_timeout', re.compile(r'canceling statement due to lock timeout')),
    ('idle_in_tx_timeout', re.compile(r'terminating connection due to idle-in-transaction session timeout')),
    ('lock_wait_named', re.compile(r'process \d+ still waiting for ')),
    ('lock_acquired', re.compile(r'process \d+ acquired \w+ on .* after ([\d.]+) ms')),
    ('deadlock', re.compile(r'deadlock detected')),
    ('killed_or_crashed', re.compile(r'was terminated by signal|server process .* was terminated')),
    ('admin_terminate', re.compile(r'terminating connection due to administrator command')),
    ('client_reset', re.compile(r'could not receive data from client')),
    ('tls_handshake_eof', re.compile(r'could not accept SSL connection')),
    ('unexpected_eof', re.compile(r'unexpected EOF on client connection')),
    ('conn_received', re.compile(r'connection received:')),
    ('conn_authenticated', re.compile(r'connection authenticated:')),
    ('conn_authorized', re.compile(r'connection authorized:')),
    ('auth_failed', re.compile(r'password authentication failed for user "([^"]+)"')),
    ('no_role', re.compile(r'role "([^"]+)" does not exist')),
    ('no_database', re.compile(r'database "[^"]+" does not exist')),
    ('startup_packet', re.compile(
        r'invalid length of startup packet|invalid startup packet layout|'
        r'unsupported frontend protocol|no PostgreSQL user name specified in startup packet')),
    ('json_refused', re.compile(r'unsupported Unicode escape sequence|invalid input syntax for type json')),
    ('permission_denied', re.compile(r'permission denied')),
    ('checkpoint_complete', re.compile(r'checkpoint complete:')),
    ('temp_file', re.compile(r'temporary file:')),
    ('io_or_space_error', re.compile(r'could not write|No space left|write failed|read failed')),
    ('no_free_connection', re.compile(r'too many clients|remaining connection slots')),
]
NAMED = dict(PATTERNS)


class Entry(object):
    __slots__ = ('when', 'clock', 'pid', 'level', 'msg', 'attached', 'app')

    def __init__(self, when, clock, pid, level, msg, app=''):
        self.when = when
        self.clock = clock
        self.pid = pid
        self.level = level
        self.msg = msg
        self.attached = []
        self.app = app


def parse(path):
    entries = []
    by_pid = {}
    last = None
    with open(path, 'r', encoding='utf-8', errors='replace') as fh:
        for line in fh:
            line = line.rstrip('\r\n')
            m = HEAD.match(line)
            if m:
                frac = (m.group(7) or '0')[:3]
                when = datetime.datetime(*(int(m.group(i)) for i in range(1, 7)))
                clock = '%s:%s:%s.%s' % (m.group(4), m.group(5), m.group(6), frac)
                level, msg = m.group(10), m.group(11)
                app = m.group(9) or ''
                if level in ATTACHED_LEVELS and m.group(8) in by_pid:
                    pair = [level, msg]
                    by_pid[m.group(8)].attached.append(pair)
                    last = pair
                else:
                    e = Entry(when, clock, m.group(8), level, msg, app)
                    entries.append(e)
                    by_pid[m.group(8)] = e
                    last = e
                continue
            # continuation of the line just above, whatever pid or level it had
            text = DOCKER_PREFIX.sub('', line, count=1).strip()
            if text and last is not None:
                if isinstance(last, list):
                    last[1] += ' ' + text
                else:
                    last.msg += (' ' + text) if last.msg else text
    return entries


def count_patterns(entries):
    counts = collections.Counter()
    hits = collections.defaultdict(list)
    for e in entries:
        for name, rx in PATTERNS:
            m = rx.search(e.msg)
            if m:
                counts[name] += 1
                hits[name].append((e, m))
    return counts, hits


def statement_of(entry):
    for level, text in entry.attached:
        if level == 'STATEMENT':
            return ' '.join(text.split())
    return ''


def print_report(entries, out=sys.stdout):
    if not entries:
        print('no PostgreSQL entry found in this dump', file=out)
        return False
    out.write('window: %s -> %s  (%d entries)\n' % (entries[0].clock, entries[-1].clock, len(entries)))
    gap, at = 0.0, None
    for prev, cur in zip(entries, entries[1:]):
        d = (cur.when - prev.when).total_seconds()
        if d > gap:
            gap, at = d, '%s -> %s' % (prev.clock, cur.clock)
    out.write('largest silence: %ds  (%s)\n' % (gap, at))

    levels = collections.Counter(e.level for e in entries)
    out.write('levels: ' + '  '.join('%s=%d' % kv for kv in levels.most_common()) + '\n')

    counts, hits = count_patterns(entries)
    out.write('counters:\n')
    for name, _ in PATTERNS:
        if name in ('lock_acquired',):
            continue
        out.write('  %-22s %d\n' % (name, counts[name]))

    for name in ('auth_failed', 'no_role'):
        ctr = collections.Counter(m.group(1) for _, m in hits[name])
        if ctr:
            out.write('%s by role: %s\n' % (name, ', '.join('%s=%d' % kv for kv in ctr.most_common())))

    app_rx = re.compile(r'application_name=(\S+)')
    auth_apps = collections.Counter()
    for e, _ in hits['conn_authorized']:
        am = app_rx.search(e.msg)
        auth_apps[am.group(1) if am else '(no application_name)'] += 1
    if auth_apps:
        out.write('connection authorized by application: %s\n' % ', '.join(
            '%s=%d' % kv for kv in auth_apps.most_common(12)))

    err_apps = collections.Counter(e.app or '(no app)' for e in entries
                                   if e.level in ('ERROR', 'FATAL', 'PANIC', 'WARNING'))
    if err_apps and any(k != '(no app)' for k in err_apps):
        out.write('ERROR/FATAL/PANIC/WARNING by app prefix: %s\n' % ', '.join(
            '%s=%d' % kv for kv in err_apps.most_common(12)))

    hours = collections.OrderedDict()
    for e in entries:
        hours.setdefault(e.when.strftime('%m-%d %H'), collections.Counter())['entries'] += 1
    for name in ('statement_timeout', 'lock_wait_named', 'auth_failed', 'no_role', 'client_reset',
                 'tls_handshake_eof', 'conn_authorized'):
        for e, _ in hits[name]:
            hours[e.when.strftime('%m-%d %H')][name] += 1
    out.write('per hour UTC  entries  stmt_timeout  lock_wait  auth_fail  client_reset  tls_eof  conn_ok\n')
    for key, h in hours.items():
        out.write('  %s  %6d  %12d  %9d  %9d  %12d  %7d  %7d\n' % (
            key, h['entries'], h['statement_timeout'], h['lock_wait_named'],
            h['auth_failed'] + h['no_role'], h['client_reset'], h['tls_handshake_eof'],
            h['conn_authorized']))

    if hits['statement_timeout']:
        out.write('statement timeouts (clock | statement):\n')
        for e, _ in hits['statement_timeout']:
            text = statement_of(e) or '(no STATEMENT line)'
            out.write('  %s | %s\n' % (e.clock, text[:300]))
    if hits['lock_wait_named']:
        out.write('lock waits named by log_lock_waits:\n')
        by_xid = collections.defaultdict(list)
        for e, _ in hits['lock_wait_named']:
            detail = ' | '.join(t for lvl, t in e.attached if lvl == 'DETAIL')
            context = ' | '.join(t for lvl, t in e.attached if lvl == 'CONTEXT')
            stmt = statement_of(e)
            out.write('  %s pid=%s %s\n' % (e.clock, e.pid, e.msg.strip()))
            for label, text in (('detail', detail), ('context', context), ('stmt', stmt)):
                if text:
                    out.write('      %-7s %s\n' % (label + ':', text[:240]))
            xid = re.search(r'transaction (\d+)', e.msg)
            if xid:
                by_xid[xid.group(1)].append(e.clock)
        for e, m in hits['lock_acquired']:
            xid = re.search(r'transaction (\d+)', e.msg)
            if xid:
                by_xid[xid.group(1) + ':acquired'].append(float(m.group(1)))
        for key, waits in sorted(by_xid.items()):
            if key.endswith(':acquired'):
                out.write('  transaction %s: %d waiter(s) acquired, longest wait %.0f ms\n' % (
                    key.split(':')[0], len(waits), max(waits)))
    for name in ('killed_or_crashed', 'deadlock', 'admin_terminate'):
        clocks = [e.clock for e, _ in hits[name]]
        out.write('%-18s n=%d %s\n' % (name, len(clocks), ' '.join(clocks[:12])))

    top = collections.Counter((e.level, ' '.join(e.msg.split())[:90]) for e in entries
                              if e.level in ('FATAL', 'ERROR', 'PANIC', 'WARNING'))
    if top:
        out.write('top FATAL/ERROR/PANIC/WARNING messages:\n')
        for (level, msg), n in top.most_common(14):
            out.write('  %4d %-7s %s\n' % (n, level, msg))
    return True


FIXTURE = """\
2026-12-13T10:07:54.256364752Z 2026-12-13 10:07:54.256 UTC [43349] LOG:  process 43349 still waiting for ShareLock on transaction 5386586 after 1000.079 ms
2026-12-13T10:07:54.256385315Z 2026-12-13 10:07:54.256 UTC [43349] DETAIL:  Process holding the lock: 43348. Wait queue: 43349, 43350.
2026-12-13T10:07:54.256395822Z 2026-12-13 10:07:54.256 UTC [43349] CONTEXT:  while inserting index tuple (0,52) in relation "roosync_dashboard_locks"
2026-12-13T10:07:54.256395999Z 2026-12-13 10:07:54.256 UTC [43349] STATEMENT:  INSERT INTO roosync_dashboard_locks (lock_key, holder, acquired_at)
2026-12-13T10:07:54.256877866Z 2026-12-13 10:07:54.256 UTC [43350] LOG:  process 43350 still waiting for ShareLock on transaction 5386586 after 1000.080 ms
2026-12-13T10:07:56.431275557Z 2026-12-13 10:07:56.431 UTC [43351] LOG:  process 43351 acquired ShareLock on transaction 5386586 after 3173.522 ms
2026-12-13T10:07:56.431320622Z 2026-12-13 10:07:56.431 UTC [43353] LOG:  process 43353 acquired ShareLock on transaction 5386586 after 3159.207 ms
2026-12-13T15:00:40.538527011Z 2026-12-13 15:00:40.538 UTC [6740] ERROR:  canceling statement due to statement timeout
2026-12-13T15:00:40.538707211Z 2026-12-13 15:00:40.538 UTC [6740] STATEMENT:  SELECT * FROM roosync_dashboard_messages
2026-12-13T15:00:40.538710102Z \t       WHERE archived_at IS NOT NULL AND dashboard_key = $3::text
2026-12-13T15:00:40.538712362Z \t       ORDER BY created_at ASC, id ASC
2026-12-13T15:00:58.390558884Z 2026-12-13 15:00:58.390 UTC [9957] ERROR:  canceling statement due to statement timeout
2026-12-13T15:00:58.390592241Z 2026-12-13 15:00:58.390 UTC [9957] STATEMENT:  SELECT * FROM roosync_dashboard_messages
2026-12-13T16:00:01.000000000Z 2026-12-13 16:00:01.000 UTC [100] FATAL:  password authentication failed for user "root"
2026-12-13T16:00:02.000000000Z 2026-12-13 16:00:02.000 UTC [101] FATAL:  password authentication failed for user "postgres"
2026-12-13T16:00:03.000000000Z 2026-12-13 16:00:03.000 UTC [102] FATAL:  password authentication failed for user "root"
2026-12-13T16:05:00.000000000Z 2026-12-13 16:05:00.000 UTC [103] FATAL:  unsupported frontend protocol 255.255: server supports 3.0 to 3.2
2026-12-13T16:10:00.000000000Z 2026-12-13 16:10:00.000 UTC [104] LOG:  checkpoint complete: wrote 42 buffers (0.3%); 0 WAL file(s) added
"""

# log_line_prefix '%m [%p] app=%a ' and log_connections = on (2026-12-23).
# Connection lines: the prefix says app=[unknown] (observed on PG 18.7 in rehearsal, 2026-12-23
# 02:31Z) — the application name is not set yet; the authorized line carries it in the message.
NEW_FIXTURE = """\
2026-12-23T02:30:00.100000000Z 2026-12-23 02:30:00.100 UTC [2001] app=[unknown] LOG:  connection received: host=172.17.0.1 port=54321
2026-12-23T02:30:00.110000000Z 2026-12-23 02:30:00.110 UTC [2001] app=[unknown] LOG:  connection authenticated: user="unified_store" method=scram-sha-256 (/var/lib/postgresql/18/docker/pg_hba.conf:105)
2026-12-23T02:30:00.120000000Z 2026-12-23 02:30:00.120 UTC [2001] app=[unknown] LOG:  connection authorized: user=unified_store database=unified_store application_name=roo-state-manager:writer:myia-web1:build-abc
2026-12-23T02:30:05.000000000Z 2026-12-23 02:30:05.000 UTC [2002] app=roo-state-manager:probe:myia-web1 ERROR:  division by zero
2026-12-23T02:30:05.000100000Z 2026-12-23 02:30:05.000 UTC [2002] app=roo-state-manager:probe:myia-web1 STATEMENT:  SELECT 1/0
2026-12-23T02:30:06.000000000Z 2026-12-23 02:30:06.000 UTC [2003] app= LOG:  connection received: host=172.17.0.1 port=54322
"""


def self_test(out=sys.stdout):
    checks = []

    def check(name, got, want):
        checks.append((name, got == want, got, want))

    with tempfile.NamedTemporaryFile('w', suffix='.log', delete=False, encoding='utf-8') as fh:
        fh.write(FIXTURE)
        path = fh.name
    try:
        entries = parse(path)
    finally:
        import os
        os.unlink(path)
    counts, hits = count_patterns(entries)

    with tempfile.NamedTemporaryFile('w', suffix='.log', delete=False, encoding='utf-8') as fh:
        fh.write(NEW_FIXTURE)
        path2 = fh.name
    try:
        new_entries = parse(path2)
    finally:
        os.unlink(path2)
    new_counts, new_hits = count_patterns(new_entries)

    check('entries parsed', len(entries), 11)
    check('statement timeouts', counts['statement_timeout'], 2)
    first_statement = statement_of(hits['statement_timeout'][0][0])
    check('timeout statement keeps its continuation lines',
          'SELECT * FROM roosync_dashboard_messages WHERE archived_at IS NOT NULL AND dashboard_key = $3::text '
          'ORDER BY created_at ASC, id ASC',
          first_statement)
    check('continuation stamps are not part of the statement', 'T15:00' in first_statement, False)
    check('named lock waits', counts['lock_wait_named'], 2)
    check('acquired lines', counts['lock_acquired'], 2)
    check('longest wait ms', round(max(float(m.group(1)) for _, m in hits['lock_acquired'])), 3174)
    check('detail attached', 'holding the lock: 43348' in hits['lock_wait_named'][0][0].attached[0][1], True)
    check('auth failures', counts['auth_failed'], 3)
    check('auth by role root', [m.group(1) for _, m in hits['auth_failed']].count('root'), 2)
    check('startup packet', counts['startup_packet'], 1)
    check('checkpoints', counts['checkpoint_complete'], 1)
    check('largest silence seconds',
          int(max((b.when - a.when).total_seconds() for a, b in zip(entries, entries[1:]))), 17564)
    check('app-prefix entries parsed', len(new_entries), 5)
    check('connection received', new_counts['conn_received'], 2)
    check('connection authenticated', new_counts['conn_authenticated'], 1)
    check('connection authorized', new_counts['conn_authorized'], 1)
    err = [e for e in new_entries if e.level == 'ERROR']
    check('error keeps its app name', err[0].app if err else None, 'roo-state-manager:probe:myia-web1')
    check('error keeps its statement', statement_of(err[0]) if err else None, 'SELECT 1/0')
    check('empty app is not a name', new_entries[-1].app, '')
    auth_msg = new_hits['conn_authorized'][0][0].msg if new_hits['conn_authorized'] else ''
    check('authorized line names the application',
          'application_name=roo-state-manager:writer:myia-web1:build-abc' in auth_msg, True)
    failed = [c for c in checks if not c[1]]
    print('SELF-TEST %d/%d %s' % (len(checks) - len(failed), len(checks),
                                  'PASS' if not failed else 'FAIL'), file=out)
    for name, ok, got, want in failed:
        print('  FAIL %s: got %r want %r' % (name, got, want), file=out)
    return not failed


def main(argv):
    if hasattr(sys.stdout, 'reconfigure'):
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    if len(argv) != 2 or argv[1] in ('-h', '--help'):
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        print('usage: python -I pg_serverlog_scan.py <dump-file> | --self-test', file=sys.stderr)
        return 2
    if argv[1] == '--self-test':
        return 0 if self_test() else 1
    entries = parse(argv[1])
    return 0 if print_report(entries) else 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))