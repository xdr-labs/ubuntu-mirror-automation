#!/usr/bin/env python3
"""Regression tests for Phase 2 Ubuntu dependency closure and transaction safety."""
from __future__ import print_function, unicode_literals

import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from collections import OrderedDict

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
LIB = os.path.join(ROOT, 'scripts', 'lib')
sys.path.insert(0, LIB)

import phase2_ubuntu_prerequisites as p2p  # noqa: E402
import xenial_bionic_upgrade_analysis as xba  # noqa: E402


def write_packages_index(ubuntu_root, suite, component, stanzas, arch='amd64'):
    path = os.path.join(
        ubuntu_root, 'dists', suite, component, 'binary-%s' % arch, 'Packages',
    )
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as fh:
        for stanza in stanzas:
            for key, val in stanza.items():
                if key.startswith('_'):
                    continue
                fh.write('%s: %s\n' % (key, val))
            fh.write('\n')
    return path


def stanza(name, depends='', pre_depends='', version='1', component='universe',
           suite='noble', filename=None, sha256=None, size=None, architecture='all'):
    rec = OrderedDict([
        ('Package', name),
        ('Version', version),
        ('Architecture', architecture),
        ('Filename', filename or ('pool/%s/%s/%s_%s_%s.deb' % (
            component, name[:1], name, version, architecture,
        ))),
        ('Depends', depends),
        ('Pre-Depends', pre_depends),
    ])
    if sha256:
        rec['SHA256'] = sha256
    if size is not None:
        rec['Size'] = str(size)
    return rec


def write_tiny_deb(path, package, version='1', depends='', architecture='all'):
    work = tempfile.mkdtemp(prefix='tiny-deb-')
    debian = os.path.join(work, 'DEBIAN')
    os.makedirs(debian)
    os.makedirs(os.path.join(work, 'usr', 'share', 'doc', package))
    with open(os.path.join(work, 'usr', 'share', 'doc', package, 'README'), 'w') as fh:
        fh.write('fixture\n')
    control = [
        'Package: %s' % package,
        'Version: %s' % version,
        'Architecture: %s' % architecture,
        'Maintainer: fixture@example.com',
        'Description: fixture %s' % package,
    ]
    if depends:
        control.append('Depends: %s' % depends)
    with open(os.path.join(debian, 'control'), 'w') as fh:
        fh.write('\n'.join(control) + '\n')
    os.makedirs(os.path.dirname(path), exist_ok=True)
    subprocess.check_call(
        ['dpkg-deb', '-Zgzip', '--build', work, path],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    shutil.rmtree(work, ignore_errors=True)
    return path


def indexed_deb(ubuntu_root, package, version='1', depends='', component='universe',
                architecture='all'):
    rec = stanza(
        package, depends=depends, version=version, component=component,
        architecture=architecture,
    )
    path = os.path.join(ubuntu_root, rec['Filename'])
    write_tiny_deb(
        path, package, version=version, depends=depends, architecture=architecture,
    )
    rec['SHA256'] = p2p.sha256_file(path)
    rec['Size'] = str(os.path.getsize(path))
    return rec


def build_args(**kwargs):
    base = dict(
        suites=None,
        components=None,
        allow_missing_candidate=False,
        ensure_selective=False,
        extra_deb=[],
        skip_acquire=True,
        skip_authoritative_fetch=True,
        archive_base='http://127.0.0.1:1/ubuntu',
        security_base='http://127.0.0.1:1/ubuntu',
        authoritative_root=None,
        authoritative_cache=None,
        target_version='6.5.0',
    )
    base.update(kwargs)
    return type('Args', (), base)()


class FollowDependencyClosureReuseTests(unittest.TestCase):
    def test_default_first_alternative_unchanged(self):
        packages = OrderedDict([
            ('initramfs-tools', OrderedDict([
                ('Package', 'initramfs-tools'),
                ('Depends', 'busybox-initramfs | busybox, klibc-utils'),
            ])),
        ])
        closure = xba.follow_dependency_closure(
            packages, ['initramfs-tools'], fields=('Depends',),
        )
        self.assertIn('busybox-initramfs', closure['missing_from_index'])
        self.assertNotIn('busybox', closure['visited'])

    def test_prefer_available_selects_present_alternative(self):
        packages = OrderedDict([
            ('python3-flask', OrderedDict([
                ('Package', 'python3-flask'),
                ('Depends', 'python3-click | python3-click-default-group'),
            ])),
            ('python3-click-default-group', OrderedDict([
                ('Package', 'python3-click-default-group'),
            ])),
        ])
        closure = xba.follow_dependency_closure(
            packages, ['python3-flask'], fields=('Depends',),
            prefer_available=True,
        )
        self.assertIn('python3-click-default-group', closure['visited'])
        self.assertNotIn('python3-click', closure['missing_from_index'])


class Phase2ClosureIncidentTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-prereq-')
        self.ubuntu = os.path.join(self.tmp, 'ubuntu')
        self.acps = os.path.join(self.tmp, 'acps')
        os.makedirs(self.acps)
        # Noble index contains the full universe/main closure, including
        # packages that the incident ACPS py3-apt bundle omitted.
        stanzas = [
            stanza('python3-flask', 'python3-click (>= 8.1.3), python3-werkzeug',
                   component='universe'),
            stanza('python3-werkzeug', 'libjs-jquery', component='universe'),
            stanza('python3-click', 'python3-colorama', component='universe',
                   version='8.1.3'),
            stanza('python3-colorama', component='universe'),
            stanza('libjs-jquery', component='main'),
            stanza('python3-gevent',
                   'python3-zope.event, python3-zope.interface, libev4t64',
                   component='universe'),
            stanza('python3-zope.event', 'python3-zope.interface',
                   component='universe'),
            stanza('python3-zope.interface', component='universe'),
            stanza('libev4t64', component='universe'),
            stanza('python3-pyinotify', 'python3-pyasyncore',
                   component='universe'),
            stanza('python3-pyasyncore', component='universe'),
            stanza('python3-openssl', component='main'),
        ]
        write_packages_index(self.ubuntu, 'noble', 'universe',
                             [s for s in stanzas if 'universe' in s['Filename']])
        write_packages_index(self.ubuntu, 'noble', 'main',
                             [s for s in stanzas if '/main/' in s['Filename']])
        for s in stanzas:
            deb = os.path.join(self.ubuntu, s['Filename'])
            os.makedirs(os.path.dirname(deb), exist_ok=True)
            with open(deb, 'wb') as fh:
                fh.write(b'deb-fixture\n')

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_acps_bundle(self, packages):
        """ACPS py3-apt tarball with .deb + .control sidecars (no real debs)."""
        inner = os.path.join(self.tmp, 'py3-inner')
        os.makedirs(inner)
        for name, depends in packages:
            deb = os.path.join(inner, '%s_1_all.deb' % name)
            with open(deb, 'wb') as fh:
                fh.write(b'acps\n')
            with open(deb + '.control', 'w') as fh:
                fh.write('Package: %s\nVersion: 1\nArchitecture: all\nDepends: %s\n' % (
                    name, depends,
                ))
        tarball = os.path.join(self.tmp, 'py3-apt-packages.tar.gz')
        with tarfile.open(tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)
        return tarball

    def test_resolver_discovers_click_and_transitive_deps(self):
        # Incident fixture: ACPS ships flask+werkzeug but omits click.
        tarball = self._write_acps_bundle([
            ('python3-flask', 'python3-click (>= 8.1.3), python3-werkzeug'),
            ('python3-werkzeug', 'libjs-jquery'),
        ])
        roots = p2p.inspect_acps_py3_apt_packages(tarball)
        root_names = [r['package'] for r in roots]
        self.assertEqual(sorted(root_names), ['python3-flask', 'python3-werkzeug'])
        packages, _ = p2p.load_noble_packages(self.ubuntu)
        extra = p2p.roots_as_index(roots)
        closure = p2p.resolve_phase2_dependency_closure(root_names, packages, extra)
        visited = set(closure['visited'])
        # Must be discovered by recursion, not a static allow-list in the
        # resolver. The ACPS bundle itself did not contain these names.
        self.assertIn('python3-click', visited)
        self.assertIn('python3-colorama', visited)
        self.assertIn('libjs-jquery', visited)
        self.assertNotIn('python3-click', root_names)
        edges = closure.get('edges_sample') or []
        self.assertTrue(any(
            e.get('from') == 'python3-flask' and e.get('to') == 'python3-click'
            for e in edges
        ), msg='flask -> click edge missing: %r' % edges)
        unsat = p2p.unsatisfied_from_acps(closure, root_names)
        self.assertIn('python3-click', unsat['unsatisfied'])
        self.assertIn('python3-colorama', unsat['unsatisfied'])

    def test_gevent_and_pyinotify_branches(self):
        tarball = self._write_acps_bundle([
            ('python3-gevent',
             'python3-zope.event, python3-zope.interface, libev4t64'),
            ('python3-pyinotify', 'python3-pyasyncore'),
        ])
        roots = p2p.inspect_acps_py3_apt_packages(tarball)
        root_names = [r['package'] for r in roots]
        packages, _ = p2p.load_noble_packages(self.ubuntu)
        closure = p2p.resolve_phase2_dependency_closure(
            root_names, packages, p2p.roots_as_index(roots),
        )
        visited = set(closure['visited'])
        for name in (
            'python3-zope.event', 'python3-zope.interface', 'libev4t64',
            'python3-pyasyncore',
        ):
            self.assertIn(name, visited)
        unsat = p2p.unsatisfied_from_acps(closure, root_names)
        for name in (
            'python3-zope.event', 'python3-zope.interface', 'libev4t64',
            'python3-pyasyncore',
        ):
            self.assertIn(name, unsat['unsatisfied'])

    def test_missing_candidate_is_reported(self):
        tarball = self._write_acps_bundle([
            ('python3-flask', 'python3-missing-dep'),
        ])
        roots = p2p.inspect_acps_py3_apt_packages(tarball)
        packages, _ = p2p.load_noble_packages(self.ubuntu)
        closure = p2p.resolve_phase2_dependency_closure(
            [r['package'] for r in roots], packages, p2p.roots_as_index(roots),
        )
        self.assertIn('python3-missing-dep', closure['missing_from_index'])

    def test_aella_package_roots_discover_openssl(self):
        # Incident: aella-da-cli / aella-da-services / aella-uvp-2404
        # Depends: python3-openssl, which is not in the ACPS py3-apt bundle.
        tarball = self._write_acps_bundle([
            ('python3-flask', 'python3-click (>= 8.1.3), python3-werkzeug'),
            ('python3-werkzeug', 'libjs-jquery'),
        ])
        extra_dir = os.path.join(self.tmp, 'extra-debs')
        os.makedirs(extra_dir)
        extras = []
        for name in ('aella-da-cli', 'aella-da-services', 'aella-uvp-2404'):
            deb = os.path.join(extra_dir, '%s_6.5.0_amd64.deb' % name)
            with open(deb, 'wb') as fh:
                fh.write(b'aella\n')
            with open(deb + '.control', 'w') as fh:
                fh.write(
                    'Package: %s\nVersion: 6.5.0\nArchitecture: amd64\n'
                    'Depends: python3-openssl\n' % name
                )
            extras.append(deb)
        roots = p2p.collect_phase2_roots(tarball, extra_debs=extras)
        root_names = [r['package'] for r in roots]
        for name in ('aella-da-cli', 'aella-da-services', 'aella-uvp-2404'):
            self.assertIn(name, root_names)
        packages, _ = p2p.load_noble_packages(self.ubuntu)
        closure = p2p.resolve_phase2_dependency_closure(
            root_names, packages, p2p.roots_as_index(roots),
        )
        visited = set(closure['visited'])
        self.assertIn('python3-openssl', visited)
        edges = closure.get('edges_sample') or []
        self.assertTrue(any(
            e.get('from') == 'aella-uvp-2404' and e.get('to') == 'python3-openssl'
            for e in edges
        ), msg='uvp -> openssl edge missing: %r' % edges)
        unsat = p2p.unsatisfied_from_acps(closure, root_names)
        self.assertIn('python3-openssl', unsat['unsatisfied'])
        self.assertNotIn('aella-uvp-2404', unsat['unsatisfied'])

    def test_build_artifact_excludes_acps_roots(self):
        tarball = self._write_acps_bundle([
            ('python3-flask', 'python3-click (>= 8.1.3), python3-werkzeug'),
            ('python3-werkzeug', 'libjs-jquery'),
        ])
        self.ubuntu = os.path.join(self.tmp, 'ubuntu-real')
        recs = [
            indexed_deb(self.ubuntu, 'python3-click', version='8.1.3',
                        depends='python3-colorama', component='universe'),
            indexed_deb(self.ubuntu, 'python3-colorama', component='universe'),
            indexed_deb(self.ubuntu, 'libjs-jquery', component='main'),
            indexed_deb(self.ubuntu, 'python3-flask', version='1',
                        depends='python3-click (>= 8.1.3), python3-werkzeug',
                        component='universe'),
            indexed_deb(self.ubuntu, 'python3-werkzeug', version='1',
                        depends='libjs-jquery', component='universe'),
        ]
        write_packages_index(
            self.ubuntu, 'noble', 'universe',
            [s for s in recs if 'universe' in s['Filename']],
        )
        write_packages_index(
            self.ubuntu, 'noble', 'main',
            [s for s in recs if '/main/' in s['Filename']],
        )
        dest = os.path.join(self.tmp, 'extras')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
        ))
        self.assertEqual(rc, 0)
        art = os.path.join(dest, p2p.ARTIFACT_NAME)
        self.assertTrue(os.path.isfile(art))
        self.assertTrue(os.path.isfile(art + '.sha256'))
        state = os.path.join(dest, p2p.STATE_NAME)
        self.assertTrue(os.path.isfile(state))
        text = open(state).read()
        self.assertIn('PHASE2_PREREQ_REQUIRED=YES', text)
        self.assertIn('PHASE2_PREREQ_BUILD=PASS', text)
        self.assertIn('PHASE2_PREREQ_PUBLICATION=PASS', text)
        with tarfile.open(art, 'r:gz') as tf:
            names = tf.getnames()
        self.assertTrue(any(n.endswith('python3-click_8.1.3_all.deb') for n in names))
        self.assertFalse(any('python3-flask_' in n for n in names))
        self.assertIn(p2p.INSTALL_ORDER_NAME, names)
        with open(os.path.join(dest, p2p.MANIFEST_NAME)) as fh:
            manifest = json.loads(fh.read())
        order = manifest.get('install_order') or []
        self.assertIn('python3-colorama', order)
        self.assertIn('python3-click', order)
        self.assertLess(order.index('python3-colorama'), order.index('python3-click'))

        # Rebuilding identical semantic inputs must preserve byte identity.
        first_artifact_sha = p2p.sha256_file(art)
        first_identity_sha = p2p.sha256_file(
            os.path.join(dest, p2p.IDENTITY_NAME)
        )
        time.sleep(1.1)
        rc2 = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
        ))
        self.assertEqual(rc2, 0)
        self.assertEqual(p2p.sha256_file(art), first_artifact_sha)
        self.assertEqual(
            p2p.sha256_file(os.path.join(dest, p2p.IDENTITY_NAME)),
            first_identity_sha,
        )

        # Host-local absolute paths must not enter the release identity.
        alt_ubuntu = os.path.join(self.tmp, 'ubuntu-relocated')
        shutil.copytree(self.ubuntu, alt_ubuntu)
        alt_dest = os.path.join(self.tmp, 'extras-relocated')
        rc3 = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=alt_ubuntu,
            dest=alt_dest,
        ))
        self.assertEqual(rc3, 0)
        self.assertEqual(
            p2p.sha256_file(os.path.join(alt_dest, p2p.ARTIFACT_NAME)),
            first_artifact_sha,
        )
        self.assertEqual(
            p2p.sha256_file(os.path.join(alt_dest, p2p.IDENTITY_NAME)),
            first_identity_sha,
        )
        with open(os.path.join(alt_dest, p2p.MANIFEST_NAME)) as fh:
            published_manifest = json.load(fh)
        for rec in published_manifest.get('packages') or []:
            self.assertNotIn('deb_path', rec)
            self.assertNotIn('local_verify', rec)
            self.assertNotIn('url', rec)


class SslCompanionBuildTests(unittest.TestCase):
    """Existing libssl-dev must not be stranded by a selected SSL runtime."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-ssl-companion.')
        self.ubuntu = os.path.join(self.tmp, 'ubuntu')
        self.acps = os.path.join(self.tmp, 'py3-apt-packages')
        os.makedirs(self.acps)
        deb = os.path.join(self.acps, 'python3-ssl-fixture_1_all.deb')
        write_tiny_deb(deb, 'python3-ssl-fixture', depends='libssl3t64 (>= 3.0.13)')
        self.dest = os.path.join(self.tmp, 'extras')

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def index(self, companion=True, wrong_version=False, bad_dependency=False):
        ssl_version = '3.0.13-0ubuntu3.15'
        rows = [indexed_deb(
            self.ubuntu, 'libssl3t64', version=ssl_version,
            component='main', architecture='amd64')]
        if companion:
            rows.append(indexed_deb(
                self.ubuntu, 'libssl-dev',
                version='3.0.13-0ubuntu3.6' if wrong_version else ssl_version,
                depends=('libssl3t64 (= 3.0.13-0ubuntu3.6)' if bad_dependency
                         else 'libssl3t64 (= ' + ssl_version + ')'),
                component='main', architecture='amd64'))
        write_packages_index(self.ubuntu, 'noble-updates', 'main', rows)

    def test_matching_companion_is_shipped_and_ordered(self):
        self.index()
        rc = p2p.run_build(build_args(source=self.acps, ubuntu_root=self.ubuntu,
                                      dest=self.dest))
        self.assertEqual(rc, 0)
        with open(os.path.join(self.dest, p2p.MANIFEST_NAME)) as stream:
            manifest = json.load(stream)
        self.assertEqual([r['package'] for r in manifest['packages']],
                         ['libssl-dev', 'libssl3t64'])
        order = manifest['install_order']
        self.assertLess(order.index('libssl3t64'), order.index('libssl-dev'))
        with tarfile.open(os.path.join(self.dest, p2p.ARTIFACT_NAME)) as bundle:
            self.assertTrue(any('libssl-dev_3.0.13-0ubuntu3.15_amd64.deb' in n
                                for n in bundle.getnames()))

    def test_missing_or_wrong_companion_fails_closed(self):
        for opts in ({'companion': False}, {'wrong_version': True},
                     {'bad_dependency': True}):
            with self.subTest(opts=opts):
                self.index(**opts)
                rc = p2p.run_build(build_args(source=self.acps, ubuntu_root=self.ubuntu,
                                              dest=self.dest))
                self.assertNotEqual(rc, 0)
                self.assertFalse(os.path.exists(os.path.join(
                    self.dest, p2p.ARTIFACT_NAME)))

    def test_authoritative_companion_is_reused_after_root_resolution(self):
        # Regression for PR #126 review: resolution uses a cloned candidate
        # map. The companion lookup later receives the original selective
        # map after the authoritative cache has already been fetched once.
        version = '3.0.13-0ubuntu3.16'  # deliberately outside the .15 snapshot pin
        local = indexed_deb(
            self.ubuntu, 'libssl3t64', version='3.0.13-0ubuntu3.6',
            component='main', architecture='amd64')
        write_packages_index(self.ubuntu, 'noble-updates', 'main', [local])
        authority = os.path.join(self.tmp, 'authoritative')
        runtime = indexed_deb(
            authority, 'libssl3t64', version=version,
            component='main', architecture='amd64')
        companion = indexed_deb(
            authority, 'libssl-dev', version=version,
            depends='libssl3t64 (= ' + version + ')',
            component='main', architecture='amd64')
        write_packages_index(authority, 'noble-updates', 'main',
                             [runtime, companion])
        for rec in (runtime, companion):
            source = os.path.join(authority, rec['Filename'])
            target = os.path.join(self.ubuntu, rec['Filename'])
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(source, target)
        root_deb = os.path.join(self.acps, 'python3-ssl-fixture_1_all.deb')
        os.unlink(root_deb)
        write_tiny_deb(
            root_deb, 'python3-ssl-fixture',
            depends='libssl3t64 (>= ' + version + ')')
        rc = p2p.run_build(build_args(
            source=self.acps, ubuntu_root=self.ubuntu, dest=self.dest,
            authoritative_root=authority, skip_authoritative_fetch=True))
        self.assertEqual(rc, 0, 'authoritative SSL companion not reused')
        with open(os.path.join(self.dest, p2p.MANIFEST_NAME)) as stream:
            manifest = json.load(stream)
        rows = {r['package']: r for r in manifest['packages']}
        self.assertEqual(rows['libssl3t64']['version'], version)
        self.assertEqual(rows['libssl-dev']['version'], version)
        order = manifest['install_order']
        self.assertLess(order.index('libssl3t64'),
                        order.index('libssl-dev'))

    def test_signed_snapshot_fallback_is_pinned_and_narrow(self):
        source = p2p.snapshot_ssl_development_companion('3.0.13-0ubuntu3.15')
        self.assertEqual(source['SHA256'], p2p.SSL_DEV_SNAPSHOT_SHA256)
        self.assertEqual(source['Depends'],
                         'libssl3t64 (= 3.0.13-0ubuntu3.15)')
        self.assertEqual(source['Size'], '2408494')
        self.assertIsNone(p2p.snapshot_ssl_development_companion('3.0.13-0ubuntu3.16'))

    def test_snapshot_fallback_cannot_publish_without_verified_deb(self):
        self.index(companion=False)
        rc = p2p.run_build(build_args(source=self.acps, ubuntu_root=self.ubuntu,
                                      dest=self.dest, skip_acquire=True))
        self.assertNotEqual(rc, 0)
        self.assertFalse(os.path.isfile(os.path.join(self.dest, p2p.ARTIFACT_NAME)))

    def test_pinned_acquisition_uses_exact_r2_url(self):
        pin = p2p.snapshot_ssl_development_companion('3.0.13-0ubuntu3.15')
        self.assertIsNotNone(pin)
        row = p2p.package_record('libssl-dev', pin)
        row['candidate'] = 'noble-updates/main'
        row['deb_path'] = ''
        collected = {'packages': [row], 'missing_deb': ['libssl-dev']}
        captured = []
        original = p2p.sm.acquire_file

        def recording_acquire(**kwargs):
            captured.append(kwargs)
            raise RuntimeError('no network in regression fixture')

        p2p.sm.acquire_file = recording_acquire
        try:
            result = p2p.acquire_missing_debs(
                collected, self.ubuntu, archive_base='http://untrusted.invalid/ubuntu')
        finally:
            p2p.sm.acquire_file = original
        self.assertIn('libssl-dev', result['failed'])
        self.assertEqual(len(captured), 1)
        self.assertEqual(captured[0]['allow_download_url'],
                         "https://downloads.xdr.ooo/dp-os-upgrade/prerequisites/noble/"
                         "libssl-dev_3.0.13-0ubuntu3.15_amd64.deb")
        self.assertEqual(captured[0]['expected_sha256'],
                         p2p.SSL_DEV_SNAPSHOT_SHA256)
        self.assertEqual(captured[0]['expected_size'], 2408494)

    def test_pinned_route_does_not_apply_to_other_versions_or_digests(self):
        for field, value in (('version', '3.0.13-0ubuntu3.16'),
                             ('sha256', 'a' * 64),
                             ('filename', 'pool/main/o/openssl/other.deb')):
            with self.subTest(field=field):
                row = p2p.package_record('libssl-dev',
                    p2p.snapshot_ssl_development_companion(p2p.SSL_DEV_SNAPSHOT_VERSION))
                row[field] = value
                collected = {'packages': [row], 'missing_deb': ['libssl-dev']}
                captured = []
                original = p2p.sm.acquire_file
                def recording_acquire(**kwargs):
                    captured.append(kwargs)
                    raise RuntimeError('fixture')
                p2p.sm.acquire_file = recording_acquire
                try:
                    p2p.acquire_missing_debs(collected, self.ubuntu,
                                            archive_base='http://archive.example/ubuntu')
                finally:
                    p2p.sm.acquire_file = original
                self.assertEqual(len(captured), 1)
                self.assertEqual(captured[0]['allow_download_url'],
                                 'http://archive.example/ubuntu/' + row['filename'])

    def test_download_failure_reports_structured_http_status(self):
        row = p2p.package_record('libssl-dev',
            p2p.snapshot_ssl_development_companion(p2p.SSL_DEV_SNAPSHOT_VERSION))
        collected = {'packages': [row], 'missing_deb': ['libssl-dev']}
        original = p2p.sm.acquire_file
        def failing_acquire(**kwargs):
            raise p2p.sm.SelectiveDownloadError(
                p2p.sm.ERROR_HTTP, 'HTTP 502',
                {'http_status': 502, 'exception_type': 'HTTPError',
                 'download_attempts': 5, 'exception_message': 'HTTP Error 502'})
        p2p.sm.acquire_file = failing_acquire
        log = io.StringIO()
        try:
            with contextlib.redirect_stderr(log):
                result = p2p.acquire_missing_debs(collected, self.ubuntu)
        finally:
            p2p.sm.acquire_file = original
        self.assertEqual(result['failed'], ['libssl-dev'])
        self.assertEqual(collected['missing_deb'], ['libssl-dev'])
        self.assertIn('http_status=502', log.getvalue())
        self.assertIn('error_code=SELECTIVE_DOWNLOAD_HTTP_ERROR', log.getvalue())
        self.assertIn('exception_type=HTTPError', log.getvalue())
        self.assertIn('download_attempts=5', log.getvalue())

    def test_r2_redirect_cannot_leave_https_distribution_host(self):
        url = 'https://downloads.xdr.ooo/dp-os-upgrade/prerequisites/noble/file.deb'
        for target in ('http://downloads.xdr.ooo/file.deb',
                       'https://archive.ubuntu.com/file.deb',
                       'https://untrusted.example/file.deb',
                       'https://downloads.xdr.ooo:8443/file.deb'):
            with self.subTest(target=target):
                handler = p2p.sm._CaptureRedirects()
                with self.assertRaises(p2p.sm.HTTPError):
                    handler.redirect_request(p2p.sm.Request(url), None, 302,
                                             'Found', {}, target)
        handler = p2p.sm._CaptureRedirects()
        redirected = handler.redirect_request(p2p.sm.Request(url), None, 302,
                                              'Found', {}, 'https://downloads.xdr.ooo/file.deb')
        self.assertEqual(redirected.full_url, 'https://downloads.xdr.ooo/file.deb')

    def test_r2_wrong_bytes_are_never_published(self):
        row = p2p.package_record('libssl-dev',
            p2p.snapshot_ssl_development_companion(p2p.SSL_DEV_SNAPSHOT_VERSION))
        collected = {'packages': [row], 'missing_deb': ['libssl-dev']}
        original = p2p.sm.download_url_to_path
        def corrupt_download(url, tmp_path, entry_context=None):
            with open(tmp_path, 'wb') as stream:
                stream.write(b'x' * int(row['size']))
            return {'http_status': 200, 'download_attempts': 1}
        p2p.sm.download_url_to_path = corrupt_download
        log = io.StringIO()
        try:
            with contextlib.redirect_stderr(log):
                result = p2p.acquire_missing_debs(collected, self.ubuntu)
        finally:
            p2p.sm.download_url_to_path = original
        self.assertEqual(result['failed'], ['libssl-dev'])
        self.assertEqual(collected['missing_deb'], ['libssl-dev'])
        target = os.path.join(self.ubuntu, row['filename'])
        self.assertFalse(os.path.exists(target))
        self.assertFalse(os.path.exists(target + '.download'))
        self.assertIn('exception_type=ChecksumError', log.getvalue())

    def test_no_ssl_runtime_does_not_add_companion(self):
        write_packages_index(self.ubuntu, 'noble-updates', 'main', [
            indexed_deb(self.ubuntu, 'unused', version='1', component='main'),
        ])
        # No libssl3t64 dependency in the root.
        deb = os.path.join(self.acps, 'python3-ssl-fixture_1_all.deb')
        os.remove(deb)
        write_tiny_deb(deb, 'python3-ssl-fixture')
        rc = p2p.run_build(build_args(source=self.acps, ubuntu_root=self.ubuntu,
                                      dest=self.dest))
        self.assertEqual(rc, 0)
        with open(os.path.join(self.dest, p2p.MANIFEST_NAME)) as stream:
            self.assertNotIn('libssl-dev', [r['package']
                                           for r in json.load(stream)['packages']])


class TransactionSafetyTests(unittest.TestCase):
    def test_rejects_protected_removals(self):
        sim = (
            "Inst python3-click [8.1.3]\n"
            "Remv python3-gevent [24.2.1]\n"
            "Remv python3-kazoo [2.9.0]\n"
            "Purg python3-pyinotify [0.9.6]\n"
        )
        result = p2p.transaction_is_safe(sim)
        self.assertFalse(result['safe'])
        self.assertIn('python3-gevent', result['blocked_removals'])
        self.assertIn('python3-kazoo', result['blocked_removals'])
        self.assertIn('python3-pyinotify', result['blocked_removals'])

    def test_rejects_protected_aella_packages(self):
        sim = "Remv aella-da-services [6.5.0]\nRemv aella-uvp-2404 [6.5.0]\n"
        result = p2p.transaction_is_safe(sim)
        self.assertFalse(result['safe'])
        self.assertIn('aella-da-services', result['blocked_removals'])

    def test_accepts_install_only(self):
        sim = "Inst python3-click [8.1.3]\nInst python3-colorama [0.4.6]\n"
        result = p2p.transaction_is_safe(sim)
        self.assertTrue(result['safe'])
        self.assertEqual(result['blocked_removals'], [])


class InstallPlanTests(unittest.TestCase):
    def test_deps_before_dependents(self):
        packages = OrderedDict([
            ('a', OrderedDict([('Package', 'a'), ('Depends', 'b')])),
            ('b', OrderedDict([('Package', 'b'), ('Depends', 'c')])),
            ('c', OrderedDict([('Package', 'c'), ('Depends', '')])),
        ])
        plan = p2p.build_install_plan(['a', 'b', 'c'], packages)
        order = plan['install_order']
        self.assertLess(order.index('c'), order.index('b'))
        self.assertLess(order.index('b'), order.index('a'))

    def test_shared_dependency_once(self):
        packages = OrderedDict([
            ('a', OrderedDict([('Package', 'a'), ('Depends', 'c')])),
            ('b', OrderedDict([('Package', 'b'), ('Depends', 'c')])),
            ('c', OrderedDict([('Package', 'c'), ('Depends', '')])),
        ])
        plan = p2p.build_install_plan(['a', 'b', 'c'], packages)
        self.assertEqual(plan['install_order'].count('c'), 1)
        self.assertEqual(plan['install_order'][0], 'c')

    def test_cycle_is_one_group(self):
        packages = OrderedDict([
            ('a', OrderedDict([('Package', 'a'), ('Depends', 'b')])),
            ('b', OrderedDict([('Package', 'b'), ('Depends', 'a')])),
            ('c', OrderedDict([('Package', 'c'), ('Depends', '')])),
        ])
        plan = p2p.build_install_plan(['a', 'b', 'c'], packages)
        groups = plan['install_groups']
        self.assertTrue(any(sorted(g) == ['a', 'b'] for g in groups))
        self.assertGreaterEqual(plan['cycle_group_count'], 1)
        self.assertEqual(plan['install_order'].count('a'), 1)
        self.assertEqual(plan['install_order'].count('b'), 1)

    def test_deterministic_across_runs(self):
        packages = OrderedDict([
            ('zpkg', OrderedDict([('Package', 'zpkg'), ('Depends', 'apkg')])),
            ('apkg', OrderedDict([('Package', 'apkg'), ('Depends', '')])),
            ('mpkg', OrderedDict([('Package', 'mpkg'), ('Depends', 'apkg')])),
        ])
        a = p2p.build_install_plan(['zpkg', 'mpkg', 'apkg'], packages)
        b = p2p.build_install_plan(['mpkg', 'apkg', 'zpkg'], packages)
        self.assertEqual(a['install_order'], b['install_order'])
        self.assertEqual(a['install_groups'], b['install_groups'])


class MissingDebFailClosedTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-missing-deb-')
        self.ubuntu = os.path.join(self.tmp, 'ubuntu')
        self.acps = os.path.join(self.tmp, 'acps')
        os.makedirs(self.acps)
        rec = indexed_deb(self.ubuntu, 'python3-click', depends='python3-colorama',
                          component='universe')
        rec2 = indexed_deb(self.ubuntu, 'python3-colorama', component='universe')
        rec3 = stanza('python3-flask', 'python3-click', component='universe')
        rec3['SHA256'] = 'a' * 64
        rec3['Size'] = '12'
        write_packages_index(self.ubuntu, 'noble', 'universe', [rec, rec2, rec3])
        # Candidate exists for click; remove the .deb so acquire/skip fails closed.
        os.unlink(os.path.join(self.ubuntu, rec['Filename']))
        inner = os.path.join(self.tmp, 'py3-inner')
        os.makedirs(inner)
        deb = os.path.join(inner, 'python3-flask_1_all.deb')
        with open(deb, 'wb') as fh:
            fh.write(b'acps\n')
        with open(deb + '.control', 'w') as fh:
            fh.write('Package: python3-flask\nVersion: 1\nArchitecture: all\nDepends: python3-click\n')
        self.tarball = os.path.join(self.tmp, 'py3-apt-packages.tar.gz')
        with tarfile.open(self.tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_missing_deb_does_not_omit_silently(self):
        dest = os.path.join(self.tmp, 'extras')
        rc = p2p.run_build(build_args(
            source=self.tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
        ))
        self.assertNotEqual(rc, 0)
        state = os.path.join(dest, p2p.STATE_NAME)
        self.assertTrue(os.path.isfile(state))
        text = open(state).read()
        self.assertIn('PHASE2_PREREQ_BUILD=FAIL', text)
        self.assertIn('PHASE2_PREREQ_MISSING_DEB_PACKAGES=python3-click', text)
        art = os.path.join(dest, p2p.ARTIFACT_NAME)
        self.assertFalse(os.path.isfile(art))

    def test_zero_extra_is_not_required(self):
        inner = os.path.join(self.tmp, 'complete-inner')
        os.makedirs(inner)
        for name in ('python3-flask', 'python3-click', 'python3-colorama'):
            deb = os.path.join(inner, '%s_1_all.deb' % name)
            with open(deb, 'wb') as fh:
                fh.write(b'acps\n')
            depends = {
                'python3-flask': 'python3-click',
                'python3-click': 'python3-colorama',
                'python3-colorama': '',
            }[name]
            with open(deb + '.control', 'w') as fh:
                fh.write(
                    'Package: %s\nVersion: 1\nArchitecture: all\nDepends: %s\n' % (
                        name, depends,
                    )
                )
        tarball = os.path.join(self.tmp, 'complete.tar.gz')
        with tarfile.open(tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)
        dest = os.path.join(self.tmp, 'zero-extras')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
        ))
        self.assertEqual(rc, 0)
        text = open(os.path.join(dest, p2p.STATE_NAME)).read()
        self.assertIn('PHASE2_PREREQ_REQUIRED=NO', text)
        self.assertIn('PHASE2_PREREQ_PACKAGE_COUNT=0', text)
        self.assertIn('PHASE2_PREREQ_BUILD=PASS', text)


class PackageAcquisitionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-acquire-')
        self.ubuntu = os.path.join(self.tmp, 'ubuntu')
        self.http_root = os.path.join(self.tmp, 'http')
        os.makedirs(self.http_root)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _tiny_deb(self, path, package, version='1', depends=''):
        work = tempfile.mkdtemp(prefix='tiny-deb-')
        debian = os.path.join(work, 'DEBIAN')
        os.makedirs(debian)
        os.makedirs(os.path.join(work, 'usr', 'share', 'doc', package))
        with open(os.path.join(work, 'usr', 'share', 'doc', package, 'README'), 'w') as fh:
            fh.write('fixture\n')
        control = [
            'Package: %s' % package,
            'Version: %s' % version,
            'Architecture: all',
            'Maintainer: fixture@example.com',
            'Description: fixture %s' % package,
        ]
        if depends:
            control.append('Depends: %s' % depends)
        with open(os.path.join(debian, 'control'), 'w') as fh:
            fh.write('\n'.join(control) + '\n')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        subprocess.check_call(
            ['dpkg-deb', '-Zgzip', '--build', work, path],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        shutil.rmtree(work, ignore_errors=True)

    def _start_http(self):
        import http.server
        import socketserver
        import threading

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                kwargs['directory'] = Handler.directory
                http.server.SimpleHTTPRequestHandler.__init__(self, *args, **kwargs)

            def log_message(self, *args):
                return

        Handler.directory = self.http_root

        class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        server = Server(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.daemon = True
        thread.start()
        self.server = server
        host, port = server.server_address
        return 'http://%s:%s' % (host, port)

    def test_acquire_exact_package_and_reject_corrupt_checksum(self):
        pkg_rel = 'pool/universe/p/python3-needme/python3-needme_1_all.deb'
        http_deb = os.path.join(self.http_root, 'ubuntu', pkg_rel)
        self._tiny_deb(http_deb, 'python3-needme')
        digest = p2p.sha256_file(http_deb)
        size = os.path.getsize(http_deb)
        rec = OrderedDict([
            ('Package', 'python3-needme'),
            ('Version', '1'),
            ('Architecture', 'all'),
            ('Filename', pkg_rel),
            ('SHA256', digest),
            ('Size', str(size)),
            ('Depends', ''),
        ])
        write_packages_index(self.ubuntu, 'noble', 'universe', [rec])
        inner = os.path.join(self.tmp, 'py3-inner')
        os.makedirs(inner)
        root_deb = os.path.join(inner, 'python3-root_1_all.deb')
        with open(root_deb, 'wb') as fh:
            fh.write(b'acps\n')
        with open(root_deb + '.control', 'w') as fh:
            fh.write('Package: python3-root\nVersion: 1\nArchitecture: all\nDepends: python3-needme\n')
        tarball = os.path.join(self.tmp, 'py3-apt-packages.tar.gz')
        with tarfile.open(tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)

        base = self._start_http() + '/ubuntu'
        dest = os.path.join(self.tmp, 'extras-ok')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
            skip_acquire=False,
            skip_authoritative_fetch=True,
            archive_base=base,
            security_base=base,
        ))
        self.assertEqual(rc, 0, msg=open(os.path.join(dest, p2p.STATE_NAME)).read()
                         if os.path.isfile(os.path.join(dest, p2p.STATE_NAME)) else 'no state')
        local = os.path.join(self.ubuntu, pkg_rel)
        self.assertTrue(os.path.isfile(local))
        self.assertEqual(p2p.sha256_file(local), digest)
        art = os.path.join(dest, p2p.ARTIFACT_NAME)
        self.assertTrue(os.path.isfile(art))
        with tarfile.open(art, 'r:gz') as tf:
            self.assertTrue(any(n.endswith('python3-needme_1_all.deb') for n in tf.getnames()))

        # Corrupt checksum must fail closed and must not publish an artifact.
        rec_bad = OrderedDict(rec)
        rec_bad['SHA256'] = '0' * 64
        write_packages_index(self.ubuntu, 'noble', 'universe', [rec_bad])
        os.unlink(local)
        dest_bad = os.path.join(self.tmp, 'extras-bad')
        rc_bad = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest_bad,
            skip_acquire=False,
            skip_authoritative_fetch=True,
            archive_base=base,
            security_base=base,
        ))
        self.assertNotEqual(rc_bad, 0)
        self.assertFalse(os.path.isfile(os.path.join(dest_bad, p2p.ARTIFACT_NAME)))
        self.server.shutdown()
        self.server.server_close()


class AuthoritativeMissingCandidateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-auth-')
        self.ubuntu = os.path.join(self.tmp, 'selective')
        self.auth = os.path.join(self.tmp, 'authoritative')
        os.makedirs(self.ubuntu)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _acps(self, depends='python3-click (>= 8.1.3)'):
        inner = os.path.join(self.tmp, 'py3-inner')
        os.makedirs(inner)
        deb = os.path.join(inner, 'python3-flask_1_all.deb')
        with open(deb, 'wb') as fh:
            fh.write(b'acps\n')
        with open(deb + '.control', 'w') as fh:
            fh.write(
                'Package: python3-flask\nVersion: 1\nArchitecture: all\nDepends: %s\n' % depends
            )
        tarball = os.path.join(self.tmp, 'py3-apt-packages.tar.gz')
        with tarfile.open(tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)
        return tarball

    def test_authoritative_discovers_missing_and_recursive_deps(self):
        tarball = self._acps('python3-click (>= 8.1.3)')
        flask = stanza('python3-flask', 'python3-click (>= 8.1.3)', component='universe')
        flask['SHA256'] = 'a' * 64
        flask['Size'] = '1'
        write_packages_index(self.ubuntu, 'noble', 'universe', [flask])
        click = indexed_deb(
            self.auth, 'python3-click', version='8.1.3',
            depends='python3-colorama', component='universe',
        )
        colorama = indexed_deb(self.auth, 'python3-colorama', component='universe')
        write_packages_index(self.auth, 'noble', 'universe', [click, colorama])
        for rec in (click, colorama):
            src = os.path.join(self.auth, rec['Filename'])
            dst = os.path.join(self.ubuntu, rec['Filename'])
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
        dest = os.path.join(self.tmp, 'extras')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
            skip_acquire=True,
            skip_authoritative_fetch=True,
            authoritative_root=self.auth,
        ))
        self.assertEqual(rc, 0, msg=open(os.path.join(dest, p2p.STATE_NAME)).read()
                         if os.path.isfile(os.path.join(dest, p2p.STATE_NAME)) else 'no state')
        text = open(os.path.join(dest, p2p.STATE_NAME)).read()
        self.assertIn('PHASE2_PREREQ_REQUIRED=YES', text)
        self.assertIn('PHASE2_PREREQ_BUILD=PASS', text)
        with tarfile.open(os.path.join(dest, p2p.ARTIFACT_NAME), 'r:gz') as tf:
            names = tf.getnames()
        self.assertTrue(any('python3-click_8.1.3_all.deb' in n for n in names))
        self.assertTrue(any('python3-colorama_1_all.deb' in n for n in names))

    def test_http_acquire_from_authoritative_filename(self):
        tarball = self._acps('python3-needme')
        http_root = os.path.join(self.tmp, 'http')
        rec = indexed_deb(http_root, 'python3-needme', component='universe')
        write_packages_index(self.auth, 'noble', 'universe', [rec])
        write_packages_index(self.ubuntu, 'noble', 'universe', [])
        dest = os.path.join(self.tmp, 'extras')
        import http.server
        import socketserver
        import threading

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                kwargs['directory'] = Handler.directory
                http.server.SimpleHTTPRequestHandler.__init__(self, *args, **kwargs)

            def log_message(self, *args):
                return

        Handler.directory = http_root

        class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        server = Server(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.daemon = True
        thread.start()
        host, port = server.server_address
        base = 'http://%s:%s' % (host, port)
        try:
            rc = p2p.run_build(build_args(
                source=tarball,
                ubuntu_root=self.ubuntu,
                dest=dest,
                skip_acquire=False,
                skip_authoritative_fetch=True,
                authoritative_root=self.auth,
                archive_base=base,
                security_base=base,
            ))
            self.assertEqual(rc, 0, msg=open(os.path.join(dest, p2p.STATE_NAME)).read()
                             if os.path.isfile(os.path.join(dest, p2p.STATE_NAME)) else 'no state')
            local = os.path.join(self.ubuntu, rec['Filename'])
            self.assertTrue(os.path.isfile(local))
            self.assertEqual(p2p.sha256_file(local), rec['SHA256'])
            self.assertTrue(os.path.isfile(os.path.join(dest, p2p.ARTIFACT_NAME)))
        finally:
            server.shutdown()
            server.server_close()

    def test_missing_after_authoritative_lookup_fails(self):
        tarball = self._acps('python3-missing-dep')
        write_packages_index(self.ubuntu, 'noble', 'universe', [])
        write_packages_index(self.auth, 'noble', 'universe', [])
        dest = os.path.join(self.tmp, 'extras-miss')
        stale = os.path.join(dest, p2p.ARTIFACT_NAME)
        os.makedirs(dest, exist_ok=True)
        with open(stale, 'wb') as fh:
            fh.write(b'stale-artifact\n')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
            skip_authoritative_fetch=True,
            authoritative_root=self.auth,
        ))
        self.assertNotEqual(rc, 0)
        text = open(os.path.join(dest, p2p.STATE_NAME)).read()
        self.assertIn('PHASE2_PREREQ_BUILD=FAIL', text)
        self.assertIn('PHASE2_PREREQ_PUBLICATION=FAIL', text)
        self.assertFalse(os.path.isfile(stale))


class MetadataHardValidationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-meta-')
        self.path = os.path.join(self.tmp, 'pkg.deb')
        write_tiny_deb(self.path, 'python3-needme', version='1.2.3')
        self.digest = p2p.sha256_file(self.path)
        self.size = os.path.getsize(self.path)
        self.ok = OrderedDict([
            ('package', 'python3-needme'),
            ('version', '1.2.3'),
            ('architecture', 'all'),
            ('filename', 'pool/universe/p/python3-needme_1.2.3_all.deb'),
            ('sha256', self.digest),
            ('size', str(self.size)),
        ])

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_exact_metadata_pass(self):
        self.assertEqual(p2p.verify_local_package_file(self.path, self.ok), '')

    def test_missing_sha256_fails(self):
        rec = OrderedDict(self.ok)
        rec['sha256'] = ''
        self.assertTrue(p2p.verify_local_package_file(self.path, rec).startswith('metadata_missing'))

    def test_missing_size_fails(self):
        rec = OrderedDict(self.ok)
        rec['size'] = ''
        self.assertTrue(p2p.verify_local_package_file(self.path, rec).startswith('metadata_missing'))

    def test_missing_filename_fails(self):
        rec = OrderedDict(self.ok)
        rec['filename'] = ''
        self.assertTrue(p2p.verify_local_package_file(self.path, rec).startswith('metadata_missing'))

    def test_unreadable_control_fails(self):
        junk = os.path.join(self.tmp, 'junk.deb')
        with open(junk, 'wb') as fh:
            fh.write(b'not-a-deb\n')
        rec = OrderedDict(self.ok)
        rec['sha256'] = p2p.sha256_file(junk)
        rec['size'] = str(os.path.getsize(junk))
        self.assertEqual(p2p.verify_local_package_file(junk, rec), 'control_unreadable')

    def test_version_mismatch_fails(self):
        rec = OrderedDict(self.ok)
        rec['version'] = '9.9.9'
        self.assertIn('control_version_mismatch', p2p.verify_local_package_file(self.path, rec))

    def test_architecture_mismatch_fails(self):
        amd = os.path.join(self.tmp, 'amd.deb')
        write_tiny_deb(amd, 'python3-needme', version='1.2.3', architecture='amd64')
        rec = OrderedDict([
            ('package', 'python3-needme'),
            ('version', '1.2.3'),
            ('architecture', 'arm64'),
            ('filename', 'pool/universe/p/python3-needme_1.2.3_amd64.deb'),
            ('sha256', p2p.sha256_file(amd)),
            ('size', str(os.path.getsize(amd))),
        ])
        self.assertIn('control_architecture_mismatch', p2p.verify_local_package_file(amd, rec))

    def test_checksum_mismatch_fails(self):
        rec = OrderedDict(self.ok)
        rec['sha256'] = '0' * 64
        self.assertIn('sha256_mismatch', p2p.verify_local_package_file(self.path, rec))

    def test_fake_bytes_do_not_pass(self):
        rec = OrderedDict([
            ('package', 'python3-needme'),
            ('version', '1'),
            ('architecture', 'all'),
        ])
        junk = os.path.join(self.tmp, 'fake.deb')
        with open(junk, 'wb') as fh:
            fh.write(b'deb-fixture\n')
        self.assertNotEqual(p2p.verify_local_package_file(junk, rec), '')


class CandidatePolicyTests(unittest.TestCase):
    def test_version_constraint_satisfied(self):
        stanzas = [
            OrderedDict([('Package', 'foo'), ('Version', '1.2.3'), ('_suite', 'noble')]),
        ]
        chosen = p2p.select_best_candidate(stanzas, '>= 1.2')
        self.assertIsNotNone(chosen)
        self.assertEqual(chosen['Version'], '1.2.3')
        self.assertTrue(p2p.version_satisfies_constraint('1.2.3', '= 1.2.3'))
        self.assertTrue(p2p.version_satisfies_constraint('1.9', '<< 2.0'))

    def test_version_constraint_unsatisfied(self):
        stanzas = [
            OrderedDict([('Package', 'foo'), ('Version', '1.0'), ('_suite', 'noble')]),
        ]
        self.assertIsNone(p2p.select_best_candidate(stanzas, '>= 1.2'))
        extra = OrderedDict([
            ('root', OrderedDict([
                ('Package', 'root'), ('Version', '1'), ('Depends', 'foo (>= 1.2)'),
            ])),
        ])
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index={'foo': stanzas},
        )
        self.assertTrue(closure['constraint_failures'])

    def test_alternative_chooses_satisfying_member(self):
        candidates = OrderedDict([
            ('foo', [OrderedDict([
                ('Package', 'foo'), ('Version', '1.0'), ('_suite', 'noble'),
                ('_source', 'local_selective'),
            ])]),
            ('bar', [OrderedDict([
                ('Package', 'bar'), ('Version', '2.0'), ('_suite', 'noble'),
                ('_source', 'local_selective'),
            ])]),
        ])
        chosen, reason, _ev = p2p.select_alternative_candidate(
            [('foo', '>= 2.0', None), ('bar', None, None)],
            candidates,
        )
        self.assertIsNone(reason)
        self.assertEqual(chosen.get('Package'), 'bar')

    def test_backports_not_preferred(self):
        stanzas = [
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.0'), ('_suite', 'noble'),
                ('_source', 'local_selective'),
            ]),
            OrderedDict([
                ('Package', 'foo'), ('Version', '9.0'), ('_suite', 'noble-backports'),
                ('_source', 'local_selective'),
            ]),
        ]
        chosen = p2p.select_best_candidate(stanzas, None)
        self.assertEqual(chosen.get('Version'), '1.0')
        self.assertEqual(chosen.get('_suite'), 'noble')

    def test_security_beats_equal_release_version(self):
        stanzas = [
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.2.3'), ('_suite', 'noble'),
            ]),
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.2.3'), ('_suite', 'noble-security'),
            ]),
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.2.0'), ('_suite', 'noble-updates'),
            ]),
        ]
        chosen = p2p.select_best_candidate(stanzas, None)
        self.assertEqual(chosen.get('_suite'), 'noble-security')
        self.assertEqual(chosen.get('Version'), '1.2.3')

    def test_updates_higher_version_wins_over_release(self):
        stanzas = [
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.0'), ('_suite', 'noble'),
            ]),
            OrderedDict([
                ('Package', 'foo'), ('Version', '1.1'), ('_suite', 'noble-updates'),
            ]),
        ]
        chosen = p2p.select_best_candidate(stanzas, None)
        self.assertEqual(chosen.get('_suite'), 'noble-updates')

    def test_shared_dependency_once_and_scc(self):
        packages = OrderedDict([
            ('a', OrderedDict([('Package', 'a'), ('Depends', 'c')])),
            ('b', OrderedDict([('Package', 'b'), ('Depends', 'c')])),
            ('c', OrderedDict([('Package', 'c'), ('Depends', '')])),
            ('x', OrderedDict([('Package', 'x'), ('Depends', 'y')])),
            ('y', OrderedDict([('Package', 'y'), ('Depends', 'x')])),
        ])
        plan = p2p.build_install_plan(['a', 'b', 'c'], packages)
        self.assertEqual(plan['install_order'].count('c'), 1)
        cycle = p2p.build_install_plan(['x', 'y'], packages)
        self.assertTrue(any(sorted(g) == ['x', 'y'] for g in cycle['install_groups']))


class ConstraintAwareAuthoritativeEnrichmentTests(unittest.TestCase):
    """Local name present is not enough; the constraint must be satisfiable."""

    def _local(self, name, version, depends='', suite='noble'):
        return OrderedDict([
            ('Package', name),
            ('Version', version),
            ('Depends', depends),
            ('_suite', suite),
            ('_source', 'local_selective'),
        ])

    def _auth(self, name, version, depends='', suite='noble'):
        return OrderedDict([
            ('Package', name),
            ('Version', version),
            ('Depends', depends),
            ('_suite', suite),
            ('_source', 'authoritative_noble'),
        ])

    def _root(self, depends):
        return OrderedDict([
            ('root', OrderedDict([
                ('Package', 'root'),
                ('Version', '1'),
                ('Depends', depends),
            ])),
        ])

    def _loader(self, auth_by_name, calls):
        loaded = {'done': False}

        def on_missing(name, candidates):
            calls.append(name)
            if not loaded['done']:
                merged = p2p.merge_candidate_indexes(candidates, auth_by_name)
                candidates.clear()
                candidates.update(merged)
                loaded['done'] = True
            return bool(candidates.get(name))

        return on_missing

    def test_local_unsatisfied_authoritative_satisfied(self):
        calls = []
        extra = self._root('foo (>= 1.2)')
        local = {'foo': [self._local('foo', '1.0')]}
        auth = {'foo': [self._auth('foo', '1.3')]}
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertEqual(calls, ['foo'])
        self.assertFalse(closure['constraint_failures'])
        self.assertNotIn('foo', closure['missing_from_index'])
        self.assertEqual(closure['selected']['foo']['Version'], '1.3')
        self.assertEqual(
            closure['selected']['foo'].get('_source'), 'authoritative_noble',
        )

    def test_local_unsatisfied_authoritative_also_unsatisfied(self):
        calls = []
        extra = self._root('foo (>= 1.2)')
        local = {'foo': [self._local('foo', '1.0')]}
        auth = {'foo': [self._auth('foo', '1.1')]}
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertEqual(calls, ['foo'])
        self.assertTrue(closure['constraint_failures'])
        reason = closure['constraint_failures'][0]['reason']
        self.assertIn('foo (>= 1.2)', reason)
        self.assertIn('1.0', reason)
        self.assertIn('1.1', reason)

    def test_satisfying_local_candidate_preserved(self):
        calls = []
        extra = self._root('foo (>= 1.2)')
        local = {'foo': [self._local('foo', '1.3')]}
        auth = {'foo': [self._auth('foo', '9.0')]}
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertEqual(calls, [])
        self.assertFalse(closure['constraint_failures'])
        self.assertEqual(closure['selected']['foo']['Version'], '1.3')
        self.assertEqual(
            closure['selected']['foo'].get('_source'), 'local_selective',
        )

    def test_alternative_first_becomes_valid(self):
        calls = []
        extra = self._root('foo (>= 2.0) | bar (>= 3.0)')
        local = {
            'foo': [self._local('foo', '1.0')],
            'bar': [self._local('bar', '2.0')],
        }
        auth = {'foo': [self._auth('foo', '2.5')]}
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertIn('foo', calls)
        self.assertNotIn('bar', calls)
        self.assertFalse(closure['constraint_failures'])
        self.assertEqual(closure['selected']['foo']['Version'], '2.5')
        self.assertNotIn('bar', closure['selected'])

    def test_alternative_second_becomes_valid(self):
        calls = []
        extra = self._root('foo (>= 2.0) | bar (>= 3.0)')
        local = {
            'foo': [self._local('foo', '1.0')],
            'bar': [self._local('bar', '2.0')],
        }
        auth = {
            'foo': [self._auth('foo', '1.9')],
            'bar': [self._auth('bar', '3.1')],
        }
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertIn('foo', calls)
        self.assertFalse(closure['constraint_failures'])
        self.assertEqual(closure['selected']['bar']['Version'], '3.1')
        self.assertNotIn('foo', closure['selected'])

    def test_recursive_auth_closure_after_local_version_miss(self):
        calls = []
        extra = self._root('foo (>= 2)')
        local = {'foo': [self._local('foo', '1.0')]}
        auth = {
            'foo': [self._auth('foo', '2.1', depends='bar (>= 3)')],
            'bar': [self._auth('bar', '3.2', depends='baz')],
            'baz': [self._auth('baz', '1.0')],
        }
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertFalse(closure['constraint_failures'])
        self.assertFalse(closure['missing_from_index'])
        self.assertEqual(closure['selected']['foo']['Version'], '2.1')
        self.assertEqual(closure['selected']['bar']['Version'], '3.2')
        self.assertEqual(closure['selected']['baz']['Version'], '1.0')
        plan = p2p.build_install_plan(
            ['foo', 'bar', 'baz'], closure['selected'],
        )
        self.assertEqual(set(plan['install_order']), set(['foo', 'bar', 'baz']))
        self.assertLess(plan['install_order'].index('baz'), plan['install_order'].index('bar'))
        self.assertLess(plan['install_order'].index('bar'), plan['install_order'].index('foo'))

    def test_authoritative_lookup_failure_fails_closed(self):
        calls = []

        def on_missing(name, candidates):
            calls.append(name)
            return False

        extra = self._root('foo (>= 2)')
        local = {'foo': [self._local('foo', '1.0')]}
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=on_missing,
        )
        self.assertEqual(calls, ['foo'])
        self.assertTrue(
            closure['constraint_failures'] or closure['missing_from_index'],
        )

    def test_backports_pin500_still_wins_after_enrichment(self):
        calls = []
        extra = self._root('foo (>= 2)')
        local = {'foo': [self._local('foo', '1.0')]}
        auth = {
            'foo': [
                self._auth('foo', '2.1', suite='noble'),
                self._auth('foo', '9.0', suite='noble-backports'),
            ],
        }
        closure = p2p.resolve_phase2_dependency_closure(
            ['root'], None, extra,
            candidate_index=local,
            on_missing_name=self._loader(auth, calls),
        )
        self.assertEqual(calls, ['foo'])
        self.assertFalse(closure['constraint_failures'])
        self.assertEqual(closure['selected']['foo']['Version'], '2.1')
        self.assertEqual(closure['selected']['foo'].get('_suite'), 'noble')


class ConstraintAwareAuthoritativeBuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='phase2-auth-constraint-')
        self.ubuntu = os.path.join(self.tmp, 'selective')
        self.auth = os.path.join(self.tmp, 'authoritative')
        os.makedirs(self.ubuntu)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _acps(self, depends):
        inner = os.path.join(self.tmp, 'py3-inner')
        os.makedirs(inner)
        deb = os.path.join(inner, 'python3-flask_1_all.deb')
        with open(deb, 'wb') as fh:
            fh.write(b'acps\n')
        with open(deb + '.control', 'w') as fh:
            fh.write(
                'Package: python3-flask\nVersion: 1\nArchitecture: all\nDepends: %s\n' % depends
            )
        tarball = os.path.join(self.tmp, 'py3-apt-packages.tar.gz')
        with tarfile.open(tarball, 'w:gz') as tf:
            for fn in os.listdir(inner):
                tf.add(os.path.join(inner, fn), arcname=fn)
        return tarball

    def test_build_selects_authoritative_version_when_local_is_too_old(self):
        tarball = self._acps('foo (>= 1.2)')
        local_foo = indexed_deb(self.ubuntu, 'foo', version='1.0', component='universe')
        write_packages_index(self.ubuntu, 'noble', 'universe', [local_foo])
        auth_foo = indexed_deb(self.auth, 'foo', version='1.3', component='universe')
        write_packages_index(self.auth, 'noble', 'universe', [auth_foo])
        src = os.path.join(self.auth, auth_foo['Filename'])
        dst = os.path.join(self.ubuntu, auth_foo['Filename'])
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
        dest = os.path.join(self.tmp, 'extras')
        rc = p2p.run_build(build_args(
            source=tarball,
            ubuntu_root=self.ubuntu,
            dest=dest,
            skip_acquire=True,
            skip_authoritative_fetch=True,
            authoritative_root=self.auth,
        ))
        self.assertEqual(rc, 0, msg=open(os.path.join(dest, p2p.STATE_NAME)).read()
                         if os.path.isfile(os.path.join(dest, p2p.STATE_NAME)) else 'no state')
        with tarfile.open(os.path.join(dest, p2p.ARTIFACT_NAME), 'r:gz') as tf:
            names = tf.getnames()
        self.assertTrue(any('foo_1.3_all.deb' in n for n in names))
        self.assertFalse(any('foo_1.0_all.deb' in n for n in names))

    def test_authoritative_fetch_failure_retracts_stale_artifact(self):
        tarball = self._acps('foo (>= 2)')
        local_foo = indexed_deb(self.ubuntu, 'foo', version='1.0', component='universe')
        write_packages_index(self.ubuntu, 'noble', 'universe', [local_foo])
        dest = os.path.join(self.tmp, 'extras-fail')
        os.makedirs(dest, exist_ok=True)
        stale = os.path.join(dest, p2p.ARTIFACT_NAME)
        with open(stale, 'wb') as fh:
            fh.write(b'stale-artifact\n')

        def boom(*args, **kwargs):
            raise RuntimeError('authoritative fetch unavailable')

        orig = p2p.load_authoritative_noble_candidates
        p2p.load_authoritative_noble_candidates = boom
        try:
            rc = p2p.run_build(build_args(
                source=tarball,
                ubuntu_root=self.ubuntu,
                dest=dest,
                skip_acquire=True,
                skip_authoritative_fetch=False,
            ))
        finally:
            p2p.load_authoritative_noble_candidates = orig
        self.assertNotEqual(rc, 0)
        text = open(os.path.join(dest, p2p.STATE_NAME)).read()
        self.assertIn('PHASE2_PREREQ_BUILD=FAIL', text)
        self.assertIn('PHASE2_PREREQ_PUBLICATION=FAIL', text)
        self.assertFalse(os.path.isfile(stale))


class StateContractUnitTests(unittest.TestCase):
    def test_yes_and_no_contracts(self):
        yes = OrderedDict([
            ('PHASE2_PREREQ_REQUIRED', 'YES'),
            ('PHASE2_PREREQ_PACKAGE_COUNT', '2'),
            ('PHASE2_PREREQ_BUILD', 'PASS'),
            ('PHASE2_PREREQ_PUBLICATION', 'PASS'),
            ('PHASE2_PREREQ_ARTIFACT', p2p.ARTIFACT_NAME),
            ('PHASE2_PREREQ_SHA256', 'a' * 64),
        ])
        self.assertEqual(
            p2p.validate_prereq_state_contract(yes, require_files=False), '',
        )
        no = OrderedDict([
            ('PHASE2_PREREQ_REQUIRED', 'NO'),
            ('PHASE2_PREREQ_PACKAGE_COUNT', '0'),
            ('PHASE2_PREREQ_BUILD', 'PASS'),
            ('PHASE2_PREREQ_PUBLICATION', 'PASS'),
        ])
        self.assertEqual(
            p2p.validate_prereq_state_contract(no, require_files=False), '',
        )
        self.assertEqual(
            p2p.validate_prereq_state_contract(
                OrderedDict(list(yes.items()) + [('PHASE2_PREREQ_BUILD', 'FAIL')]),
                require_files=False,
            ),
            'build_not_pass',
        )


if __name__ == '__main__':
    unittest.main()
