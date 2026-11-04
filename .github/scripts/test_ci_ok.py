"""CI ok fails closed: every result but success fails it, a skip passes only on a tag, outsiders' PRs are refused."""
import json
import os
from pathlib import Path
import re
import subprocess
import unittest

HERE = Path(__file__).parent
GATE = HERE / 'ci-ok.sh'
WORKFLOW = HERE.parent / 'workflows' / 'ci.yml'
GREEN = {'TEST': 'success', 'SWEEP': 'success', 'SHELLCHECK': 'success'}


def gate(**env):
    clean = {k: v for k, v in os.environ.items() if k not in ('EVENT', 'REF_TYPE', 'AUTHOR', *GREEN)}
    return subprocess.run(['bash', str(GATE)], capture_output=True, text=True, env={**clean, **env})


class CIOkTests(unittest.TestCase):
    def assertPasses(self, **env):
        result = gate(**env)
        self.assertEqual(result.returncode, 0, result.stdout)

    def assertFails(self, **env):
        result = gate(**env)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('::error::', result.stdout)

    def test_all_green_passes_for_a_push_and_a_writers_pr(self):
        self.assertPasses(EVENT='push', REF_TYPE='branch', **GREEN)
        for author in ('xtech-agent', 'CapitalX', 'forge-xtech[bot]'):
            self.assertPasses(EVENT='pull_request', REF_TYPE='branch', AUTHOR=author, **GREEN)

    def test_failed_cancelled_skipped_or_missing_job_fails(self):
        for job in GREEN:
            for result in ('failure', 'cancelled', 'skipped', ''):
                with self.subTest(job=job, result=result):
                    self.assertFails(EVENT='push', REF_TYPE='branch', **{**GREEN, job: result})
        env = dict(GREEN)
        del env['TEST']                         # no result at all
        self.assertFails(EVENT='push', REF_TYPE='branch', **env)

    def test_skips_pass_only_on_a_tag_and_never_for_the_sweep(self):
        self.assertPasses(EVENT='push', REF_TYPE='tag', TEST='skipped', SWEEP='success', SHELLCHECK='skipped')
        self.assertFails(EVENT='push', REF_TYPE='branch', TEST='skipped', SWEEP='success', SHELLCHECK='skipped')
        self.assertFails(EVENT='push', REF_TYPE='tag', TEST='skipped', SWEEP='skipped', SHELLCHECK='skipped')
        self.assertFails(EVENT='push', REF_TYPE='tag', TEST='failure', SWEEP='success', SHELLCHECK='skipped')

    def test_pr_from_another_account_is_refused_even_when_green(self):
        for author in ('someone-else', '', 'dependabot[bot]', 'CapitalX2'):
            with self.subTest(author=author):
                self.assertFails(EVENT='pull_request', REF_TYPE='branch', AUTHOR=author, **GREEN)

    def test_workflow_conditions_use_the_same_writers(self):
        script = re.search(r'^WRITERS=\((.*)\)$', GATE.read_text(), re.M).group(1)
        writers = [w.strip('"') for w in script.split()]
        lists = re.findall(r"fromJSON\('(\[[^']*\])'\)", WORKFLOW.read_text())
        self.assertGreaterEqual(len(lists), 4)   # test, sweep, shellcheck, CI ok's guard
        for found in lists:
            self.assertEqual(json.loads(found), writers)


if __name__ == '__main__':
    unittest.main()
