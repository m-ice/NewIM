"""Run user-profile integration against owned PostgreSQL and real HTTP/TLS processes."""
from __future__ import annotations

import argparse
import os
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory

from auth_suite import result_errors
from gateway_suite import build
from migrate import migration_sql
from runtime import Commands, Database, Failure, ROOT, image_identity

SERVERS = ('newim-server', 'newim-gateway')
TESTS = {
    'check': 'TestUserCheck',
    'security': 'TestUserSecurity',
    'cancellation-check': 'TestUserCancellation',
    'cancellation-security': 'TestUserCancellationSecurity',
    'cancellation-recovery': 'TestUserCancellationRecovery',
}


def run_test(db, test_name, log='test.log'):
    argv = ['docker', 'exec',
            '-e', 'NEWIM_SERVER_BINARY=/tmp/newim-server',
            '-e', 'NEWIM_GATEWAY_BINARY=/tmp/newim-gateway',
            '-e', 'NEWIM_USER_MIGRATION_SQL=/tmp/user-migration.sql',
            db.name, '/tmp/user.test']
    listing = db.commands.run(argv + ['-test.list', '^' + test_name + '$'], label='list-user-test')
    result = db.commands.run(argv + ['-test.v', '-test.count=1', '-test.timeout=120s',
                                     '-test.run', '^' + test_name + '$'], timeout=135,
                             label='user-integration', check=False)
    output = result.stdout + result.stderr
    (db.commands.directory / log).write_bytes(output)
    print(output.decode(errors='replace'), end='', flush=True)
    problems = result_errors(test_name, listing.stdout.decode().splitlines(), output, result.returncode)
    if problems:
        raise Failure('user test failed or skipped: ' + ', '.join(problems))


def install(db, stage):
    commands = db.commands
    paths = ('user.test', *SERVERS)
    for name in paths:
        commands.run(['docker', 'cp', str(stage / name), db.name + ':/tmp/' + name],
                     label='copy-owned-' + name)
    commands.run(['docker', 'exec', db.name, 'chmod', '0755', *('/tmp/' + name for name in paths)],
                 label='make-user-fixtures-executable')


def restore_cancellation(commands, image, platform, stage, archive):
    with Database(commands, image, platform) as db:
        install(db, stage)
        commands.run(['docker', 'exec', '-i', db.name, 'tar', '-C', '/tmp', '-xf', '-'],
                     data=archive, timeout=60, label='copy-cancellation-backup')
        commands.run(['docker', 'exec', db.name, 'pg_restore', '-U', 'newim_test', '-d', 'newim_test',
                      '--exit-on-error', '--single-transaction', '--no-owner', '/tmp/user-backup/database.dump'],
                     timeout=60, label='restore-cancellation-backup')
        run_test(db, 'TestUserCancellationRestore', log='restore.log')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('suite', choices=TESTS)
    args = parser.parse_args()
    directory = ROOT / 'build' / 'user' / (args.suite + '-' + uuid.uuid4().hex)
    commands = Commands(directory)
    try:
        image, platform = image_identity(commands)
        env = os.environ.copy()
        env.update(CGO_ENABLED='0', GOOS='linux', GOARCH=platform.split('/')[1], GOTOOLCHAIN='local')
        with TemporaryDirectory(prefix='run-', dir=directory) as staging:
            stage = Path(staging)
            binary = stage / 'user.test'
            build(commands, ['go', 'test', '-c', '-tags=integration', '-o', str(binary),
                             './tests/integration/user'], env, 'user-cross-compile')
            for server in SERVERS:
                build(commands, ['go', 'build', '-o', str(stage / server), './server/cmd/' + server],
                      env, server + '-build')
            archive = None
            with Database(commands, image, platform) as db:
                target = {'check': 9, 'security': 10}.get(args.suite, 27)
                db.sql(migration_sql(target))
                install(db, stage)
                if args.suite == 'check':
                    migration = stage / 'user-migration.sql'
                    migration.write_text(migration_sql(10))
                    commands.run(['docker', 'cp', str(migration), db.name + ':/tmp/user-migration.sql'],
                                 label='copy-pinned-user-migration')
                run_test(db, TESTS[args.suite])
                if args.suite == 'cancellation-recovery':
                    # Keep the fixture's ownership and permissions across Docker hosts.
                    archive = commands.run(['docker', 'exec', db.name, 'tar', '-C', '/tmp', '-cf', '-', 'user-backup'],
                                           timeout=60, label='save-cancellation-backup').stdout
            if archive is not None:
                restore_cancellation(commands, image, platform, stage, archive)
        print('User suite passed; command records: ' + str(directory))
    except (Failure, OSError) as exc:
        print('User suite failed: ' + str(exc) + '; command records: ' + str(directory))
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
