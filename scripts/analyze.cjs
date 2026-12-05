const fs = require('node:fs');
const { spawn } = require('node:child_process');
const path = require('node:path');

const RATE = 16000;
const BLOCK = 1600;
const round = (value, digits = 2) => Number(value.toFixed(digits));
const db = rms => round(20 * Math.log10(Math.max(rms, 0.000001)));

async function analyze(file, start, duration) {
  const child = spawn('ffmpeg', [
    '-nostdin', '-v', 'error', '-protocol_whitelist', 'file,pipe', '-ss', String(start), '-i', file,
    '-t', String(duration), '-map', '0:a:0', '-ac', '1', '-ar', String(RATE),
    '-f', 's16le', 'pipe:1'
  ], { windowsHide: true });
  const finished = new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('close', resolve);
  });
  finished.catch(() => {});
  let errors = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', chunk => { errors += chunk; });
  let pending = Buffer.alloc(0);
  const frames = [];
  function measure(buffer) {
    const count = buffer.length / 2;
    if (!count) return;
    let squared = 0, differences = 0, previous = 0;
    for (let i = 0; i < count; i++) {
      const sample = buffer.readInt16LE(i * 2) / 32768;
      squared += sample * sample;
      if (i) differences += (sample - previous) ** 2;
      previous = sample;
    }
    frames.push({ count, squared, differences });
  }
  for await (const chunk of child.stdout) {
    pending = Buffer.concat([pending, chunk]);
    let offset = 0;
    while (pending.length - offset >= BLOCK * 2) {
      measure(pending.subarray(offset, offset + BLOCK * 2));
      offset += BLOCK * 2;
    }
    pending = pending.subarray(offset);
  }
  if (await finished) throw new Error(errors.trim() || 'FFmpeg decoding failed');
  measure(pending);
  if (!frames.length) throw new Error('No audio samples in the requested interval');

  const summarize = (group, index) => {
    const count = group.reduce((sum, frame) => sum + frame.count, 0);
    const energy = group.reduce((sum, frame) => sum + frame.squared, 0);
    const differences = group.reduce((sum, frame) => sum + frame.differences, 0);
    return {
      start_s: round(start + index / 10, 4),
      end_s: round(start + index / 10 + count / RATE, 4),
      rms_dbfs: db(Math.sqrt(energy / count)),
      high_frequency_proxy: db(Math.sqrt(energy / count)) > -45 ? round(Math.sqrt(differences / energy), 4) : null
    };
  };
  const windows = [];
  for (let index = 0; index < frames.length; index += 50) {
    windows.push(summarize(frames.slice(index, index + 50), index));
  }
  const quiet = [];
  let first = null;
  for (let index = 0; index <= frames.length; index++) {
    if (index < frames.length && summarize([frames[index]], index).rms_dbfs <= -45) {
      first ??= index;
    } else if (first !== null) {
      const range = summarize(frames.slice(first, index), first);
      if (range.end_s - range.start_s >= 0.49) {
        quiet.push({ start_s: range.start_s, end_s: range.end_s });
      }
      first = null;
    }
  }
  return {
    file: path.basename(file),
    ...summarize(frames, 0),
    quiet_threshold_dbfs: -45,
    quiet_ranges: quiet,
    windows
  };
}

async function main() {
  const [input, startText = '0', durationText = '900'] = process.argv.slice(2);
  const start = Number(startText), duration = Number(durationText);
  if (!input || !Number.isFinite(start) || start < 0 ||
      !Number.isFinite(duration) || duration <= 0 || duration > 900) {
    throw new Error('Usage: node analyze.cjs <local audio> [start seconds] [duration seconds, max 900]');
  }
  const file = fs.realpathSync(input);
  if (!fs.statSync(file).isFile() ||
      !/\.(mp3|wav|flac|m4a|aac|ogg|opus|aiff?)$/i.test(file)) {
    throw new Error('Expected a local audio file with a supported extension');
  }
  console.log(JSON.stringify(await analyze(file, start, duration), null, 2));
}

main().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
