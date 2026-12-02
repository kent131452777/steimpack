'use strict';

const assert = require('node:assert/strict');
const { mkdtemp, readFile, readdir, rm, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Writable } = require('node:stream');
const test = require('node:test');

const { runCli } = require('../dist/steimpack.cjs');
const east = 'FDSN:XX_TEST__B_H_E';
const north = 'FDSN:XX_TEST__B_H_N';
const other = 'FDSN:XX_TEST__B_H_Z';
const utc = seconds => `2024-01-01T00:00:${seconds}Z`;
const emptyReport = { kind: 'summary', records: 0, coveredSources: 0, spans: 0, unassessed: 0 };

function pcm(samples) {
  const bytes = Buffer.alloc(samples.length * 4);
  samples.forEach((value, i) => bytes.writeInt32LE(value, i * 4));
  return bytes;
}

// Build miniSEED 3 fixtures with independently chosen timing, payload and CRC-32C.
function record(sid, second, samples, {
  rate = 1, nanos = 0, encoding = 3, extra = '', payload = pcm(samples), count = samples.length,
  year = 2024, day = 1, hour = 0, minute = 0,
} = {}) {
  const header = Buffer.alloc(40);
  header.write('MS');
  header[2] = 3;
  header.writeUInt32LE(nanos, 4);
  header.writeUInt16LE(year, 8);
  header.writeUInt16LE(day, 10);
  header[12] = hour;
  header[13] = minute;
  header[14] = second;
  header[15] = encoding;
  header.writeDoubleLE(rate, 16);
  header.writeUInt32LE(count, 24);
  header[33] = sid.length;
  const extraBytes = Buffer.from(extra);
  header.writeUInt16LE(extraBytes.length, 34);
  header.writeUInt32LE(payload.length, 36);
  const bytes = Buffer.concat([header, Buffer.from(sid), extraBytes, payload]);
  let crc = -1;
  for (const byte of bytes) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0x82f63b78 : 0);
  }
  bytes.writeUInt32LE((~crc) >>> 0, 28);
  return bytes;
}

async function cli(args, stdin = [], output = []) {
  const stdout = new Writable({
    write(chunk, _, done) { output.push(Buffer.from(chunk)); done(); },
  });
  await runCli(args, { stdin, stdout });
  return Buffer.concat(output);
}

function lines(bytes) {
  return bytes.length ? bytes.toString().trimEnd().split('\n').map(line => JSON.parse(line)) : [];
}

test('extended decode preserves float64 bits, widens integers and rejects implicit rounding', async () => {
  const bits = Buffer.alloc(24);
  [0x8000000000000000n, 0x7ff8000000012345n, 0x0000000000000001n].forEach((word, i) => bits.writeBigUInt64LE(word, i * 8));
  const floating = record(east, 2, [], { encoding: 5, count: 3, payload: bits });
  const pcmRecord = record(north, 0, [-2147483648, 2147483647]);
  assert.deepEqual(await cli(['decode', '--format', 'f64le'], [floating]), bits);
  const mixed = await cli(['decode', '--format=f64le', '--until', utc('04')], [pcmRecord, floating]);
  assert.deepEqual([mixed.readDoubleLE(0), mixed.readDoubleLE(8)], [-2147483648, 2147483647]);
  assert.deepEqual(mixed.subarray(16), bits.subarray(0, 16));
  assert.deepEqual(await cli(['decode', '--format=i32le'], [pcmRecord]), pcm([-2147483648, 2147483647]));
  await assert.rejects(cli(['decode'], [floating]), /encoding|integer/i);
  await assert.rejects(cli(['decode', '--format=f32le']), /--format/);
});

test('CSV exports source IDs and absolute nanosecond timestamps across leap labels and quoted fields', async () => {
  const sid = 'laboratory,"sensor"';
  const bits = Buffer.alloc(32);
  [-0, Infinity, -Infinity, NaN].forEach((v, i) => bits.writeDoubleLE(v, i * 8));
  const leap = record(sid, 60, [], { nanos: 750000000, rate: 4, encoding: 5, count: 4, payload: bits });
  const head = 'source_id,time_utc,value\r\n';
  const expected = head + [
    '"laboratory,""sensor""",2024-01-01T00:00:60.750000000Z,-0',
    '"laboratory,""sensor""",2024-01-01T00:01:00.000000000Z,Infinity',
    '"laboratory,""sensor""",2024-01-01T00:01:00.250000000Z,-Infinity',
    '"laboratory,""sensor""",2024-01-01T00:01:00.500000000Z,NaN',
  ].join('\r\n') + '\r\n';
  assert.equal((await cli(['decode', '--format=csv'], [leap])).toString(), expected);
  assert.equal((await cli(['decode', '--format=csv', '--sid', north], [leap])).toString(), head);
  assert.equal((await cli(['decode', '--format=csv'], [record(east, 0, [5], { rate: 0 })])).toString(), head + east + ',2024-01-01T00:00:00.000000000Z,5\r\n');
  await assert.rejects(cli(['decode', '--format=csv'], [record(east, 0, [1, 2], { rate: 0 })]), /byte 0:.*rate/i);
});

test('preserving encoding is an exact one-record migration and rejects incompatible options', async () => {
  const bits = Buffer.from('000080ff0100a07f', 'hex');
  const fp = record(east, 0, [], { encoding: 4, count: 2, payload: bits, extra: '{  "x":1 }' });
  assert.deepEqual(await cli(['repack', '--encoding=preserve'], [fp]), fp);
  await assert.rejects(cli(['repack', '--encoding=preserve', '--frames=63']), /--frames/);
  await assert.rejects(cli(['encode', '--sid', east, '--start', utc('00'), '--rate=1', '--encoding=preserve']), /--encoding/);
  await assert.rejects(cli(['repack', '--format=csv']), /--format/);
});

test('select streams original legacy, opaque and metadata records with exact source matching', async () => {
  const legacy = Buffer.from((await readFile(path.join(__dirname, 'data', 'station.mseed'))).subarray(0, 512));
  legacy.writeUInt16BE(4242, 56); // Unmapped legacy timing blockette.
  const opaque = record(east, 1, [], { encoding: 100, count: 7, payload: Buffer.of(0xff, 0, 7) });
  const unknownCount = record(other, 2, [], { encoding: 100, payload: Buffer.of(0xaa) });
  const annotation = record(east, 3, [], { encoding: 0, rate: 0, extra: '{ "Note": "停電" }' });
  const mixed = [opaque, unknownCount, legacy, annotation];
  assert.deepEqual(await cli(['select'], mixed), Buffer.concat(mixed));
  const output = [];
  async function* pipe() {
    yield opaque.subarray(0, 35);
    yield opaque.subarray(35);
    assert.deepEqual(Buffer.concat(output), opaque);
    yield Buffer.concat([unknownCount, legacy, annotation]);
  }
  assert.deepEqual(await cli(['select', '--sid', 'FDSN:IU_ANMO_00_B_H_Z', '--sid', east, '--sid', east], pipe(), output),
    Buffer.concat([opaque, legacy, annotation]));
  assert.equal((await cli(['select', '--sid', east.slice(0, -1)], mixed)).length, 0);
});

test('half-open UTC windows clip samples and copy complete records in input order', async () => {
  const a = record(east, 0, [10, 11, 12, 13], { rate: 3 });
  const b = record(north, 0, [20, 21, 22], { nanos: 500000000, rate: -0.25 });
  const c = record(east, 4, [30]);
  const mixed = [b, c, a];
  const bounds = ['--from', utc('00.666666667'), '--until', utc('01')];
  assert.deepEqual(await cli(['decode', ...bounds], mixed), pcm([21, 12]));
  assert.deepEqual(await cli(['decode', '--sid', east, ...bounds], mixed), pcm([12]));
  assert.deepEqual(await cli(['select', ...bounds], mixed), Buffer.concat([b, a]));
  assert.deepEqual(await cli(['decode', '--until', utc('00.333333333')], mixed), pcm([10]));
  assert.deepEqual(await cli(['decode', '--from', utc('01')], mixed), pcm([22, 30, 13]));
  assert.deepEqual(await cli(['select', '--from', utc('04')], mixed), c);
  assert.deepEqual(await cli(['select', '--until', utc('00.333333333')], mixed), a);
  const betweenSamples = ['--from', utc('00.333333334'), '--until', utc('00.666666667')];
  assert.equal((await cli(['select', ...betweenSamples], [a])).length, 0);
  assert.equal((await cli(['decode', ...betweenSamples], [a])).length, 0);
});

test('a known first sample determines raw record selection even when its rate is absent', async () => {
  const unknownRate = record(east, 2, [10, 11], { rate: 0 });
  const future = record(east, 3, [99], { year: 12000 });
  const bounds = ['--from', utc('02'), '--until', utc('03')];
  assert.deepEqual(await cli(['select', '--sid', east, ...bounds], [future, unknownRate]), unknownRate);
  assert.equal((await cli(['decode', '--until', utc('03')], [future])).length, 0);
  await assert.rejects(cli(['select', '--from', utc('03')], [unknownRate]), /rate/);
  await assert.rejects(cli(['decode', ...bounds], [unknownRate]), /rate/);
});

test('metadata uses its UTC start and opaque waveforms can be selected by time', async () => {
  const before = record(north, 1, [], { encoding: 0, rate: 0, nanos: 999999999 });
  const atStart = record(north, 2, [], { encoding: 0, rate: 0, extra: '{"loss":true}' });
  const atEnd = record(north, 3, [], { encoding: 0, rate: 0 });
  const opaque = record(east, 1, [], { encoding: 100, count: 3, payload: Buffer.of(0xf0) });
  const bounds = ['--from', utc('02'), '--until', utc('03')];
  assert.deepEqual(await cli(['select', ...bounds], [before, atStart, opaque, atEnd]), Buffer.concat([atStart, opaque]));
  assert.equal((await cli(['decode', ...bounds], [before, atStart, atEnd])).length, 0);
  await assert.rejects(cli(['decode', ...bounds], [before, opaque]), new RegExp(`byte ${before.length}:.*encoding 100`, 'i'));
});

test('a one-sample legacy window honors the microsecond correction and verifies the complete Steim record', async () => {
  const legacy = Buffer.from((await readFile(path.join(__dirname, 'data', 'station.mseed'))).subarray(0, 512));
  const bounds = ['--from=2010-02-27T06:30:00.019538000Z', '--until=2010-02-27T06:30:00.019538001Z'];
  assert.deepEqual(await cli(['decode', ...bounds], [legacy]), pcm([-47237]));
  assert.deepEqual(await cli(['select', ...bounds], [legacy]), legacy);
  legacy[legacy.readUInt16BE(44) + 11] ^= 1; // Damage Xn while keeping the header and first sample intact.
  await assert.rejects(cli(['decode', ...bounds], [legacy]), /byte 0:.*Xn/i);
  for (const format of ['f64le', 'csv']) {
    await assert.rejects(cli(['decode', '--format', format, ...bounds], [legacy]), /byte 0:.*Xn/i);
  }
  await assert.rejects(cli(['repack', '--encoding=preserve'], [legacy]), /byte 0:.*Xn/i);
  assert.deepEqual(await cli(['select', ...bounds], [legacy]), legacy);
  assert.equal((await cli(['decode', '--until=2010-02-27T06:30:00.019538Z'], [legacy])).length, 0);
});

test('bounded queries report unknown timing only when a record can affect the result', async () => {
  const one = record(east, 2, [17], { rate: 0 });
  const noRate = record(other, 1, [18, 19], { rate: 0 });
  const noCount = record(other, 2, [], { encoding: 100, payload: Buffer.of(0xaa) });
  const bounds = ['--from', utc('02'), '--until', utc('03')];
  for (const [command, expected] of [['select', one], ['decode', pcm([17])]]) {
    assert.deepEqual(await cli([command, ...bounds, '--sid', east], [noRate, noCount, one]), expected);
    for (const unknown of [noRate, noCount]) {
      await assert.rejects(cli([command, ...bounds], [one, unknown]), new RegExp(`byte ${one.length}:.*(?:rate|count)`, 'i'));
      assert.equal((await cli([command, '--until', utc('01')], [unknown])).length, 0);
      assert.equal((await cli([command, '--from', utc('03'), '--until', utc('03')], [unknown])).length, 0);
    }
  }
});

test('window bounds validate calendar precision, ordering and option ownership even on empty input', async () => {
  for (const command of ['decode', 'select']) {
    const a = record(east, 0, [1]);
    assert.equal((await cli([command, '--from', utc('00'), '--until', utc('00.000000000')], [a])).length, 0);
    await assert.rejects(cli([command, '--from', utc('00.000000002'), '--until', utc('00.000000001')]), /from.*until|until.*from/i);
    for (const option of ['--from', '--until']) {
      for (const value of ['2023-02-29T00:00:00Z', '0000-01-01T00:00:00Z', '2024-01-01T00:00:00+00:00', utc('00.1234567890')]) {
        await assert.rejects(cli([command, option, value]), new RegExp(option));
      }
      await assert.rejects(cli([command, option]), new RegExp(option));
      await assert.rejects(cli([command, option, utc('00'), option, utc('01')]), new RegExp(option));
    }
    assert.equal((await cli([command, '--from=2024-02-29T23:59:60.999999999Z', '--until=2024-03-01T00:00:00Z'])).length, 0);
  }
  for (const command of ['encode', 'inspect', 'timeline', 'repack', 'availability']) {
    await assert.rejects(cli([command, '--from', utc('00')]), /--from/);
  }
  for (const invalid of ['', '-1', '1.5', '1e3', '9007199254740992']) {
    await assert.rejects(cli(['availability', `--tolerance-ns=${invalid}`]), /--tolerance-ns/);
  }
  assert.deepEqual(lines(await cli(['availability', '--tolerance-ns=9007199254740991'])), [emptyReport]);
});

test('unselected corrupt records still fail with the input offset and roll back a named destination', async t => {
  const first = record(east, 0, [42]);
  const bad = record(other, 5, [43]);
  bad[bad.length - 1] ^= 1;
  const crcAtOffset = new RegExp(`byte ${first.length}:.*(?:CRC|checksum)`, 'i');
  const dir = await mkdtemp(path.join(os.tmpdir(), 'steimpack-archive-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const dest = path.join(dir, 'previous');
  await writeFile(dest, 'keep me');
  for (const args of [['select'], ['select', '--sid', east], ['availability', '--sid', east], ['select', '--until', utc('01')],
    ['decode', '--until', utc('01')], ['decode', '--format=f64le', '--sid', east], ['decode', '--format=csv', '--sid', east],
    ['repack', '--encoding=preserve', '--sid', east]]) {
    await assert.rejects(cli([...args, '-o', dest], [first, bad]), crcAtOffset);
    assert.equal(await readFile(dest, 'utf8'), 'keep me');
  }
  const opaque = record(east, 2, [], { encoding: 100, count: 2, payload: Buffer.of(7, 9) });
  for (const args of [['decode', '--format=f64le'], ['decode', '--format=csv'], ['repack', '--encoding=preserve']]) {
    await assert.rejects(cli([...args, '-o', dest], [first, opaque]), new RegExp(`byte ${first.length}:.*encoding 100`, 'i'));
    assert.equal(await readFile(dest, 'utf8'), 'keep me');
  }
  for (const command of ['select', 'availability']) {
    await assert.rejects(cli([command, '--sid', east], [first, record(other, 61, [1])]), new RegExp(`byte ${first.length}:.*UTC`, 'i'));
    await assert.rejects(cli([command, '--sid', east], [first, bad.subarray(0, -1)]), new RegExp(`byte ${first.length}:.*truncated`, 'i'));
  }
  assert.deepEqual(await readdir(dir), ['previous']);
});

test('availability waits for late data, merges each source in UTC order and counts actual coverage once', async () => {
  const late = record(east, 3, [1, 2]);
  const early = record(east, 0, [3, 4]);
  const fill = record(east, 2, [5]);
  const nearly = record(east, 5, [6], { nanos: 3 });
  const separate = record(east, 8, [7]);
  const opaque = record(north, 3, [], { encoding: 100, count: 2, rate: -0.25, payload: Buffer.of(1) });
  const annotation = record(north, 1, [], { encoding: 0, rate: 0 });
  const unknown = record(other, 6, [8], { rate: 0 });
  const archive = [opaque, separate, late, annotation, early, unknown, nearly, early, fill];
  const output = [];
  async function* pipe() {
    for (const bytes of archive) {
      yield bytes;
      assert.ok(lines(Buffer.concat(output)).every(row => row.kind === 'unassessed'));
    }
  }
  const [diagnostic, ...reports] = lines(await cli(['availability', '--tolerance-ns=3'], pipe(), output));
  assert.deepEqual([diagnostic.kind, diagnostic.sourceId, diagnostic.start, diagnostic.offset],
    ['unassessed', other, utc('06.000000000'), opaque.length + separate.length + late.length + annotation.length + early.length]);
  assert.match(diagnostic.reason, /rate/i);
  const eastSpans = [
    { kind: 'span', sourceId: east, start: utc('00.000000000'), endExclusive: utc('06.000000003'), coveredNs: '6000000000', bridgedNs: '3' },
    { kind: 'span', sourceId: east, start: utc('08.000000000'), endExclusive: utc('09.000000000'), coveredNs: '1000000000', bridgedNs: '0' },
  ];
  assert.deepEqual(reports, [...eastSpans,
    { kind: 'span', sourceId: north, start: utc('03.000000000'), endExclusive: utc('03.500000000'), coveredNs: '500000000', bridgedNs: '0' },
    { kind: 'summary', records: 9, coveredSources: 2, spans: 3, unassessed: 1 },
  ]);
  const filtered = lines(await cli(['availability', '--sid', east, '--sid', east, '--tolerance-ns=3'], archive));
  assert.deepEqual(filtered, [...eastSpans, { kind: 'summary', records: 6, coveredSources: 1, spans: 2, unassessed: 0 }]);
  assert.deepEqual(lines(await cli(['availability', '--sid', east.slice(0, -1)], archive)), [emptyReport]);
});

test('final coverage resolves calendar-edge intervals after all leap labels arrive', async () => {
  const last = { year: 9999, day: 365, hour: 23, minute: 59 };
  const start = '9999-12-31T23:59:59.000000000Z';
  const wave = record(east, 59, [42], last);
  const marker = sid => record(sid, 60, [], { ...last, rate: 0, encoding: 0 });
  const span = { kind: 'span', sourceId: east, start, endExclusive: '9999-12-31T23:59:60.000000000Z',
    coveredNs: '1000000000', bridgedNs: '0' };
  for (const archive of [[wave, marker(east)], [marker(east), wave]]) {
    assert.deepEqual(lines(await cli(['availability'], archive)), [span,
      { kind: 'summary', records: 2, coveredSources: 1, spans: 1, unassessed: 0 }]);
  }
  const unrelated = marker(north);
  const [error, summary] = lines(await cli(['availability'], [unrelated, wave]));
  assert.deepEqual([error.kind, error.sourceId, error.start, error.offset], ['unassessed', east, start, unrelated.length]);
  assert.deepEqual(summary, { kind: 'summary', records: 2, coveredSources: 0, spans: 0, unassessed: 1 });
});
