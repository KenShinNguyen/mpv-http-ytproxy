"""Run comparable mpv samples without including the video URL in reports."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time

PROBE = Path(__file__).resolve().parent / 'tests/measure-hls.lua'
MODES = {
    'dash-direct': ('direct', ['http-ytproxy=no']),
    'dash-fixed': ('fixed', ['http-ytproxy-adaptive-chunks=no']),
    'dash-adaptive': ('adaptive', ['http-ytproxy-adaptive-chunks=yes']),
    'hls-direct': ('direct', ['http-ytproxy-hls-prefetch=0']),
    'hls-prefetch': ('prefetch', ['http-ytproxy-hls-prefetch=4']),
}


def command(args, mode):
    cmd = [args.mpv, '--no-resume-playback', '--no-save-position-on-quit', '--no-keep-open',
           '--no-idle', '--terminal=yes', '--no-msg-color', '--msg-level=all=error,measure_hls=info',
           f'--script={PROBE}', f'--script-opts-append=measure-seconds={args.seconds}',
           f'--script-opts-append=measure-seek_at={args.seek_at}']
    if args.self_test:
        return cmd + ['--no-config', '--vo=null', '--ao=null', 'av://lavfi:testsrc']
    if args.profile:
        cmd.append('--profile=' + args.profile)
    fmt = ('bv[protocol=https][height=1080]+ba[protocol=https][language^=en]'
           if mode.startswith('dash') else 'b[protocol^=m3u8][height=1080][language^=en]')
    cmd.append('--ytdl-format=' + fmt)
    for opt in MODES[mode][1]:
        cmd.append('--script-opts-append=' + opt)
    return cmd + ['--', args.url]


def run(args, mode):
    row = {'mode': mode, 'status': 'no-sample'}
    peak = 0
    with subprocess.Popen(command(args, mode), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        deadline = time.monotonic() + args.seconds + 60
        try:
            while True:
                try:
                    output = proc.communicate(timeout=1)[0]
                    break
                except subprocess.TimeoutExpired:
                    if time.monotonic() >= deadline:
                        row['status'] = 'timeout'
                        return row
                    if os.name == 'posix':
                        try:
                            rss = subprocess.check_output(['ps', '-o', 'rss=', '-p', str(proc.pid)],
                                                          stderr=subprocess.DEVNULL, timeout=2)
                            peak = max(peak, int(rss))
                        except (OSError, ValueError, subprocess.SubprocessError):
                            pass
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
    for line in output.splitlines():
        if b'YTPROXY_SAMPLE ' not in line:
            continue
        data = json.loads(line.split(b'YTPROXY_SAMPLE ', 1)[1])
        row.update({k: round(v, 3) if isinstance(v, float) else v for k, v in data.items()})
        if os.name == 'nt':
            row.pop('cpu_s', None)  # Windows clock() can measure wall time.
        if peak:
            row['sampled_rss_mib'] = round(peak / 1024, 1)
        row['status'] = 'ok'
        if not args.self_test and (row['route'] != MODES[mode][0] or
                row['transport'] != mode.split('-')[0] or row['height'] != 1080 or row['loads'] != 1):
            row['status'] = 'route-or-format-changed'
        if args.seek_at and 'seek_s' not in row:
            row['status'] = 'seek-incomplete'
        break
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('url', nargs='?')
    parser.add_argument('--mpv', default='mpv')
    parser.add_argument('--profile')
    parser.add_argument('--seconds', type=int, default=30)
    parser.add_argument('--seek-at', type=int, default=0, help='seek forward 10s at this second')
    parser.add_argument('--modes', nargs='+', choices=list(MODES), default=list(MODES))
    parser.add_argument('--output', type=Path, help='new JSON Lines report file')
    parser.add_argument('--self-test', action='store_true', help='offline test with generated frames')
    args = parser.parse_args()
    if not args.self_test and not args.url:
        parser.error('provide a YouTube URL or --self-test')
    if args.seconds < 1 or not 0 <= args.seek_at < args.seconds:
        parser.error('use a positive duration and a seek time below the duration')
    failed = False
    report = args.output.open('x', encoding='utf-8') if args.output else None
    try:
        for mode in (['self-test'] if args.self_test else args.modes):
            print('Running', mode, file=sys.stderr, flush=True)
            row = run(args, mode)
            failed |= row['status'] != 'ok'
            line = json.dumps(row, sort_keys=True)
            print(line, flush=True)
            if report:
                print(line, file=report, flush=True)
    finally:
        if report:
            report.close()
    return int(failed)


if __name__ == '__main__':
    sys.exit(main())
