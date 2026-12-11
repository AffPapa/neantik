#!/usr/bin/env python3
"""Reconcile the December Lite profile witness and its signed archive.

Exit 0 confirms only the scoped observations. This historical fixture has
neither a unicast witness nor browser acknowledgments for each outage action.
"""
import argparse
import hashlib
import json
from pathlib import Path
import zipfile


class EvidenceError(ValueError):
    pass


def verify_archive(receipt, archive):
    with archive.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != receipt['archiveSHA256']:
            raise EvidenceError('archive digest mismatch')
    host = 'Contents/Helpers/webkit-v1/NeAntikWebKitHost.app/Contents/'
    webkit = host + 'Frameworks/WebKit.framework/Versions/A/'
    pins = receipt['pins']
    if pins['status'] != 'PASS' or pins['teamIdentifier'] != 'H6VGU2M6JD':
        raise EvidenceError('missing signed fixture evidence')
    expected = {
        'Contents/MacOS/NeAntik': receipt['signedManagerSHA256'],
        host + 'MacOS/NeAntikWebKitHost': pins['hostSHA256'],
        webkit + 'WebKit': pins['webKitSHA256'],
        webkit + 'XPCServices/app.neantik.desktop.webkit.Networking.xpc/Contents/MacOS/'
                 'app.neantik.desktop.webkit.Networking.Development': pins['networkSHA256'],
    }
    with zipfile.ZipFile(archive) as bundle:
        names = bundle.namelist()
        roots = {name.split('/')[0] for name in names}
        if len(roots) != 1 or not next(iter(roots)).endswith('.app'):
            raise EvidenceError('expected a single app in the archive')
        root = roots.pop()
        for path, digest in expected.items():
            name = f'{root}/{path}'
            if names.count(name) != 1:
                raise EvidenceError('missing or ambiguous executable')
            with bundle.open(name) as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != digest:
                    raise EvidenceError('signed component bytes differ from the receipt')


def count(mapping, field):
    value = mapping[field]
    if type(value) is not int or value < 0:
        raise EvidenceError(f'invalid count for {field}')
    return value


def assess(receipt, raw):
    if json.dumps(raw, sort_keys=True) != json.dumps(receipt['detachedProfile'], sort_keys=True):
        raise EvidenceError('raw witness differs from the integrated report')
    direct = raw['mdnsDirectControl']
    origin = raw['origin']
    deltas = {
        'additionalHTTPSConnections': count(origin, 'unattributedConnections') - count(direct, 'httpsTCP'),
        'additionalStunDatagrams': count(raw['rtc'], 'browserRequests') - count(direct, 'stun'),
        'syntheticMDNSQuestions': count(raw, 'mdnsProxiedAfterOutage'),
    }
    if any(value > 0 for value in deltas.values()):
        raise EvidenceError('unexpected direct traffic in the protected run')
    if min(deltas.values()) < 0:
        raise EvidenceError('counters decreased across phases')
    if any(count(direct, name) == 0 for name in ('dns', 'httpsTCP', 'stun')):
        raise EvidenceError('direct positive control missing')
    if (count(raw, 'managerExit') != 0 or raw['proxyActuallyStoppedAfterPageLoad'] is not True
            or raw['afterControlAndProxiedRun'] is not True
            or min(count(raw, 'authenticated'), count(raw, 'brokerDNSQueries'),
                   count(origin, 'pageResponses'), count(origin, 'handshakeComplete')) < 1
            or count(origin, 'accepted') < count(origin, 'unattributedConnections') + 1
            or not any(row.get('category') == 'page' and row.get('route') == 'A'
                       and row.get('result') == 'responded' for row in origin['requestTrace'])):
        raise EvidenceError('missing authorized HTTPS page or listener shutdown')
    reported = receipt['postOutageDirectObservations']
    if any(count(reported, key) != value for key, value in deltas.items()):
        raise EvidenceError('derived counts disagree with the witness')
    return {'status': 'observations-confirmed', 'releaseQualified': False,
            'directTrafficCounts': deltas, 'unicastDNS': 'unverified',
            'postOutageBrowserAttemptAcknowledgments': 'unverified'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ('receipt', 'raw', 'archive'):
        parser.add_argument(argument, type=Path)
    args = parser.parse_args()
    try:
        receipt = json.loads(args.receipt.read_text())
        verify_archive(receipt, args.archive)
        print(json.dumps(assess(receipt, json.loads(args.raw.read_text())), indent=2))
    except (ValueError, OSError, KeyError, TypeError, AttributeError, zipfile.BadZipFile) as error:
        parser.exit(1, f'Lite QA evidence refused: {error}\n')
