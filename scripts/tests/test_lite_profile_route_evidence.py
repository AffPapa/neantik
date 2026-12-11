import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('route', ROOT / 'scripts/runtime-network/analyze-lite-profile-route.py')
route = importlib.util.module_from_spec(spec)
spec.loader.exec_module(route)


class ProfileRouteEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.receipt = json.loads((ROOT / 'docs/evidence/lite-integrated-profile-route-20261211.json').read_text())
        self.raw = self.receipt['detachedProfile']

    def refuse(self):
        with self.assertRaises(route.EvidenceError):
            route.assess(self.receipt, self.raw)

    def test_observations_are_not_release_qualification(self):
        self.assertFalse(route.assess(self.receipt, self.raw)['releaseQualified'])

    def test_unexpected_direct_packet(self):
        self.raw['rtc']['browserRequests'] += 1
        self.refuse()

    def test_counter_reset(self):
        self.raw['origin']['unattributedConnections'] = 0
        self.refuse()

    def test_missing_positive_control(self):
        self.raw['mdnsDirectControl']['dns'] = 0
        self.refuse()

    def test_wrong_type(self):
        self.raw['brokerDNSQueries'] = True
        self.refuse()

    def test_missing_shutdown(self):
        self.raw['proxyActuallyStoppedAfterPageLoad'] = False
        self.refuse()

    def test_unbound_raw_input(self):
        self.raw = dict(self.raw, authenticated=0)
        self.refuse()

    def test_misreported_delta(self):
        self.receipt['postOutageDirectObservations']['syntheticMDNSQuestions'] = 1
        self.refuse()
