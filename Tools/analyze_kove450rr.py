#!/usr/bin/env python3
"""Offline KOVE capture summary. Accepts Ethernet/IPv4/TCP in PCAPNG enhanced
packet blocks, optionally inside the observed 24-byte PCAP 2.4 DLT_USER2 header.
Only relative times, protocol measurements and allowlisted metadata are reported.
No network access. No packet, video, control JSON, device name or filename export.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import statistics
import struct

SECTION = bytes.fromhex('0a0d0d0a')
CLUSTER = bytes([192, 168, 13, 1])
PORTS = (11111, 11112, 11113)
MAX_FILE = 128 * 1024 * 1024
MAX_FLOW = 64 * 1024 * 1024
MAX_ITEMS = 200_000
MAX_BODY = 2 * 1024 * 1024
START_CODE = re.compile(b'\x00\x00(?:\x00)?\x01')
FUNCTIONS = {'funSwitch', 'mirrorControl', 'closeHeart', 'active', 'heart', 'ota',
             'time', 'curLocation', 'weather', 'activate', 'speed', 'navi', 'mirror'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def section_offset(data):
    if data.startswith(SECTION):
        return 0
    require(len(data) >= 36 and data[:4] == bytes.fromhex('d4c3b2a1')
            and struct.unpack_from('<HH', data, 4) == (2, 4)
            and struct.unpack_from('<I', data, 20)[0] == 149
            and data[24:28] == SECTION, 'unsupported capture header')
    return 24


def options(data, endian):
    pos = 0
    while pos < len(data):
        require(pos + 4 <= len(data), 'truncated PCAPNG option')
        code, length = struct.unpack_from(endian + 'HH', data, pos)
        pos += 4
        padded = (length + 3) & ~3
        require(pos + padded <= len(data), 'invalid PCAPNG option size')
        if code == 0:
            require(length == 0, 'invalid option terminator')
            return
        yield code, data[pos:pos + length]
        pos += padded


def packets(data):
    pos = section_offset(data)
    endian, interfaces = '<', []
    while pos < len(data):
        require(pos + 12 <= len(data), 'truncated PCAPNG block')
        if data[pos:pos + 4] == SECTION:
            order = data[pos + 8:pos + 12]
            require(order in (bytes.fromhex('4d3c2b1a'), bytes.fromhex('1a2b3c4d')), 'invalid PCAPNG byte order')
            endian = '<' if order[0] == 0x4d else '>'
            interfaces = []
        kind, size = struct.unpack_from(endian + 'II', data, pos)
        require(size >= 12 and size % 4 == 0 and pos + size <= len(data), 'invalid PCAPNG block size')
        require(struct.unpack_from(endian + 'I', data, pos + size - 4)[0] == size, 'PCAPNG trailer mismatch')
        body = memoryview(data)[pos + 8:pos + size - 4]
        pos += size
        if kind == 0x0a0d0d0a:
            require(len(body) >= 16 and struct.unpack_from(endian + 'H', body, 4)[0] == 1, 'unsupported PCAPNG section')
        elif kind == 1:
            require(len(body) >= 8 and len(interfaces) < 256, 'invalid PCAPNG interface')
            link, _, snap = struct.unpack_from(endian + 'HHI', body)
            resolution, shift = 1e-6, 0
            for code, value in options(body[8:], endian):
                if code == 9:
                    require(len(value) == 1, 'invalid timestamp resolution')
                    n = value[0]
                    resolution = 2.0 ** -(n & 127) if n & 128 else 10.0 ** -n
                if code == 14:
                    require(len(value) == 8, 'invalid timestamp offset')
                    shift = struct.unpack(endian + 'q', value)[0]
            interfaces.append((link, snap, resolution, shift))
        elif kind == 6:
            require(len(body) >= 20, 'truncated enhanced packet block')
            idx, hi, lo, cap, original = struct.unpack_from(endian + 'IIIII', body)
            require(idx < len(interfaces), 'unknown capture interface')
            link, snap, resolution, shift = interfaces[idx]
            require(link == 1, 'only Ethernet enhanced packets are supported')
            require(cap == original and (snap == 0 or cap <= snap) and 20 + ((cap + 3) & ~3) <= len(body),
                    'truncated captured packet')
            yield ((hi << 32) | lo) * resolution + shift, bytes(body[20:20 + cap])
        elif kind in (2, 3):
            raise ValueError('non-enhanced PCAPNG packet blocks are unsupported')


def target_segment(packet):
    if len(packet) < 14 or packet[12:14] != b'\x08\x00':
        return None
    ip = packet[14:]
    require(len(ip) >= 20 and ip[0] >> 4 == 4, 'truncated IPv4 header')
    incoming = ip[12:16] == CLUSTER
    if ip[9] != 6 or not (incoming or ip[16:20] == CLUSTER):
        return None
    ihl, total = (ip[0] & 15) * 4, struct.unpack_from('>H', ip, 2)[0]
    require(20 <= ihl <= total <= len(ip), 'invalid IPv4 size')
    require(struct.unpack_from('>H', ip, 6)[0] & 0x3fff == 0, 'IPv4 fragmentation is unsupported')
    tcp = ip[ihl:total]
    require(len(tcp) >= 20 and 20 <= (tcp[12] >> 4) * 4 <= len(tcp), 'invalid TCP header')
    sport, dport, seq = struct.unpack_from('>HHI', tcp)
    peer, peer_port, port = (ip[16:20], dport, sport) if incoming else (ip[12:16], sport, dport)
    if port not in PORTS:
        return None
    return (peer, peer_port, port), 'rx' if incoming else 'tx', seq, tcp[13], tcp[(tcp[12] >> 4) * 4:]


def assemble(segments, first_seq=None, fin_seq=None):
    """Unwrap within the bounded flow window; validate both observed ends and overlaps."""
    if not segments:
        require(first_seq is None or fin_seq is None or first_seq == fin_seq, 'missing TCP payload')
        return b'', []
    anchor = segments[0][0] if first_seq is None else first_seq
    def relative(seq):
        return ((seq - anchor + 2**31) % 2**32) - 2**31
    ordered = sorted(((relative(seq), block, ts) for seq, block, ts in segments), key=lambda s: s[0])
    start = ordered[0][0] if first_seq is None else 0
    out, spans = bytearray(), []
    for number, block, ts in ordered:
        offset = number - start
        require(0 <= offset <= len(out), 'gap or ambiguous TCP sequence')
        overlap = min(len(out) - offset, len(block))
        require(out[offset:offset + overlap] == block[:overlap], 'conflicting TCP retransmission')
        if overlap < len(block):
            require(offset + len(block) <= MAX_FLOW, 'TCP stream exceeds supported size')
            spans.append((len(out), ts))
            out.extend(block[overlap:])
    if fin_seq is not None:
        require(relative(fin_seq) - start == len(out), 'TCP gap before FIN')
    return bytes(out), spans


def json_summary(body, version_reply):
    try:
        obj = json.loads(body)
    except (ValueError, UnicodeError, RecursionError):
        return {'json': 'invalid'}
    if not isinstance(obj, dict):
        return {'json': 'non-object'}
    fun = obj.get('fun')
    result = {'fun': fun if isinstance(fun, str) and fun in FUNCTIONS else 'other'}
    if version_reply:
        ver = obj.get('version') if fun == 'ota' else None
        if isinstance(ver, str) and re.fullmatch(r'[0-9]{1,3}\.[0-9]{1,3}(?:\.[0-9]{1,3})?', ver):
            result['version'] = ver
    return result


def events(raw, spans, port, direction):
    pos = span = count = 0
    while pos < len(raw):
        count += 1
        require(count <= MAX_ITEMS and spans, 'too many stream records')
        while span + 1 < len(spans) and spans[span + 1][0] <= pos:
            span += 1
        record = {'time': spans[span][1]}
        if raw.startswith(b'OK', pos):
            size = 13
            require(pos + size <= len(raw), 'truncated OK')
            record.update(kind='OK', values=struct.unpack_from('<HHHHBH', raw, pos + 2))
        elif raw[pos:pos + 3] in (b'\xaa\xbb\xcc', b'\xaf\xbb\xcc'):
            require(pos + 12 <= len(raw), 'truncated Erya header')
            function, a, b, length = struct.unpack_from('<BHHI', raw, pos + 3)
            size = 12 + length
            require(length <= MAX_BODY and pos + size <= len(raw), 'invalid Erya payload size')
            body = raw[pos + 12:pos + size]
            record.update(kind=f'0x{function:02x}', length=length)
            if function == 0 and port == 11111 and direction == 'tx':
                require(length >= 8, 'truncated video envelope')
                types = []
                last_header = None
                for mark in START_CODE.finditer(body, 4):
                    require(len(types) < 256 and mark.end() < length, 'invalid NAL count or length')
                    require(mark.start() == 4 if last_header is None else mark.start() > last_header, 'invalid Annex-B start')
                    header = body[mark.end()]
                    require(header & 128 == 0 and 0 < header & 31 < 24, 'invalid NAL header')
                    types.append(header & 31)
                    last_header = mark.end()
                require(types, 'missing Annex-B start')
                record.update(stamp=struct.unpack_from('<I', body)[0], nals=types, zero=(a == b == 0))
            elif function in (4, 6) and port == 11111 and len(body) == 4:
                record['geometry'] = struct.unpack('<HH', body)
            elif function == 15 and len(body) <= 65536:
                record.update(json_summary(body, False))
        elif raw[pos:pos + 2] in (b'EY', b'EH'):
            require(pos + 10 <= len(raw), 'truncated control header')
            length, extra = struct.unpack_from('>II', raw, pos + 2)
            size = 10 + length + extra
            require(length <= 65536 and extra <= MAX_BODY and pos + size <= len(raw), 'invalid control size')
            record.update(kind=raw[pos:pos + 2].decode(), **json_summary(raw[pos + 10:pos + 10 + length],
                                                                         port == 11112 and direction == 'rx'))
        else:
            yield {**record, 'kind': 'unrecognized-tail', 'bytes': len(raw) - pos}
            return
        yield record
        pos += size


def describe(segments, start, port, direction, syn, fin):
    raw, spans = assemble(segments, syn, fin)
    counts, nals, functions = Counter(), Counter(), Counter()
    poses, times, periods = [], [], []
    ok, geometry, versions = [], Counter(), set()
    all_zero = one_nal = True
    video_bytes = 0
    pending_sets, set_groups = {}, []
    for e in events(raw, spans, port, direction):
        kind = e['kind']
        counts[kind] += 1
        if kind == 'OK':
            # Bound detail for repeating handshakes; the full count is kept above.
            if len(ok) < 16:
                ok.append({'at': round(e['time'] - start, 6), 'fields': e['values']})
        if 'fun' in e:
            functions[e['fun']] += 1
        if 'version' in e:
            versions.add(e['version'])
        if 'geometry' in e:
            w, h = e['geometry']
            geometry[f'{kind} {w}x{h}'] += 1
        if kind == '0x06':
            periods.append(e['time'])
        if 'nals' in e:
            nals.update(e['nals'])
            all_zero &= e['zero']
            one_nal &= len(e['nals']) == 1
            video_bytes += e['length'] - 4
            for nal in e['nals']:
                if nal in (7, 8):
                    pending_sets[nal] = e['stamp']
                if nal in (1, 5):
                    if pending_sets and len(set_groups) < 16:
                        set_groups.append({'next_slice_type': nal, 'delta_ms_by_parameter_type': {
                            k: (e['stamp'] - t) % 2**32 for k, t in pending_sets.items()}})
                    pending_sets.clear()
                    if not poses or poses[-1] != e['stamp']:
                        poses.append(e['stamp'])
                        times.append(e['time'])
    result = {'bytes': len(raw), 'retransmitted_bytes': sum(len(s[1]) for s in segments) - len(raw),
              'records': dict(counts)}
    if ok:
        result['ok'] = ok
    if functions:
        result['control_functions'] = dict(functions)
    if versions:
        result['versions'] = sorted(versions)
    if geometry:
        result['geometry'] = dict(geometry)
    if len(periods) > 1:
        result['period_median_s'] = round(statistics.median(b-a for a,b in zip(periods, periods[1:])), 3)
    if nals:
        result['video'] = dict(nal_types=dict(nals), one_nal_per_record=one_nal, header_4_7_zero=all_zero,
                               picture_timestamp_groups=len(poses), parameter_groups_first_16=set_groups)
        if len(times) > 1 and times[-1] > times[0]:
            duration = times[-1] - times[0]
            deltas = [(b-a) % 2**32 for a,b in zip(poses, poses[1:])]
            result['video'].update(timestamp_groups_per_second=round((len(times)-1)/duration, 2), mean_payload_bps=round(video_bytes*8/duration),
                                   median_stamp_step_ms=statistics.median(deltas), max_stamp_step_ms=max(deltas))
    return result


def analyze(data):
    require(len(data) <= MAX_FILE, 'capture exceeds 128 MiB')
    flows, latest, count, start = [], {}, 0, None
    for ts, packet in packets(data):
        count += 1
        require(count <= MAX_ITEMS, 'too many capture packets')
        part = target_segment(packet)
        if part is None:
            continue
        key, direction, seq, flags, payload = part
        start = ts if start is None else min(start, ts)
        flow = latest.get(key)
        new_syn = direction == 'tx' and flags & 2 and not flags & 16
        data_seq = (seq + (1 if flags & 2 else 0)) % 2**32
        if flow is None or (new_syn and flow['syn'].get('tx') != data_seq):
            require(len(flows) < 1024, 'too many TCP flows')
            flow = {'port': key[2], 'times': [], 'syn': {}, 'fin': {}, 'tx': [], 'rx': [], 'start': ts}
            latest[key] = flow
            flows.append(flow)
        if flags & 2:
            flow['syn'][direction] = data_seq
        if flags & 1:
            flow['fin'][direction] = (data_seq + len(payload)) % 2**32
        if flags & 7:
            flow['times'].append((ts, direction, flags & 7))
        if payload:
            flow[direction].append((data_seq, payload, ts))
    details = []
    for i, flow in enumerate(flows):
        row = dict(flow=i, port=flow['port'], start=round(flow['start']-start, 6),
                   tcp_events=[(round(t-start, 6), d, f) for t,d,f in flow['times']])
        for d in ('tx', 'rx'):
            row[d] = describe(flow[d], start, flow['port'], d, flow['syn'].get(d), flow['fin'].get(d))
        details.append(row)
    return {'pcapng_offset': section_offset(data), 'packets': count, 'flows': details}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('captures', nargs='+', type=Path)
    parser.add_argument('--out', type=Path, default=Path('analysis/kove450rr'))
    args = parser.parse_args()
    summaries = []
    for i, path in enumerate(args.captures, 1):
        try:
            with path.expanduser().open('rb') as source:
                summaries.append(analyze(source.read(MAX_FILE + 1)))
        except (ValueError, OSError) as error:
            reason = error.strerror if isinstance(error, OSError) else str(error)
            parser.exit(1, f'capture {i}: {reason}\n')
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / 'summary.json').write_text(json.dumps(summaries, indent=2) + '\n')
    print(f'Analyzed {len(summaries)} capture(s); wrote summary.json')


if __name__ == '__main__':
    main()
