#!/usr/bin/env python3
"""Synthetic inputs only. The captures used for vehicle evidence stay private."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

import analyze_kove450rr as a


def block(kind, body, order='<'):
    size = len(body) + 12
    return struct.pack(order + 'II', kind, size) + body + struct.pack(order + 'I', size)


def capture(records, order='<', wrapped=False):
    data = block(0x0a0d0d0a, struct.pack(order + 'IHHq', 0x1a2b3c4d, 1, 0, -1), order)
    data += block(1, struct.pack(order + 'HHI', 1, 0, 65535), order)
    for tick, record in enumerate(records):
        body = struct.pack(order + 'IIIII', 0, 0, tick, len(record), len(record))
        data += block(6, body + record + bytes((-len(record)) % 4), order)
    if wrapped:
        data = struct.pack('<IHHIIII', 0xa1b2c3d4, 2, 4, 0, 0, 65535, 149) + data
    return data


def packet(seq, payload, flags=16, port=11111, rx=False):
    tcp = bytearray(20)
    struct.pack_into('>HHI', tcp, 0, *( (port, 40000) if rx else (40000, port) ), seq)
    tcp[12:14] = bytes([80, flags])
    ip = bytearray(20); ip[0] = 0x45; ip[9] = 6
    struct.pack_into('>H', ip, 2, 40 + len(payload))
    peer = bytes([10, 1, 1, 18])
    ip[12:20] = a.CLUSTER + peer if rx else peer + a.CLUSTER
    return bytes(12) + b'\x08\x00' + ip + tcp + payload


class CaptureTests(unittest.TestCase):
    def test_wrapped_and_native_both_byte_orders(self):
        for order in ['<', '>']:
            for wrapped in [False, True]:
                result = a.analyze(capture([packet(1, b'')], order, wrapped))
                self.assertEqual(result['packets'], 1)
                self.assertEqual(result['pcapng_offset'], 24 if wrapped else 0)

    def test_checked_headers_and_trailers(self):
        good = capture([packet(1, b'')], wrapped=True)
        for offset in (4, 20, 32, 36, len(good)-4):
            bad = bytearray(good); bad[offset] ^= 1
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                a.analyze(bytes(bad))
        for bad in [good[:-1], good[:30], good[:25], b'']:
            with self.assertRaises(ValueError):
                a.analyze(bad)
        # Interface ID, cap length, TCP data offset and IPv4 IHL.
        for at in (0, 12):
            raw = bytearray(capture([packet(1, b'hello')]))
            raw[28 + 20 + 8 + at] = 255
            with self.assertRaises(ValueError):
                a.analyze(bytes(raw))
        for off in (14, 46):
            raw = bytearray(packet(1, b'')); raw[off] = 0
            with self.assertRaises(ValueError):
                a.target_segment(raw)

    def test_reordering_wrap_and_overlap(self):
        raw, _ = a.assemble([(1, b'de', 1), (0xfffffffe, b'abcd', 2), (2, b'e', 3)], 0xfffffffe, 3)
        self.assertEqual(raw, b'abcde')
        self.assertEqual(a.assemble([(4, b'cd', 1), (2, b'ab', 2)])[0], b'abcd')
        for segments, start, fin in [([(1,b'a',1),(3,b'c',2)], None, None),
                                     ([(1,b'ab',1),(2,b'c',2)], None, None),
                                     ([(3,b'a',1)], 2, None), ([(2,b'a',1)], 2, 4)]:
            with self.assertRaises(ValueError):
                a.assemble(segments, start, fin)

    def test_port_reuse_and_tcp_segmentation(self):
        body = b'\xaa\xbb\xcc\x06' + bytes(4) + struct.pack('<IHH', 4, 640, 352)
        records = []
        for seq in (10, 1000):
            records += [packet(seq, b'', 2), packet(seq+6, body[5:]), packet(seq+1, body[:5]),
                        packet(seq+1, body), packet(seq+1+len(body), b'', 17)]
        flows = a.analyze(capture(records))['flows']
        self.assertEqual(len(flows), 2)
        for flow in flows:
            self.assertEqual(flow['tx']['geometry'], {'0x06 640x352': 1})
            self.assertEqual(flow['tx']['retransmitted_bytes'], len(body))

    def test_protocol_sizes_and_redaction(self):
        for bad in [b'OK\0', b'EY' + bytes(3), b'EY' + b'\xff'*8, b'\xaa\xbb\xcc\0' + bytes(4) + b'\xff'*4]:
            with self.assertRaises(ValueError):
                list(a.events(bad, [(0, 1)], 11111, 'tx'))
        secret = 'PRIVATE-MARKER'
        obj = json.dumps({'fun':'ota','version':'8.17',secret:secret,'imei':secret}).encode()
        data = capture([packet(1,b'EY'+struct.pack('>II',len(obj),0)+obj,port=11112,rx=True)])
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp)/f'{secret}.pcap'
            out = Path(tmp)/'out'
            src.write_bytes(data)
            result = subprocess.run([sys.executable, '-O', a.__file__, '--out', str(out), str(src)],
                                    capture_output=True, check=True)
            self.assertEqual([p.name for p in out.iterdir()], ['summary.json'])
            report = (out/'summary.json').read_bytes()
            self.assertNotIn(secret.encode(), report + result.stdout + result.stderr)
            self.assertEqual(json.loads(report)[0]['flows'][0]['rx']['versions'], ['8.17'])
            self.assertNotIn('version', a.json_summary(obj, False))
            src.write_bytes(data[:-1])
            failed = subprocess.run([sys.executable, '-O', a.__file__, '--out', str(out), str(src)], capture_output=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertNotIn(secret.encode(), failed.stderr)

    def test_video_metadata(self):
        nal = bytes.fromhex('65 55')
        def frame(stamp):
            body = struct.pack('<I', stamp) + bytes.fromhex('00000001') + nal
            return bytes.fromhex('aabbcc00') + bytes(4) + struct.pack('<I',len(body)) + body
        first, second = frame(0xfffffff0), frame(17)
        result = a.describe([(0,first,1.0),(len(first),second,1.033)],1,11111,'tx',None,None)
        self.assertEqual(result['video']['median_stamp_step_ms'],33)
        self.assertTrue(result['video']['one_nal_per_record'])
        self.assertEqual(result['video']['nal_types'],{5:2})


if __name__ == '__main__':
    unittest.main()
