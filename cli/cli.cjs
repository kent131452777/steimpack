'use strict';

const { randomUUID } = require('node:crypto');
const { createReadStream } = require('node:fs');
const fs = require('node:fs/promises');
const { endianness } = require('node:os');
const path = require('node:path');
const { finished } = require('node:stream/promises');
const { parseArgs } = require('node:util');

const RECORD_LIMIT = 16 * 1024 * 1024;
const LITTLE_ENDIAN = endianness() === 'LE';
const HELP = `Usage: steimpack COMMAND [INPUT [OUTPUT]] [options]

  inspect       Print one JSON object per miniSEED record, including byte offset and UTC start
  timeline      Print per-source gaps, overlaps, rate changes and unassessed records as JSON Lines
  availability  Print final per-source time spans as JSON Lines
  select        Copy complete matching miniSEED records byte-for-byte in input order
  decode        Export matching samples as i32le, f64le or timestamped CSV
  encode        Encode signed little-endian 32-bit samples as miniSEED 3
  repack        Convert each input record to one or more miniSEED 3 records

  -o, --output PATH     Write to PATH. Omitted paths and - use standard input or output.
  --sid ID              Set the encode source ID or select an exact input ID (repeatable on reads)
  --start TIMESTAMP     UTC start in years 0001..9999, e.g. 2024-02-29T23:59:59.123456789Z
  --from TIMESTAMP      Inclusive UTC sample time for select and decode (same format as --start)
  --until TIMESTAMP     Exclusive UTC sample time for select and decode (same format as --start)
  --rate HZ             Positive sample rate for encode
  --format FORMAT       Decode output: i32le (default), f64le or csv
  --encoding FORMAT     steim1 or steim2 (default), or preserve for one-to-one numeric repacking
  --frames N            Maximum 64-byte frames per output record, 1..65536 (default 63)
  --tolerance-ns N      Ignore timeline deviations or bridge availability gaps up to N ns (default 0)
  -h, --help            Show this help

Encode requires --sid (e.g. FDSN:XX_TEST__B_H_Z), --start and --rate. Empty sample input produces an empty stream.
Decode clips the samples to the requested window. Select copies the entire record when any sample
falls inside the window. For a header-only record, select tests its UTC start. Either bound may be omitted.
Timeline compares records in input order within each source. Each event includes the record's UTC start
and input byte offset. The last line summarizes the selected records.
Availability merges coverage after the last record and sorts spans by source ID and start. Each span
reports coveredNs and bridgedNs as decimal strings. A summary follows the final span.
CSV columns are source_id,time_utc,value. Floating-point inputs work with f64le and csv.
Repack with --encoding preserve keeps the waveform encoding and record boundaries. For Steim
recompression, FDSN.Sequence stays on the first
fragment and FDSN.DataQuality and FDSN.Time.Quality follow each fragment. Other extra
headers require a single output record. Unmapped legacy blockettes prevent repacking.
`;

function monthLengths(year) {
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
}

function parseStart(value, option) {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?Z$/.exec(value);
  if (!match) throw new Error(`${option} needs a UTC timestamp such as 2024-02-29T23:59:59.123456789Z`);
  const [year, month, date, hour, minute, second] = match.slice(1, 7).map(Number);
  const months = monthLengths(year);
  if (year < 1 || month < 1 || month > 12 || date < 1 || date > months[month - 1] || hour > 23 || minute > 59 || second > 60) {
    throw new Error(`invalid calendar date or time in ${option} ${value}`);
  }
  const day = date + months.slice(0, month - 1).reduce((sum, days) => sum + days, 0);
  return { year, day, hour, minute, second, nanosecond: Number((match[7] || '').padEnd(9, '0')) };
}

function formatStart(header) {
  const months = monthLengths(header.year);
  let day = header.day;
  let month = 0;
  while (day > months[month]) {
    day -= months[month];
    month++;
  }
  const two = value => String(value).padStart(2, '0');
  const year = header.year < 10000 ? String(header.year).padStart(4, '0') : `+${String(header.year).padStart(6, '0')}`;
  return `${year}-${two(month + 1)}-${two(day)}T${two(header.hour)}:${two(header.minute)}:${two(header.second)}.${String(header.nanosecond).padStart(9, '0')}Z`;
}

function optionsFor(argv, core) {
  const [command, ...args] = argv;
  if (!command || command === '--help' || command === '-h') return { help: true };
  if (!['inspect', 'timeline', 'availability', 'select', 'decode', 'encode', 'repack'].includes(command)) throw new Error(`unknown command ${command} (see --help)`);
  const options = {
    help: { type: 'boolean', short: 'h' },
    output: { type: 'string', short: 'o' },
    sid: { type: 'string', multiple: command !== 'encode' },
  };
  if (command === 'encode' || command === 'repack') {
    options.encoding = { type: 'string', default: 'steim2' };
    options.frames = { type: 'string' };
  }
  if (command === 'decode') options.format = { type: 'string', default: 'i32le' };
  if (command === 'encode') {
    for (const key of ['start', 'rate']) options[key] = { type: 'string' };
  }
  if (command === 'decode' || command === 'select') {
    for (const key of ['from', 'until']) options[key] = { type: 'string', multiple: true };
  }
  if (command === 'timeline' || command === 'availability') options['tolerance-ns'] = { type: 'string', default: '0' };
  const { values, positionals } = parseArgs({ args, options, allowPositionals: true });
  if (values.help) return { help: true };
  if (positionals.length > 2) throw new Error('expected at most an input and an output path');
  if (positionals.length === 2 && values.output !== undefined) throw new Error('output path specified twice');
  const parsed = { command, input: positionals[0] ?? '-', output: values.output ?? positionals[1] ?? '-' };
  const sourceIds = command === 'encode' ? [values.sid] : values.sid ?? [];
  if (sourceIds.some(id => typeof id !== 'string' || !/^[\x20-\x7e]{1,255}$/.test(id))) {
    throw new Error('--sid requires 1 to 255 printable ASCII bytes');
  }
  if (command !== 'encode' && sourceIds.length) parsed.sourceIds = new Set(sourceIds);
  if (command === 'decode') {
    if (!['i32le', 'f64le', 'csv'].includes(values.format)) throw new Error('--format must be i32le, f64le or csv');
    parsed.format = values.format;
  }
  if (values.from || values.until || (command === 'select' && !parsed.sourceIds) ||
      (command === 'decode' && parsed.format !== 'i32le')) {
    const bound = key => {
      if (!values[key]) return '';
      if (values[key].length !== 1) throw new Error(`--${key} specified more than once`);
      return JSON.stringify(parseStart(values[key][0], `--${key}`));
    };
    const from = bound('from');
    const until = bound('until');
    try {
      parsed.window = core.createWindow(from, until);
    } catch (error) {
      throw new Error(`invalid --from/--until window: ${error.message}`, { cause: error });
    }
  }
  if (values['tolerance-ns'] !== undefined) {
    const text = values['tolerance-ns'];
    parsed.toleranceNs = Number(text);
    if (!/^\d+$/.test(text) || !Number.isSafeInteger(parsed.toleranceNs)) {
      throw new Error('--tolerance-ns requires a nonnegative safe integer');
    }
  }
  if (command === 'repack' && values.encoding === 'preserve') {
    if (values.frames !== undefined) throw new Error('--frames cannot change record boundaries with --encoding preserve');
    parsed.preserve = true;
  } else if (values.encoding !== undefined) {
    if (values.encoding !== 'steim1' && values.encoding !== 'steim2') {
      throw new Error(command === 'repack' ? '--encoding must be steim1, steim2 or preserve' : '--encoding must be steim1 or steim2');
    }
    parsed.encoding = values.encoding === 'steim1' ? 10 : 11;
    const frames = values.frames ?? '63';
    parsed.frames = Number(frames);
    if (!/^\d+$/.test(frames) || parsed.frames < 1 || parsed.frames > 65536) throw new Error('--frames must be an integer from 1 to 65536');
  }
  if (command === 'encode') {
    const start = parseStart(values.start, '--start');
    const rate = Number(values.rate);
    if (!Number.isFinite(rate) || rate <= 0) throw new Error('--rate requires a positive finite sample rate in Hz');
    parsed.header = JSON.stringify({ version: 3, encoding: parsed.encoding, sampleCount: 0, sourceId: values.sid,
      ...start, sampleRate: rate, flags: 0, publicationVersion: 0, extraHeaders: '' });
  }
  return parsed;
}

function recordError(offset, error) {
  return new Error(`record at byte ${offset}: ${error?.message || String(error)}`, { cause: error });
}

async function* readRecords(chunks, recordLength) {
  let buffer = Buffer.alloc(0);
  let start = 0;
  let end = 0;
  let offset = 0;
  let length = 0;
  for await (const chunk of chunks) {
    let pos = 0;
    while (pos < chunk.length) {
      const pending = end - start;
      const take = Math.min(RECORD_LIMIT - pending, chunk.length - pos);
      if (end + take > buffer.length) {
        const needed = pending + take;
        const next = needed > buffer.length
          ? Buffer.allocUnsafe(Math.min(RECORD_LIMIT, Math.max(256, needed, buffer.length * 2))) : buffer;
        buffer.copy(next, 0, start, end);
        buffer = next;
        start = 0;
        end = pending;
      }
      buffer.set(chunk.subarray(pos, pos + take), end);
      end += take;
      pos += take;
      while (start < end) {
        if (!length) {
          try {
            length = recordLength(buffer.subarray(start, end));
          } catch (error) { throw recordError(offset, error); }
          if (!Number.isInteger(length) || length < 0) throw recordError(offset, 'invalid record length');
          if (length > RECORD_LIMIT || (!length && end - start === RECORD_LIMIT)) throw recordError(offset, 'record exceeds 16 MiB');
        }
        if (!length || length > end - start) break;
        yield { offset, bytes: Buffer.from(buffer.subarray(start, start + length)) };
        start += length;
        offset += length;
        length = 0;
      }
      if (start === end) start = end = 0;
    }
  }
  if (end !== start) {
    const expected = length ? ` of ${length} bytes` : ' bytes of an incomplete header';
    throw recordError(offset, `truncated input, received ${end - start}${expected}`);
  }
}

function samplesFromLE(bytes) {
  const n = bytes.length / 4;
  if (LITTLE_ENDIAN && bytes.byteOffset % 4 === 0) return new Int32Array(bytes.buffer, bytes.byteOffset, n);
  const samples = new Int32Array(n);
  for (let i = 0; i < n; i++) samples[i] = bytes.readInt32LE(i * 4);
  return samples;
}

function* samplesToLE(samples) {
  for (let i = 0; i < samples.length; i += 16384) {
    const n = Math.min(16384, samples.length - i);
    if (LITTLE_ENDIAN && samples instanceof Int32Array) {
      yield Buffer.from(samples.buffer, samples.byteOffset + 4 * i, 4 * n);
    } else {
      const bytes = Buffer.allocUnsafe(4 * n);
      for (let j = 0; j < n; j++) bytes.writeInt32LE(samples[i + j], j * 4);
      yield bytes;
    }
  }
}

function continuationHeader(base, header) {
  const extras = JSON.parse(header.extraHeaders);
  const hasOnly = (value, keys) => value !== null && typeof value === 'object' && !Array.isArray(value) && Object.keys(value).every(key => keys.includes(key));
  const fdsn = extras.FDSN === undefined ? {} : extras.FDSN;
  const time = fdsn?.Time === undefined ? {} : fdsn.Time;
  if (!hasOnly(extras, ['FDSN']) || !hasOnly(fdsn, ['Sequence', 'DataQuality', 'Time']) || !hasOnly(time, ['Quality']) ||
      ('Sequence' in fdsn && !Number.isSafeInteger(fdsn.Sequence)) || ('DataQuality' in fdsn && typeof fdsn.DataQuality !== 'string') ||
      ('Quality' in time && !Number.isSafeInteger(time.Quality))) {
    throw new Error('cannot split a record with unsupported extra headers');
  }
  if (!('Sequence' in fdsn)) return base;
  const { Sequence, ...repeated } = fdsn;
  const extraHeaders = Object.keys(repeated).length ? JSON.stringify({ FDSN: repeated }) : '';
  return JSON.stringify({ ...header, extraHeaders });
}

function* packSamples(samples, options, core, base, total, holdTail, metadata) {
  let i = 0;
  let continuation = base;
  while (i < samples.length) {
    const offset = total + i;
    if (!Number.isSafeInteger(offset)) throw new Error('sample offset exceeds the exact integer range');
    const header = offset === 0 ? base : core.advanceHeader(continuation, offset);
    const bytes = core.pack(samples, i, options.frames, options.encoding, header);
    const n = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(24, true);
    if (n === 0 || n > samples.length - i) throw new Error('encoder returned an invalid sample count');
    if (metadata?.extraHeaders && i === 0 && n < samples.length) {
      core.checkSplitExtras(metadata.extraHeaders);
      continuation = continuationHeader(base, metadata);
    }
    // A partially filled final record may absorb samples from the next input block.
    if (holdTail && i > 0 && i + n === samples.length) break;
    yield bytes;
    i += n;
  }
  return i;
}

async function* encode(input, options, core) {
  // Each frame has 15 data words, with two words reserved for X0 and Xn in frame one.
  const capacity = (15 * options.frames - 2) * (options.encoding === 10 ? 4 : 7);
  const window = Buffer.allocUnsafe(capacity * 4);
  let used = 0;
  let total = 0;
  for await (const chunk of input) {
    let pos = 0;
    while (pos < chunk.length) {
      const n = Math.min(window.length - used, chunk.length - pos);
      window.set(chunk.subarray(pos, pos + n), used);
      used += n;
      pos += n;
      if (used === window.length) {
        const consumed = yield* packSamples(samplesFromLE(window), options, core, options.header, total, true);
        window.copyWithin(0, consumed * 4, used);
        used -= consumed * 4;
        total += consumed;
      }
    }
  }
  const tail = used % 4;
  if (tail) throw new Error(`partial signed int32 at byte ${total * 4 + used - tail}: ${tail} trailing byte(s)`);
  yield* packSamples(samplesFromLE(window.subarray(0, used)), options, core, options.header, total, false);
}

async function* recordsWithHeaders(records, sourceIds, core) {
  for await (const { bytes, offset } of records) {
    let base, header;
    try {
      base = core.headerJson(bytes);
      header = JSON.parse(base);
    } catch (error) { throw recordError(offset, error); }
    if (!sourceIds || sourceIds.has(header.sourceId)) yield { bytes, offset, base, header };
  }
}

async function* timeline(records, toleranceNs, core) {
  const tracker = core.createTimeline(toleranceNs);
  const summary = { kind: 'summary', records: 0, gaps: 0, overlaps: 0, rateChanges: 0, unassessed: 0 };
  const counters = { gap: 'gaps', overlap: 'overlaps', rate_change: 'rateChanges', unassessed: 'unassessed' };
  for await (const { bytes, offset, header } of records) {
    try {
      const events = JSON.parse(core.timelineStep(tracker, bytes));
      summary.records++;
      if (events.length === 0) continue;
      const start = formatStart(header ?? JSON.parse(core.headerJson(bytes)));
      for (const event of events) {
        summary[counters[event.kind]]++;
        yield `${JSON.stringify({ ...event, offset, start })}\n`;
      }
    } catch (error) { throw recordError(offset, error); }
  }
  yield `${JSON.stringify(summary)}\n`;
}

async function* availability(records, toleranceNs, core) {
  const state = core.createAvailability(toleranceNs);
  const summary = { kind: 'summary', records: 0, coveredSources: 0, spans: 0, unassessed: 0 };
  for await (const { bytes, offset, header } of records) {
    try {
      const diagnostic = core.availabilityStepAt(state, bytes, offset);
      summary.records++;
      if (diagnostic) {
        const start = formatStart(header ?? JSON.parse(core.headerJson(bytes)));
        summary.unassessed++;
        yield `${JSON.stringify({ ...JSON.parse(diagnostic), offset, start })}\n`;
      }
    } catch (error) { throw recordError(offset, error); }
  }
  const cursor = core.availabilityReport(state);
  let lastSource;
  for (let line = core.availabilityReportNext(cursor); line; line = core.availabilityReportNext(cursor)) {
    const { kind, sourceId } = JSON.parse(line);
    if (kind === 'unassessed') {
      summary.unassessed++;
    } else {
      if (sourceId !== lastSource) summary.coveredSources++;
      lastSource = sourceId;
      summary.spans++;
    }
    yield `${line}\n`;
  }
  yield `${JSON.stringify(summary)}\n`;
}

async function* convert(input, options, core) {
  let records = readRecords(input, core.recordLength);
  if (options.sourceIds || options.command === 'inspect' || (options.command === 'repack' && !options.preserve)) {
    records = recordsWithHeaders(records, options.sourceIds, core);
  }
  if (options.command === 'timeline') {
    yield* timeline(records, options.toleranceNs, core);
    return;
  }
  if (options.command === 'availability') {
    yield* availability(records, options.toleranceNs, core);
    return;
  }
  if (options.format === 'csv') yield 'source_id,time_utc,value\r\n';
  for await (const { bytes, offset, base, header } of records) {
    try {
      if (options.command === 'select') {
        if (!options.window || core.windowContainsRecord(options.window, bytes)) yield bytes;
        continue;
      }
      if (options.command === 'decode') {
        if (options.format === 'csv') {
          const cursor = core.csvRows(options.window, bytes);
          for (let chunk = core.csvNext(cursor); chunk; chunk = core.csvNext(cursor)) yield chunk;
        } else if (options.format === 'f64le') {
          yield core.float64Samples(options.window, bytes);
        } else {
          const samples = options.window ? core.windowSamples(options.window, bytes) : core.unpack(bytes);
          yield* samplesToLE(samples);
        }
        continue;
      }
      if (options.command === 'inspect') {
        yield `${JSON.stringify({ offset, length: bytes.length, start: formatStart(header), ...header })}\n`;
        continue;
      }
      if (options.preserve) {
        yield core.migrateRecord(bytes);
        continue;
      }
      if (header.unmappedBlockettes?.length) throw new Error(`unmapped miniSEED 2 blockettes: ${header.unmappedBlockettes.join(', ')}`);
      if (header.version === 3 && header.sampleCount === 0 && bytes.readUInt32LE(36) === 0) {
        yield bytes;
        continue;
      }
      const decoded = core.unpack(bytes);
      const samples = decoded instanceof Int32Array ? decoded : Int32Array.from(decoded);
      if (samples.length === 0) yield core.pack(samples, 0, options.frames, options.encoding, base);
      else yield* packSamples(samples, options, core, base, 0, false, header);
    } catch (error) { throw recordError(offset, error); }
  }
}

async function* fileChunks(filename) {
  const stream = createReadStream(filename);
  try {
    yield* stream;
  } finally {
    stream.destroy();
    await finished(stream).catch(() => {});
  }
}

async function writeFileAtomically(filename, chunks) {
  let target = path.resolve(filename);
  let previous = await fs.lstat(target).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
  if (previous?.isSymbolicLink()) {
    target = await fs.realpath(target);
    previous = await fs.stat(target);
  }
  if (previous && !previous.isFile()) throw new Error(`output must be a regular file: ${filename} (use - for standard output)`);
  const temp = path.join(path.dirname(target), `.steimpack-${randomUUID()}.tmp`);
  const mode = previous ? previous.mode & 0o777 : 0o666;
  const file = await fs.open(temp, 'wx', mode);
  let renamed = false;
  try {
    try {
      for await (const chunk of chunks) await file.writeFile(chunk);
      // POSIX masks the creation mode with umask. Restore the existing file's rwx bits before replacement.
      if (previous && process.platform !== 'win32') await file.chmod(mode);
    } finally {
      await file.close();
    }
    await fs.rename(temp, target);
    renamed = true;
  } finally {
    if (!renamed) await fs.unlink(temp);
  }
}

// A failed Writable can emit its error after its write callback, or suppress both terminal events.
// Share a stateless listener so even a silent sink cannot retain a command's input or output.
function releaseTerminalGuard() {
  this.off('error', releaseTerminalGuard);
  this.off('close', releaseTerminalGuard);
}

async function writeStdout(chunks, stdout) {
  let failure;
  let rejectWrite;
  const onError = error => {
    failure = error;
    rejectWrite?.(error);
  };
  const onClose = () => onError(failure || new Error('standard output closed'));
  stdout.on('error', onError);
  stdout.on('close', onClose);
  try {
    for await (const chunk of chunks) {
      if (failure || !stdout.writable) throw failure || stdout.errored || new Error('standard output is closed');
      await new Promise((resolve, reject) => {
        rejectWrite = reject;
        stdout.write(chunk, error => {
          if (!error) return resolve();
          if (!failure && !stdout.listeners('error').includes(releaseTerminalGuard)) {
            stdout.once('error', releaseTerminalGuard);
            stdout.once('close', releaseTerminalGuard);
          }
          reject(error);
        });
      });
      rejectWrite = undefined;
    }
    if (failure) throw failure;
  } finally {
    stdout.off('error', onError);
    stdout.off('close', onClose);
  }
}

async function runCli(argv, core, io = process) {
  const options = optionsFor(argv, core);
  if (options.help) {
    await writeStdout([HELP], io.stdout);
    return;
  }
  const input = options.input === '-' ? io.stdin : fileChunks(options.input);
  const chunks = options.command === 'encode' ? encode(input, options, core) : convert(input, options, core);
  if (options.output === '-') {
    await writeStdout(chunks, io.stdout);
  } else {
    await writeFileAtomically(options.output, chunks);
  }
}

module.exports = { readRecords, runCli };
