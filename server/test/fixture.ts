import { deflateSync, crc32 } from 'node:zlib';

function u32(n: number) {
  const out = Buffer.alloc(4);
  out.writeUInt32BE(n);
  return out;
}

function chunk(kind: string, data: Buffer) {
  const body = Buffer.concat([Buffer.from(kind), data]);
  return Buffer.concat([u32(data.length), body, u32(crc32(body))]);
}

// A synthetic, metadata-free solid red PNG. No personal images in live tests.
export function testFrame() {
  const pixels = Buffer.alloc(256 * (256 * 3 + 1));
  for (let row = 0; row < 256; row++) {
    for (let x = 0; x < 256; x++) pixels[row * 769 + 1 + 3 * x] = 255;
  }
  return Buffer.concat([
    Buffer.from('89504e470d0a1a0a', 'hex'),
    chunk('IHDR', Buffer.concat([u32(256),u32(256),Buffer.from([8,2,0,0,0])])),
    chunk('IDAT', deflateSync(pixels)),
    chunk('IEND', Buffer.alloc(0)),
  ]).toString('base64');
}
