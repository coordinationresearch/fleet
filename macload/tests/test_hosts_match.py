import os, sys, unittest
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import hostload

MACS = {
    "Laptop": {"hostnames": ["Nova", "MacBook-Pro"]},
    "Atlas": {"hostnames": ["Atlas", "Laptop-MacBook-Pro"]},
    "Server": {"hostnames": ["Ember", "Server-MacBook-Pro"]},
    "Third": {},
}


class MatchMac(unittest.TestCase):
    def test_hostnames(self):
        self.assertEqual(hostload.match_mac(["Nova"], MACS), "Laptop")
        self.assertEqual(hostload.match_mac(["MacBook-Pro"], MACS), "Laptop")
        self.assertEqual(hostload.match_mac(["Laptop-MacBook-Pro"], MACS), "Atlas")
        self.assertEqual(hostload.match_mac(["Atlas"], MACS), "Atlas")

    def test_key_without_hostnames(self):
        self.assertEqual(hostload.match_mac(["Third-MacBook-Pro"], MACS), "Third")

    def test_a_worker_by_old_and_new_names(self):
        self.assertEqual(hostload.match_mac(["Ember"], MACS), "Server")
        self.assertEqual(hostload.match_mac(["Server-MacBook-Pro"], MACS), "Server")

    def test_fallback_name_and_none(self):
        self.assertEqual(hostload.match_mac(["Other", "Atlas"], MACS), "Atlas")
        self.assertIsNone(hostload.match_mac(["Studio"], MACS))

    def test_live_file(self):
        for key, facts in hostload.MACS.items():
            for name in facts.get("hostnames") or [key]:  # one Mac's name can start with another's
                self.assertEqual(hostload.match_mac([name]), key)


if __name__ == "__main__":
    unittest.main()
