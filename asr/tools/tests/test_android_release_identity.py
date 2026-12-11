"""The Android maintenance cutoff shipped by Gradle must match its release notes."""
import re
import unittest
from datetime import date
from pathlib import Path


ANDROID = Path(__file__).resolve().parents[3] / 'asr/android'


class AndroidReleaseIdentityTest(unittest.TestCase):
    def test_maintenance_cutoff_matches_dated_changelog_entry(self):
        properties = dict(re.findall(r'^(AMPHION_RUNTIME_VERSION|AMPHION_SDK_RELEASE_DATE)=(\S+)$',
                                     (ANDROID / 'gradle.properties').read_text(), re.MULTILINE))
        version = properties['AMPHION_RUNTIME_VERSION']
        changelog = (ANDROID / 'docs/CHANGELOG.md').read_text()
        entries = re.findall(rf'^## \[{re.escape(version)}\] - (\d{{4}}-\d{{2}}-\d{{2}})$',
                             changelog, re.MULTILINE)
        self.assertEqual(len(entries), 1, f'Expected a single dated changelog entry for {version}')
        self.assertEqual(date.fromisoformat(properties['AMPHION_SDK_RELEASE_DATE']),
                         date.fromisoformat(entries[0]), 'SDK maintenance gate uses the wrong release date')
