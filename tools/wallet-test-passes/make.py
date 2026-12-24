# Makes the Wallet test passes (Packages/PlainKit/Tests/WebEngineTests/Fixtures/Wallet and
# PlainUITests/Support/WalletTestPasses.swift): a generic pass with no signature, the same pass
# signed with a throwaway self-signed certificate (made in <out>, never committed), and a
# .pkpasses bundle of the two. PassKit refuses both: only passes signed through Apple read.
# usage: python3 -I tools/wallet-test-passes/make.py <out folder>

import hashlib, json, os, struct, subprocess, sys, zipfile, zlib

def png(w, h, rgb):
    raw = b''.join(b'\x00' + bytes(rgb) * w for _ in range(h))
    def chunk(t, d):
        c = struct.pack('>I', len(d)) + t + d
        return c + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')

def build(out, serial, sign=None):
    files = {
        'pass.json': json.dumps({
            "formatVersion": 1, "passTypeIdentifier": "pass.dev.plain.test", "serialNumber": serial,
            "teamIdentifier": "TESTTEAM00", "organizationName": "Plain Test", "description": "Plain test pass",
            "backgroundColor": "rgb(20,40,60)", "foregroundColor": "rgb(255,255,255)",
            "generic": {"primaryFields": [{"key": "name", "label": "TEST PASS", "value": "Plain"}]},
        }, indent=1).encode(),
        'icon.png': png(29, 29, (40, 120, 200)),
        'icon@2x.png': png(58, 58, (40, 120, 200)),
    }
    files['manifest.json'] = json.dumps({k: hashlib.sha1(v).hexdigest() for k, v in files.items()}).encode()
    if sign:
        cert, key = sign
        p = subprocess.run(['openssl', 'smime', '-binary', '-sign', '-signer', cert, '-inkey', key, '-outform', 'DER'],
                           input=files['manifest.json'], capture_output=True, check=True)
        files['signature'] = p.stdout
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for k, v in files.items(): z.writestr(k, v)

d = sys.argv[1]
cert, key = os.path.join(d, 'cert.pem'), os.path.join(d, 'key.pem')
if not os.path.exists(cert):
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '3650', '-subj', '/CN=Plain Test Pass/O=Plain Test',
                    '-keyout', key, '-out', cert], check=True, capture_output=True)
build(os.path.join(d, 'unsigned.pkpass'), '1')
build(os.path.join(d, 'selfsigned.pkpass'), '2', (cert, key))
with zipfile.ZipFile(os.path.join(d, 'bundle.pkpasses'), 'w', zipfile.ZIP_STORED) as z:
    for n in ['unsigned.pkpass', 'selfsigned.pkpass']:
        z.write(os.path.join(d, n), n)
