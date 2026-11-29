'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtemp, readFile, readdir, rm, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Writable } = require('node:stream');
const test = require('node:test');

const binary = path.resolve(__dirname, '../dist/steimpack.cjs');
const north = 'FDSN:XX_TEST__B_H_N';
const east = 'FDSN:XX_TEST__B_H_E';
const vertical = 'FDSN:XX_TEST__B_H_Z';
const zero = { kind: 'summary', records: 0, gaps: 0, overlaps: 0, rateChanges: 0, unassessed: 0 };

function pcm(values) {
  const bytes = Buffer.alloc(4 * values.length);
  values.forEach((value, i) => bytes.writeInt32LE(value, 4 * i));
  return bytes;
}

// Construct v3 records independently of the CLI, including custom payload encodings.
function record(sid, second, values, { rate = 1, nanosecond = 0, encoding = 3 } = {}) {
  const header = Buffer.alloc(40);
  header.write('MS');
  header[2] = 3;
  header.writeUInt32LE(nanosecond, 4);
  header.writeUInt16LE(2024, 8);
  header.writeUInt16LE(1, 10);
  header[14] = second;
  header[15] = encoding;
  header.writeDoubleLE(rate, 16);
  header.writeUInt32LE(values.length, 24);
  header[33] = sid.length;
  header.writeUInt32LE(4 * values.length, 36);
  const bytes = Buffer.concat([header, Buffer.from(sid), pcm(values)]);
  let crc = -1;
  for (const byte of bytes) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0x82f63b78 : 0);
  }
  bytes.writeUInt32LE((~crc) >>> 0, 28);
  return bytes;
}

async function cli(args, stdin = []) {
  const chunks = [];
  const stdout = new Writable({
    write(bytes, _, done) { chunks.push(Buffer.from(bytes)); done(); },
  });
  await require(binary).runCli(args, { stdin, stdout });
  return Buffer.concat(chunks);
}

function lines(bytes) {
  return bytes.length ? bytes.toString().trimEnd().split('\n').map(line => JSON.parse(line)) : [];
}

test('repeated exact source IDs select a union in input order and skip unrelated opaque waveforms', async () => {
  const a = record(north, 0, [11, -12]);
  const opaque = record(east, 7, [99], { encoding: 100 });
  const b = record(vertical, 2, [21]);
  const c = record(north, 3, [31]);
  const mixed = [a, opaque, b, c];
  const select = ['--sid', vertical, '--sid', north, '--sid', north];
  const headers = lines(await cli(['inspect', ...select], mixed));
  assert.deepEqual(headers.map(h => [h.offset, h.sourceId]), [
    [0, north], [a.length + opaque.length, vertical], [a.length + opaque.length + b.length, north],
  ]);
  const expected = pcm([11, -12, 21, 31]);
  assert.deepEqual(await cli(['decode', ...select], mixed), expected);
  const packed = await cli(['repack', '--encoding=steim1', ...select], mixed);
  assert.deepEqual(await cli(['decode'], [packed]), expected);
  assert.deepEqual(lines(await cli(['inspect'], [packed])).map(h => [h.sourceId, h.encoding]), [
    [north, 10], [vertical, 10], [north, 10],
  ]);

  assert.equal(lines(await cli(['inspect', '--sid', east], mixed))[0].encoding, 100);
  assert.deepEqual(lines(await cli(['timeline', '--sid', east], mixed)), [{ ...zero, records: 1 }]);
  for (const command of ['decode', 'repack']) {
    for (const args of [[command], [command, '--sid', east]]) {
      await assert.rejects(cli(args, mixed), new RegExp(`byte ${a.length}:.*encoding 100`, 'i'));
    }
  }
  for (const command of ['inspect', 'decode', 'repack', 'timeline']) {
    const result = await cli([command, '--sid', north.slice(0, -1)], mixed);
    if (command === 'timeline') assert.deepEqual(lines(result), [zero]);
    else assert.equal(result.length, 0);
  }
});

test('legacy records match their normalized source ID beside miniSEED 3 records', async () => {
  const legacy = (await readFile(path.join(__dirname, 'data', 'station.mseed'))).subarray(0, 512);
  const other = record(east, 0, [1]);
  const source = 'FDSN:IU_ANMO_00_B_H_Z';
  const [header] = lines(await cli(['inspect', '--sid', source], [other, legacy]));
  assert.deepEqual([header.version, header.sourceId, header.offset], [2, source, other.length]);
  const samples = await cli(['decode', '--sid', source], [other, legacy]);
  assert.equal(samples.length, 419 * 4);
  assert.equal(samples.readInt32LE(), -47237);
});

test('timeline reports the original offset and arriving UTC start for every event kind', async () => {
  const a = record(north, 0, [1]);
  const b = record(east, 1, [2], { rate: 2 });
  const gap = record(north, 1, [3], { nanosecond: 2 });
  const overlap = record(east, 0, [4], { rate: 2, nanosecond: 499999999 });
  const change = record(north, 2, [5], { rate: 2, nanosecond: 5 });
  const unknown = record(east, 4, [6], { rate: 0 });
  const records = [a, b, gap, overlap, change, unknown];
  const atGap = a.length + b.length;
  const atOverlap = atGap + gap.length;
  const atChange = atOverlap + overlap.length;
  const [first, second, change1, change2, unassessed, summary] = lines(await cli(['timeline'], records));
  assert.deepEqual(first, {
    kind: 'gap', sourceId: north, offset: atGap, start: '2024-01-01T00:00:01.000000002Z', deltaNs: '2',
  });
  assert.deepEqual(second, {
    kind: 'overlap', sourceId: east, offset: atOverlap, start: '2024-01-01T00:00:00.499999999Z', deltaNs: '-1000000001',
  });
  const changeEvents = [change1, change2];
  const changeStart = '2024-01-01T00:00:02.000000005Z';
  assert.deepEqual(changeEvents.find(event => event.kind === 'gap'),
    { kind: 'gap', sourceId: north, offset: atChange, start: changeStart, deltaNs: '3' });
  assert.deepEqual(changeEvents.find(event => event.kind === 'rate_change'),
    { kind: 'rate_change', sourceId: north, offset: atChange, start: changeStart, previousRate: 1, sampleRate: 2 });
  assert.deepEqual([unassessed.kind, unassessed.sourceId, unassessed.offset, unassessed.start],
    ['unassessed', east, atChange + change.length, '2024-01-01T00:00:04.000000000Z']);
  assert.ok(typeof unassessed.reason === 'string' && unassessed.reason.length > 0);
  assert.deepEqual(summary, { kind: 'summary', records: 6, gaps: 2, overlaps: 1, rateChanges: 1, unassessed: 1 });

  const filtered = spawnSync(process.execPath, [binary, 'timeline', '-', '-', '--sid', north, '--tolerance-ns=2'], {
    input: Buffer.concat(records),
  });
  assert.equal(filtered.status, 0, String(filtered.stderr));
  assert.deepEqual(lines(filtered.stdout), [...changeEvents, { ...zero, records: 3, gaps: 1, rateChanges: 1 }]);
});

test('timeline emits an event before asking the input pipe for another record', async () => {
  const output = [];
  const stdout = new Writable({
    write(bytes, _, done) { output.push(...lines(bytes)); done(); },
  });
  async function* stdin() {
    yield record(north, 0, [7]);
    yield record(north, 3, [8]);
    assert.deepEqual(output.map(event => event.kind), ['gap']);
    yield record(east, 1, [9]);
  }
  await require(binary).runCli(['timeline'], { stdin: stdin(), stdout });
  assert.deepEqual(output.at(-1), { ...zero, records: 3, gaps: 1 });
});

test('selection validates CRC and record structure before skipping and a late error preserves file output', async t => {
  const first = record(north, 0, [7]);
  const late = record(north, 5, [8]);
  const corrupt = record(east, 0, [9]);
  corrupt[corrupt.length - 1] ^= 1;
  const badHeader = record(east, 61, [9]);
  const offset = first.length + late.length;
  for (const command of ['inspect', 'decode', 'repack', 'timeline']) {
    const args = [command, '--sid', north];
    await assert.rejects(cli(args, [first, late, corrupt]), new RegExp(`byte ${offset}:.*(?:CRC|checksum)`, 'i'));
    await assert.rejects(cli(args, [first, late, badHeader]), new RegExp(`byte ${offset}:.*UTC`, 'i'));
  }
  const pipe = spawnSync(process.execPath, [binary, 'timeline', '--sid', north], {
    input: Buffer.concat([first, late, corrupt]),
  });
  assert.equal(pipe.status, 1);
  assert.match(String(pipe.stderr), new RegExp(`byte ${offset}:.*(?:CRC|checksum)`, 'i'));
  assert.deepEqual(lines(pipe.stdout).map(event => event.kind), ['gap']);

  const dir = await mkdtemp(path.join(os.tmpdir(), 'steimpack-timeline-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const previous = path.join(dir, 'report.jsonl');
  await writeFile(previous, 'previous report');
  await assert.rejects(cli(['timeline', '--sid', north, '-o', previous], [first, late, corrupt]), /CRC|checksum/i);
  assert.equal(await readFile(previous, 'utf8'), 'previous report');
  assert.deepEqual(await readdir(dir), ['report.jsonl']);
});

test('timeline tolerance accepts only nonnegative safe integers and source IDs must be printable ASCII', async () => {
  for (const value of ['', '-1', '1.5', '1e3', '9007199254740992']) {
    await assert.rejects(cli(['timeline', `--tolerance-ns=${value}`]), /--tolerance-ns/);
  }
  assert.deepEqual(lines(await cli(['timeline', '--tolerance-ns=9007199254740991'])), [zero]);
  await assert.rejects(cli(['inspect', '--tolerance-ns=1']), /--tolerance-ns/);
  for (const sid of ['', '測', 'x'.repeat(256)]) await assert.rejects(cli(['decode', '--sid', sid]), /--sid/);
});
