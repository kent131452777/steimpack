'use strict';

const assert = require('node:assert/strict');
const { mkdtemp, readFile, readdir, rm, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Readable, Writable } = require('node:stream');
const test = require('node:test');

const adapter = require('../cli/cli.cjs');

function collect() {
  const chunks = [];
  const stream = new Writable({
    write(chunk, encoding, callback) {
      chunks.push(Buffer.from(chunk));
      callback();
    },
  });
  return { stream, bytes: () => Buffer.concat(chunks) };
}

async function tempDir(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'steimpack-cli-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

// A length field at a variable offset exercises framing independently of the codec.
function lengthAtPointer(bytes) {
  const pointer = bytes[0];
  return bytes.length > pointer ? bytes[pointer] : 0;
}

const encodeArgs = ['encode', '--sid', 'FDSN:XX_TEST__B_H_Z', '--rate', '3',
  '--start', '2024-02-29T23:59:59.123456789Z'];

test('records survive a split length field, adjacent records and later buffer reuse', async () => {
  const chunks = [[], [3], [0, 0], [6, 42], [43, 1, 3, 44, 2], [0, 4, 45]];
  const actual = [];
  for await (const record of adapter.readRecords(chunks.map(Buffer.from), lengthAtPointer)) {
    actual.push(record);
  }
  assert.deepEqual(actual.map(({ offset, bytes }) => [offset, [...bytes]]), [
    [0, [3, 0, 0, 6, 42, 43]], [6, [1, 3, 44]], [9, [2, 0, 4, 45]],
  ]);
});

test('a complete record is yielded before the reader requests the next chunk', async () => {
  async function* input() {
    yield Buffer.from([1, 2]);
    throw new Error('next chunk read');
  }
  const it = adapter.readRecords(input(), lengthAtPointer);
  assert.deepEqual([...(await it.next()).value.bytes], [1, 2]);
  await assert.rejects(it.next(), /next chunk read/);
});

test('truncated input identifies the offset of the unfinished record', async () => {
  const input = [Buffer.from([1, 2, 1, 8, 9])];
  await assert.rejects(async () => {
    for await (const _ of adapter.readRecords(input, lengthAtPointer)) { /* drain */ }
  }, /byte 2.*3.*8/i);
});

test('an advertised record above 16 MiB fails before another input read', async () => {
  async function* input() {
    yield Buffer.from([1]);
    throw new Error('read past the invalid header');
  }
  await assert.rejects(adapter.readRecords(input(), () => 16 * 1024 * 1024 + 1).next(), /16 MiB/i);
});

test('an unrecognized or incomplete header at EOF carries its byte offset', async () => {
  await assert.rejects(adapter.readRecords([Buffer.from([3, 1])], lengthAtPointer).next(), /byte 0.*header/i);
});

test('encode validates UTC dates, rate, frame budget and command-specific flags even on empty input', async () => {
  const io = () => ({ stdin: Readable.from([]), stdout: collect().stream });
  for (const [oldValue, newValue, pattern] of [
    ['2024-02-29T23:59:59.123456789Z', '2023-02-29T00:00:00Z', /--start/],
    ['2024-02-29T23:59:59.123456789Z', '2024-02-29T00:00:00.1234567891Z', /--start/],
    ['2024-02-29T23:59:59.123456789Z', '0000-01-01T00:00:00Z', /--start/],
    ['2024-02-29T23:59:59.123456789Z', '+065535-01-01T00:00:00Z', /--start/],
    ['FDSN:XX_TEST__B_H_Z', '波', /--sid/],
    ['3', 'Infinity', /--rate/], ['3', '0', /--rate/],
  ]) {
    await assert.rejects(adapter.runCli(encodeArgs.map(arg => arg === oldValue ? newValue : arg), {}, io()), pattern);
  }
  await assert.rejects(adapter.runCli([...encodeArgs, '--frames=65537'], {}, io()), /--frames/);
  await assert.rejects(adapter.runCli([...encodeArgs, '--encoding=other'], {}, io()), /--encoding/);
  await assert.rejects(adapter.runCli(['decode', '--rate=20'], {}, io()), /--rate/);
  await assert.rejects(adapter.runCli(['decode', 'in', 'out', '-o', 'other'], {}, io()), /output/i);
  await assert.rejects(adapter.runCli(['encode'], {}, io()), /--sid/);
});

test('a partial final int32 leaves the source and a previous destination intact', async t => {
  const dir = await tempDir(t);
  const source = path.join(dir, 'partial.i32');
  const destination = path.join(dir, 'existing.ms');
  await writeFile(source, Buffer.from([42, 43, 44]));
  await writeFile(destination, 'previous records');
  for (const target of [destination, source]) {
    await assert.rejects(adapter.runCli([...encodeArgs, source, '-o', target], {}), /3.*byte|byte.*3/i);
  }
  assert.deepEqual(await readFile(source), Buffer.from([42, 43, 44]));
  assert.equal(await readFile(destination, 'utf8'), 'previous records');
  assert.deepEqual((await readdir(dir)).sort(), ['existing.ms', 'partial.i32']);
});

test('empty PCM encodes as an empty stream and help lists all commands', async () => {
  const output = collect();
  await adapter.runCli(encodeArgs, {}, { stdin: Readable.from([]), stdout: output.stream });
  assert.equal(output.bytes().length, 0);
  await adapter.runCli(['--help'], {}, { stdout: output.stream });
  for (const command of ['encode', 'decode', 'inspect', 'repack', 'timeline', 'select', 'availability']) {
    assert.match(output.bytes().toString(), new RegExp(`\\b${command}\\b`));
  }
});

const byteRecords = { recordLength: () => 1, unpack: bytes => Int32Array.of(bytes[0]) };

test('runCli waits for every borrowed output write and leaves the stream reusable without listeners', async () => {
  const delivered = [];
  const stdout = new Writable({
    write(bytes, _, done) { setImmediate(() => { delivered.push(bytes.readInt32LE()); done(); }); },
  });
  const events = () => stdout.eventNames().map(event => [event, stdout.listenerCount(event)]);
  const initial = events();
  for (const value of [9, 17]) {
    await adapter.runCli(['decode'], byteRecords, { stdin: [Buffer.of(value, value + 1)], stdout });
    assert.equal(delivered.at(-1), value + 1);
    assert.equal(stdout.writableLength, 0);
    assert.equal(stdout.writable, true);
    assert.deepEqual(events(), initial);
  }
  assert.deepEqual(delivered, [9, 10, 17, 18]);
});

test('a delayed output error rejects the command and its later error event is handled', { timeout: 2000 }, async () => {
  const stdout = new Writable({
    write(bytes, _, done) { setImmediate(() => done(new Error('sink failed'))); },
    destroy(error, done) { setTimeout(() => done(error), 10); },
  });
  const closed = new Promise(resolve => stdout.once('close', resolve));
  await assert.rejects(adapter.runCli(['decode'], byteRecords, { stdin: [Buffer.of(41)], stdout }), /sink failed/);
  await closed;
  assert.equal(stdout.listenerCount('error'), 0);
  assert.equal(stdout.listenerCount('close'), 0);
});

test('a sink that suppresses error and close rejects from its write callback and guards a later error once', async t => {
  let completeDestroy;
  const stdout = new Writable({
    emitClose: false,
    write(_, __, done) { done(new Error('quiet sink failed')); },
    destroy(_, done) { completeDestroy = done; },
  });
  const watchdog = new Promise((_, reject) => {
    const timer = setTimeout(() => reject(new Error('still waiting for a suppressed event')), 250);
    t.after(() => clearTimeout(timer));
  });
  await assert.rejects(Promise.race([adapter.runCli(['--help'], {}, { stdout }), watchdog]), /quiet sink failed/);
  completeDestroy();
  await assert.rejects(adapter.runCli(['--help'], {}, { stdout }), /quiet sink failed/);
  assert.equal(stdout.listenerCount('error'), 1);
  stdout.emit('error', new Error('delayed failure'));
  assert.equal(stdout.listenerCount('error'), 0);
  assert.equal(stdout.listenerCount('close'), 0);
});

test('a slow output applies backpressure to the source and an input failure leaves it usable', async () => {
  let flushed = 0;
  const stdout = new Writable({
    highWaterMark: 1,
    write(_, __, done) { setImmediate(() => { flushed++; done(); }); },
  });
  async function* damaged() {
    yield Buffer.of(7);
    assert.equal(flushed, 1);
    throw new Error('damaged tail');
  }
  await assert.rejects(adapter.runCli(['decode'], byteRecords, { stdin: damaged(), stdout }), /damaged tail/);
  await adapter.runCli(['decode'], byteRecords, { stdin: [Buffer.of(11)], stdout });
  assert.equal(flushed, 2);
});
