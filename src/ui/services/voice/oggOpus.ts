const RATE = 48_000;
const FRAME = 960;
const CONFIG: AudioEncoderConfig = { codec: 'opus', sampleRate: RATE, numberOfChannels: 1, bitrate: 24_000 };

export async function supportsOggOpus(): Promise<boolean> {
  try {
    return typeof AudioData !== 'undefined' && typeof AudioEncoder !== 'undefined'
      && (await AudioEncoder.isConfigSupported(CONFIG)).supported === true;
  } catch { return false; }
}

function crc32Ogg(bytes: Uint8Array): number {
  let crc = 0;
  for (const byte of bytes) {
    crc ^= byte << 24;
    for (let bit = 0; bit < 8; bit++) crc = crc & 0x80000000 ? (crc << 1) ^ 0x04c11db7 : crc << 1;
  }
  return crc >>> 0;
}

function page(packet: Uint8Array, sequence: number, serial: number, granule: number, flags: number): Uint8Array {
  const lacingBytes = Math.floor(packet.length / 255) + 1;
  const bytes = new Uint8Array(27 + lacingBytes + packet.length);
  const view = new DataView(bytes.buffer);
  bytes.set([79, 103, 103, 83, 0, flags]); // OggS, version, header flags
  view.setBigUint64(6, BigInt(granule), true);
  view.setUint32(14, serial, true);
  view.setUint32(18, sequence, true);
  bytes[26] = lacingBytes;
  bytes.fill(255, 27, 27 + lacingBytes - 1);
  bytes[27 + lacingBytes - 1] = packet.length % 255;
  bytes.set(packet, 27 + lacingBytes);
  view.setUint32(22, crc32Ogg(bytes), true);
  return bytes;
}

// The transcriptions adapter expects one complete, independently decodable Ogg stream.
export async function encodeOggOpus(frames: readonly Float32Array[], signal: AbortSignal): Promise<Uint8Array[]> {
  const text = new TextEncoder();
  const packets: Uint8Array[] = [];
  let head: Uint8Array | undefined;
  let failure: DOMException | undefined;
  const encoder = new AudioEncoder({
    output: (chunk, meta) => {
      const description = meta?.decoderConfig?.description;
      if (description && !head) head = Uint8Array.from(ArrayBuffer.isView(description)
        ? new Uint8Array(description.buffer, description.byteOffset, description.byteLength)
        : new Uint8Array(description));
      const bytes = new Uint8Array(chunk.byteLength);
      chunk.copyTo(bytes);
      packets.push(bytes);
    },
    error: error => { failure = error; },
  });
  const close = () => { if (encoder.state !== 'closed') encoder.close(); };
  signal.addEventListener('abort', close, { once: true });
  try {
    signal.throwIfAborted();
    encoder.configure(CONFIG);
    const length = frames.reduce((n, frame) => n + frame.length, 0);
    const joined = new Float32Array(length);
    let offset = 0;
    for (const frame of frames) { joined.set(frame, offset); offset += frame.length; }
    // An extra packet covers encoder delay at the end. Granule position trims padding.
    for (let start = 0; start < length * 3 + FRAME; start += FRAME) {
      if (encoder.encodeQueueSize >= 16) await encoder.flush();
      signal.throwIfAborted();
      const data = new Float32Array(FRAME);
      for (let i = 0; i < FRAME && start + i < length * 3; i++) {
        const sample = Math.floor((start + i) / 3);
        const fraction = (start + i) % 3 / 3;
        data[i] = joined[sample] * (1 - fraction) + (joined[sample + 1] ?? joined[sample]) * fraction;
      }
      const frame = new AudioData({ format: 'f32', sampleRate: RATE, numberOfFrames: FRAME,
        numberOfChannels: 1, timestamp: start * 1_000_000 / RATE, data });
      try { encoder.encode(frame); } finally { frame.close(); }
    }
    await encoder.flush();
    signal.throwIfAborted();
    if (failure) throw failure;
    if (!head || head.length < 19 || !packets.length) throw new Error('Missing Opus stream header.');
    const skip = new DataView(head.buffer, head.byteOffset, head.byteLength).getUint16(10, true);
    const finalGranule = length * 3 + skip;
    const packetCount = Math.ceil(finalGranule / FRAME);
    if (packets.length < packetCount) throw new Error('Incomplete Opus output.');
    const serial = crypto.getRandomValues(new Uint32Array(1))[0];
    const vendor = text.encode('Heimdall');
    const tags = new Uint8Array(16 + vendor.length);
    tags.set(text.encode('OpusTags'));
    new DataView(tags.buffer).setUint32(8, vendor.length, true);
    tags.set(vendor, 12);
    return [page(head, 0, serial, 0, 2), page(tags, 1, serial, 0, 0),
      ...packets.slice(0, packetCount).map((packet, i) => page(packet, i + 2, serial,
        Math.min((i + 1) * FRAME, finalGranule), i + 1 === packetCount ? 4 : 0))];
  } finally {
    signal.removeEventListener('abort', close);
    close();
  }
}
