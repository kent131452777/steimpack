'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtemp, readFile, readdir, rm, writeFile } = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { Readable, Writable } = require('node:stream');
const test = require('node:test');
const { setTimeout: delay } = require('node:timers/promises');

const binary = path.resolve(__dirname, '../dist/steimpack.cjs');
const stationFixture = path.join(__dirname, 'data', 'station.mseed');
const metadata = ['--sid', 'FDSN:XX_TEST__B_H_Z', '--rate', '3', '--start', '2024-02-29T23:59:59.999999999Z'];

async function cli(args, chunks = []) {
  const output = [];
  const stdout = new Writable({
    write(bytes, _, done) { output.push(Buffer.from(bytes)); done(); },
  });
  await require(binary).runCli(args, { stdin: Readable.from(chunks), stdout });
  return Buffer.concat(output);
}

function pcm(values) {
  const bytes = Buffer.alloc(values.length * 4);
  values.forEach((value, i) => bytes.writeInt32LE(value, i * 4));
  return bytes;
}

function lines(bytes) {
  return bytes.toString().trimEnd().split('\n').map(line => JSON.parse(line));
}

// Insert extra-header text into a single v3 fixture, then independently recompute its CRC-32C.
function annotate(record, text) {
  assert.equal(record.readUInt16LE(34), 0);
  const offset = 40 + record[33];
  const extra = Buffer.from(text);
  const bytes = Buffer.concat([record.subarray(0, offset), extra, record.subarray(offset)]);
  bytes.writeUInt16LE(extra.length, 34);
  bytes.writeUInt32LE(0, 28);
  let crc = -1;
  for (const byte of bytes) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0x82f63b78 : 0);
  }
  bytes.writeUInt32LE((~crc) >>> 0, 28);
  return bytes;
}

test('Steim-2 record restarts preserve each sample and its rounded nanosecond offset across midnight', async () => {
  const raw = pcm([0, 1073741824, 0, 1073741824]);
  const packed = await cli(['encode', ...metadata, '--frames', '1'], [raw.subarray(0, 3), raw.subarray(3, 9), raw.subarray(9)]);
  const chunks = [...packed].map(byte => Buffer.from([byte]));
  const headers = lines(await cli(['inspect'], chunks));
  assert.deepEqual(headers.map(header => header.start), [
    '2024-02-29T23:59:59.999999999Z', '2024-03-01T00:00:00.333333332Z',
    '2024-03-01T00:00:00.666666666Z', '2024-03-01T00:00:00.999999999Z',
  ]);
  assert.deepEqual(headers.map(header => header.sampleCount), [1, 1, 1, 1]);
  assert.equal(headers[1].offset, headers[0].length);
  assert.equal(headers[3].offset + headers[3].length, packed.length);
  assert.deepEqual(await cli(['decode'], chunks), raw);
});

test('PCM chunk boundaries produce identical Steim-1 records, including both signed extrema', async () => {
  const values = Array.from({ length: 240 }, (_, i) => i - 120);
  values.splice(80, 0, -2147483648, 2147483647);
  const raw = pcm(values);
  const args = ['encode', ...metadata, '--encoding', 'steim1', '--frames', '1'];
  const contiguous = await cli(args, [raw]);
  const fragmented = await cli(args, [...raw].map(n => Buffer.from([n])));
  assert.deepEqual(fragmented, contiguous);
  const headers = lines(await cli(['inspect'], [contiguous]));
  assert.ok(headers.length > 1);
  assert.ok(headers.every(header => header.version === 3 && header.encoding === 10));
  assert.equal(headers.reduce((n, header) => n + header.sampleCount, 0), 242);
  assert.deepEqual(await cli(['decode'], [contiguous]), raw);
});

test('repack changes compression in place and rejects a damaged tail without replacing a destination', async t => {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'steimpack-files-'));
  t.after(() => rm(dir, { recursive: true, force: true, maxRetries: 3, retryDelay: 20 }));
  const source = path.join(dir, 'wave.ms');
  const dest = path.join(dir, 'wave.i32');
  const raw = pcm(Array.from({ length: 191 }, (_, i) => i * (i - 4)));
  await cli(['encode', ...metadata, '-o', source], [raw]);
  await cli(['repack', source, source, '--encoding=steim1', '--frames=1']);
  const headers = lines(await cli(['inspect', source]));
  assert.ok(headers.length > 1);
  assert.ok(headers.every(header => header.encoding === 10 && header.sourceId === 'FDSN:XX_TEST__B_H_Z'));
  await cli(['decode', source, '-o', dest]);
  assert.deepEqual(await readFile(dest), raw);

  const corrupted = await readFile(source);
  corrupted[corrupted.length - 1] ^= 1;
  await writeFile(source, corrupted);
  await writeFile(dest, 'previous destination');
  await assert.rejects(cli(['decode', source, dest]), /CRC|checksum/i);
  assert.equal(await readFile(dest, 'utf8'), 'previous destination');
  const expected = ['wave.i32', 'wave.ms'];
  let names = (await readdir(dir)).sort();
  // Windows can briefly enumerate a deleted temporary file after all handles close.
  if (process.platform === 'win32') {
    for (let retry = 0; retry < 10; retry++) {
      if (names.length <= expected.length || !expected.every(name => names.includes(name))) break;
      await delay(20);
      names = (await readdir(dir)).sort();
    }
  }
  assert.deepEqual(names, expected);
});

test('standalone executable streams standard input and reports malformed input on standard error', () => {
  const raw = pcm([-4, 3, 2]);
  const encoded = spawnSync(process.execPath, [binary, 'encode', ...metadata], { input: raw });
  assert.equal(encoded.status, 0, String(encoded.stderr));
  const decoded = spawnSync(process.execPath, [binary, 'decode', '-', '-'], { input: encoded.stdout });
  assert.equal(decoded.status, 0, String(decoded.stderr));
  assert.deepEqual(decoded.stdout, raw);
  const failed = spawnSync(process.execPath, [binary, 'decode'], { input: Buffer.from('bad') });
  assert.notEqual(failed.status, 0);
  assert.match(String(failed.stderr), /byte 0|header/i);
  assert.equal(failed.stdout.length, 0);
});

test('splitting keeps the original sequence once and retains data and timing quality on each fragment', async () => {
  const record = await cli(['encode', ...metadata, '--encoding=steim1'], [pcm([0, 1073741824])]);
  const extras = '{ "FDSN" : {"Sequence":47,"DataQuality":"Q","Time":{"Quality":88}} }';
  const repacked = await cli(['repack'], [annotate(record, extras)]);
  const headers = lines(await cli(['inspect'], [repacked]));
  assert.equal(headers.length, 2);
  assert.equal(headers[0].extraHeaders, extras);
  assert.deepEqual(JSON.parse(headers[1].extraHeaders), { FDSN: { DataQuality: 'Q', Time: { Quality: 88 } } });
});

test('custom metadata is preserved verbatim in a single output and rejected before a required split', async () => {
  const raw = pcm([0, 1073741824]);
  const record = await cli(['encode', ...metadata, '--encoding=steim1'], [raw]);
  const extras = '{ "Lab": { "Note": "測定" } }';
  const annotated = annotate(record, extras);
  const single = await cli(['repack', '--encoding=steim1'], [annotated]);
  assert.equal(lines(await cli(['inspect'], [single]))[0].extraHeaders, extras);
  const failed = spawnSync(process.execPath, [binary, 'repack'], { input: annotated });
  assert.notEqual(failed.status, 0);
  assert.match(String(failed.stderr), /split.*extra header|extra header.*split/i);
  assert.equal(failed.stdout.length, 0);
});

test('repack refuses malformed or unfamiliar FDSN extra fields when splitting a record', async () => {
  const record = await cli(['encode', ...metadata, '--encoding=steim1'], [pcm([0, 1073741824])]);
  for (const text of ['{"FDSN":null}', '{"FDSN":{"Time":null}}', '{"FDSN":{"Time":{"Correction":1}}}']) {
    await assert.rejects(cli(['repack'], [annotate(record, text)]), /split.*extra header/i);
  }
});

test('duplicate JSON keys survive an unsplit record and prevent ambiguous metadata on a split', async () => {
  const record = await cli(['encode', ...metadata, '--encoding=steim1'], [pcm([0, 1073741824])]);
  for (const extra of ['{"FDSN":{"Event":{}},"FDSN":{"Sequence":19}}', '{"FDSN":{"Time":{"Quality":10,"Quality":20}}}']) {
    const input = annotate(record, extra);
    const preserved = await cli(['repack', '--encoding=steim1'], [input]);
    assert.equal(lines(await cli(['inspect'], [preserved]))[0].extraHeaders, extra);
    await assert.rejects(cli(['repack'], [input]), /duplicate/i);
  }
});

test('a legacy station record with blockette 1000 last decodes and splits at the corrected sample times', async () => {
  const station = await readFile(stationFixture);
  const record = Buffer.from(station.subarray(0, 512));
  // Move the timing blockette before the format blockette and update their big-endian links.
  record.set(station.subarray(56, 64), 48);
  record.set(station.subarray(48, 56), 56);
  record.writeUInt16BE(56, 50);
  record.writeUInt16BE(0, 58);
  const pieces = [...record].map(byte => Buffer.from([byte]));
  const [header] = lines(await cli(['inspect'], pieces));
  assert.equal(header.sourceId, 'FDSN:IU_ANMO_00_B_H_Z');
  assert.equal(header.sampleCount, 419);
  assert.equal(header.start, '2010-02-27T06:30:00.019538000Z');
  const decoded = await cli(['decode'], pieces);
  assert.equal(decoded.length, 419 * 4);
  assert.equal(decoded.readInt32LE(), -47237);
  const packed = await cli(['repack', '--encoding=steim1', '--frames=1'], pieces);
  const result = lines(await cli(['inspect'], [packed]));
  assert.ok(result.length > 1);
  assert.ok(result.every(h => h.version === 3 && h.encoding === 10 && h.sampleRate === 20));
  const deltaNs = result[0].sampleCount * 50_000_000 + 19_538_000;
  assert.equal(result[1].second, Math.floor(deltaNs / 1_000_000_000));
  assert.equal(result[1].nanosecond, deltaNs % 1_000_000_000);
  assert.deepEqual(await cli(['decode'], [packed]), decoded);
});

test('inspect reports an unmapped legacy blockette and repack refuses to discard it', async () => {
  const station = await readFile(stationFixture);
  const record = Buffer.from(station.subarray(0, 512));
  record.writeUInt16BE(4242, 56);
  const [header] = lines(await cli(['inspect'], [record]));
  assert.deepEqual(header.unmappedBlockettes, [4242]);
  await assert.rejects(cli(['repack'], [record]), /unmapped.*4242/i);
});

test('a CRC-checked header-only record with non-ASCII annotations survives repack byte-for-byte', async () => {
  const record = await cli(['encode', ...metadata], [pcm([123])]);
  const header = Buffer.from(record.subarray(0, 40 + record[33]));
  header.fill(0, 15, 32); // encoding, sample rate, sample count and CRC
  header.writeUInt32LE(0, 36);
  const empty = annotate(header, '{ "Note": "停電" }');
  assert.deepEqual(await cli(['repack'], [empty]), empty);
  assert.equal((await cli(['decode'], [empty])).length, 0);
  empty[empty.length - 1] ^= 1;
  await assert.rejects(cli(['repack'], [empty]), /CRC/i);
});
