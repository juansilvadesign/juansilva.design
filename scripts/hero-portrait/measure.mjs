// Validate and measure a delivery file using ffmpeg, without ffprobe.
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";

const [file, fps, expectedFlip, ssim] = process.argv.slice(2);
const ffmpeg = (...args) => spawnSync("ffmpeg", ["-nostdin", ...args], { maxBuffer: 8 * 1024 * 1024 });
const codec = ffmpeg("-i", file).stderr.toString().split("\n").find((line) => line.includes("Video:"));
const requireGate = (condition, message) => {
  if (!condition) throw new Error(`${file}: ${message}`);
};
requireGate(codec && codec.includes("840x958") && codec.includes(`${fps} fps`) &&
  codec.includes("yuv420p") && codec.includes("bt709"), "unexpected stream format");
requireGate(Number(ssim) >= 0.98, `SSIM ${ssim}`);

// Measure a corner clear of the matte, taking the mean of its luma pixels.
const sample = ffmpeg("-v", "error", "-i", file, "-vf", "crop=8:8:0:0,extractplanes=y", "-f", "rawvideo", "-");
requireGate(sample.status === 0 && sample.stdout.length % 64 === 0, "could not decode frame samples");
const means = [];
for (let i = 0; i < sample.stdout.length; i += 64) {
  means.push(sample.stdout.subarray(i, i + 64).reduce((a, b) => a + b, 0) / 64);
}
const cut = means.findIndex((value, i) => i > 0 && Math.abs(value - means[i - 1]) > 60);
requireGate(cut === Number(expectedFlip), `card flips at ${cut}`);

const bytes = readFileSync(file);
let profile, level, avcC;
if (file.endsWith(".mp4")) {
  const offset = bytes.indexOf("avcC");
  const moov = bytes.indexOf("moov");
  const mdat = bytes.indexOf("mdat");
  requireGate(offset >= 0 && moov >= 0 && mdat > moov && bytes[offset + 5] === 100, "expected faststart H.264 High");
  avcC = [...bytes.subarray(offset + 4, offset + 8)];
  profile = "High";
  level = avcC[3] / 10;
} else {
  requireGate(codec.includes("vp9 (Profile 0)"), "expected VP9 Profile 0");
  // VP9 levels 3 and 3.1. Level 3 tops out at 552,960 luma samples per picture.
  const picture = 840 * 958;
  const rate = picture * Number(fps);
  requireGate(picture > 552960 && picture <= 983040 && rate <= 36864000, "expected VP9 level 3.1");
  profile = 0;
  level = 3.1;
}
console.log(JSON.stringify({ bytes: bytes.length, frames: means.length, flip: cut,
  ssim: Number(ssim), profile, level, avcC, codec: codec.trim() }));
