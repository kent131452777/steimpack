'use strict';

const assert = require('node:assert/strict');
const { execFile } = require('node:child_process');
const { chmod, lstat, mkdtemp, readFile, readdir, readlink, rm, stat, symlink, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { promisify } = require('node:util');

const exec = promisify(execFile);
const binary = path.resolve(__dirname, '../dist/steimpack.cjs');
const station = path.join(__dirname, 'data', 'station.mseed');
const posix = { skip: process.platform === 'win32' && 'requires POSIX filesystem semantics' };

async function tempDir(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'steimpack-posix-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test('a restrictive umask applies to new outputs and preserves ordinary permissions on replacement', posix, async t => {
  const dir = await tempDir(t);
  const target = path.join(dir, 'wave.i32');
  const decode = () => exec('sh', ['-c', 'umask 077; exec "$@"', 'sh', process.execPath, binary, 'decode', station, target]);

  await decode();
  assert.equal((await stat(target)).mode & 0o7777, 0o600);

  await chmod(target, 0o6754);
  await decode();
  assert.equal((await stat(target)).mode & 0o7777, 0o754);
});

test('in-place decode through a relative symlink keeps the link and rolls back a damaged recording', posix, async t => {
  const dir = await tempDir(t);
  const target = path.join(dir, 'record');
  const link = path.join(dir, 'current');
  const record = (await readFile(station)).subarray(0, 512);
  const damaged = Buffer.concat([record, Buffer.of(0x4d)]);
  await writeFile(target, damaged);
  await symlink('record', link);

  await assert.rejects(exec(process.execPath, [binary, 'decode', link, link]), { code: 1, message: /record at byte 512/ });
  assert.deepEqual(await readFile(target), damaged);
  assert.equal(await readlink(link), 'record');
  assert.deepEqual((await readdir(dir)).sort(), ['current', 'record']);

  await writeFile(target, record);
  await exec(process.execPath, [binary, 'decode', link, link]);
  assert.equal(await readlink(link), 'record');
  const samples = await readFile(target);
  assert.equal(samples.length, 419 * 4);
  assert.equal(samples.readInt32LE(), -47237);
});

test('a FIFO supplies input to standard output and survives rejection as a named output', posix, async t => {
  const dir = await tempDir(t);
  const fifo = path.join(dir, 'records.fifo');
  await exec('mkfifo', [fifo]);
  // Bound both children if either side fails before opening the FIFO.
  const options = { encoding: 'buffer', timeout: 10000 };
  const [decoded] = await Promise.all([
    exec(process.execPath, [binary, 'decode', fifo, '-'], options),
    exec('sh', ['-c', 'exec cat "$1" > "$2"', 'sh', station, fifo], options),
  ]);
  assert.equal(decoded.stdout.length, 6000 * 4);
  assert.equal(decoded.stdout.readInt32LE(), -47237);

  await assert.rejects(exec(process.execPath, [binary, 'decode', station, fifo], options), {
    code: 1, message: /output must be a regular file/,
  });
  assert.ok((await lstat(fifo)).isFIFO());
});
