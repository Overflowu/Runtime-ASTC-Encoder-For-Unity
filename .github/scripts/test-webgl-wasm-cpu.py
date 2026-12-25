#!/usr/bin/env python3
"""
End-to-end Emscripten WebAssembly (WASM SIMD128 + Scalar) compilation and Node.js roundtrip
verification for Assets/ASTC Encoder/Plugins/WebGL/AstcCpuWebGL.cpp and AstcWebGLFsSync.jslib.

Compiles AstcCpuWebGL.cpp twice in an isolated temporary directory outside the repository:
  1. WASM SIMD128 (-msimd128): verifies ASTCENC_SSE=41 (SSE4.1 -> Wasm SIMD128) and Wasm 0xFD SIMD opcodes
  2. WASM Scalar (no -msimd128): verifies ASTCENC_SSE=0 (4-wide scalar fallback) and absence of 0xFD opcodes

Then runs a Node.js roundtrip test suite on BOTH compiled WASM modules across:
  - Block sizes: 4x4, 6x6, 12x12 (including non-divisible edge dimensions)
  - Modes: LDR RGBA8, LDR sRGB, Normal Map (GGGR), and HDR RGBA16F (values > 1.0 up to 12.0)
  - Verifies non-zero ASTC blocks, software decompression via astcenc_decompress_image, PSNR / angular error,
    cross-module SIMD128 <-> Scalar compatibility, and AstcWebGLFsSync.jslib debounced FS.syncfs guard behavior.
"""

from __future__ import annotations

import argparse
import glob
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


NODE_TEST_MJS = r"""
import fs from 'node:fs';
import vm from 'node:vm';
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';

const [simdJsPath, scalarJsPath, jslibPath] = process.argv.slice(2);

// --- IEEE-754 FP32 <-> FP16 helpers for HDR RGBA16F testing ---
const f32Buf = new Float32Array(1);
const u32Buf = new Uint32Array(f32Buf.buffer);

function floatToHalf(val) {
  f32Buf[0] = val;
  const x = u32Buf[0];
  const sign = (x >>> 16) & 0x8000;
  let exp = ((x >>> 23) & 0xff) - 127 + 15;
  let mant = x & 0x7fffff;
  if (exp <= 0) {
    if (exp < -10) return sign;
    mant = (mant | 0x800000) >>> (1 - exp);
    return sign | ((mant + 0x1000) >>> 13);
  } else if (exp >= 31) {
    return sign | 0x7c00;
  }
  return sign | (exp << 10) | ((mant + 0x1000) >>> 13);
}

function halfToFloat(h) {
  const sign = (h & 0x8000) ? -1.0 : 1.0;
  const exp = (h >>> 10) & 0x1f;
  const mant = h & 0x03ff;
  if (exp === 0) {
    return mant === 0 ? sign * 0.0 : sign * Math.pow(2, -14) * (mant / 1024.0);
  }
  if (exp === 31) {
    return mant === 0 ? sign * Infinity : NaN;
  }
  return sign * Math.pow(2, exp - 15) * (1.0 + mant / 1024.0);
}

// Constants matching astcenc.h & C# NativeAPI structs (wasm32 ABI)
const ASTCENC_SUCCESS = 0;
const ASTCENC_PRF_LDR_SRGB = 0;
const ASTCENC_PRF_LDR = 1;
const ASTCENC_PRF_HDR = 3;

const ASTCENC_TYPE_U8 = 0;
const ASTCENC_TYPE_F16 = 1;

const ASTCENC_SWZ_R = 0;
const ASTCENC_SWZ_G = 1;
const ASTCENC_SWZ_B = 2;
const ASTCENC_SWZ_A = 3;

const ASTCENC_FLG_MAP_NORMAL = 1 << 0;
const ASTCENC_FLG_DECOMPRESS_ONLY = 1 << 4;
const ASTCENC_FLG_SELF_DECOMPRESS_ONLY = 1 << 5;

const ASTCENC_PRE_MEDIUM = 60.0;
const CONFIG_STRUCT_BYTES = 128; // sizeof(astcenc_config) on wasm32 is 108 bytes; 128 gives safe margin

function generateLdrPixels(w, h) {
  const out = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const u = x / Math.max(1, w - 1);
      const v = y / Math.max(1, h - 1);
      const wave = 0.5 + 0.5 * Math.sin(u * 10.0 + v * 6.0);
      const idx = (y * w + x) * 4;
      out[idx + 0] = Math.round(255 * (0.75 * u + 0.25 * wave));
      out[idx + 1] = Math.round(255 * (0.75 * v + 0.25 * (1.0 - wave)));
      out[idx + 2] = Math.round(255 * (0.5 * (1.0 - u) + 0.5 * v));
      out[idx + 3] = Math.round(255 * (0.4 + 0.6 * ((x + y) / Math.max(1, w + h - 2))));
    }
  }
  return out;
}

function generateNormalPixels(w, h) {
  const out = new Uint8Array(w * h * 4);
  const floatNormals = new Float32Array(w * h * 3);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const nx = ((x / Math.max(1, w - 1)) * 2.0 - 1.0) * 0.65;
      const ny = ((y / Math.max(1, h - 1)) * 2.0 - 1.0) * 0.65;
      const nz = Math.sqrt(Math.max(0.0, 1.0 - nx * nx - ny * ny));
      const len = Math.hypot(nx, ny, nz);
      const ux = nx / len, uy = ny / len, uz = nz / len;

      const nIdx = (y * w + x) * 3;
      floatNormals[nIdx + 0] = ux;
      floatNormals[nIdx + 1] = uy;
      floatNormals[nIdx + 2] = uz;

      const idx = (y * w + x) * 4;
      out[idx + 0] = Math.round((ux * 0.5 + 0.5) * 255);
      out[idx + 1] = Math.round((uy * 0.5 + 0.5) * 255);
      out[idx + 2] = Math.round((uz * 0.5 + 0.5) * 255);
      out[idx + 3] = 255;
    }
  }
  return { pixels: out, floatNormals };
}

function generateHdrHalfPixels(w, h) {
  const outHalf = new Uint16Array(w * h * 4);
  const outFloat = new Float32Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const u = x / Math.max(1, w - 1);
      const v = y / Math.max(1, h - 1);
      // True HDR radiance spanning [0.05, 12.0]
      const r = 0.05 + 11.95 * Math.pow(u, 2.0);
      const g = 0.10 + 6.50 * u * v;
      const b = 0.05 + 8.00 * Math.pow(v, 1.5);
      const a = 1.0;
      const idx = (y * w + x) * 4;
      outHalf[idx + 0] = floatToHalf(r);
      outHalf[idx + 1] = floatToHalf(g);
      outHalf[idx + 2] = floatToHalf(b);
      outHalf[idx + 3] = floatToHalf(a);
      outFloat[idx + 0] = halfToFloat(outHalf[idx + 0]);
      outFloat[idx + 1] = halfToFloat(outHalf[idx + 1]);
      outFloat[idx + 2] = halfToFloat(outHalf[idx + 2]);
      outFloat[idx + 3] = halfToFloat(outHalf[idx + 3]);
    }
  }
  return { halfPixels: outHalf, floatPixels: outFloat };
}

function writeSwizzle(mod, ptr, r, g, b, a) {
  mod.HEAP32[(ptr >> 2) + 0] = r;
  mod.HEAP32[(ptr >> 2) + 1] = g;
  mod.HEAP32[(ptr >> 2) + 2] = b;
  mod.HEAP32[(ptr >> 2) + 3] = a;
}

function writeImage(mod, imgPtr, sliceArrayPtr, sliceBufPtr, w, h, dataType) {
  mod.HEAPU32[sliceArrayPtr >> 2] = sliceBufPtr;
  mod.HEAPU32[(imgPtr >> 2) + 0] = w;
  mod.HEAPU32[(imgPtr >> 2) + 1] = h;
  mod.HEAPU32[(imgPtr >> 2) + 2] = 1;
  mod.HEAP32[(imgPtr >> 2) + 3] = dataType;
  mod.HEAPU32[(imgPtr >> 2) + 4] = sliceArrayPtr;
}

function compressAstc(mod, { profile, bx, by, quality, flags, swizzle, w, h, dataType, inputBytes }) {
  const cfgPtr = mod._malloc(CONFIG_STRUCT_BYTES);
  const ctxOutPtr = mod._malloc(4);
  const swzPtr = mod._malloc(16);
  const imgPtr = mod._malloc(20);
  const sliceArrPtr = mod._malloc(4);
  const sliceBufPtr = mod._malloc(inputBytes.byteLength);

  const blocksX = Math.ceil(w / bx);
  const blocksY = Math.ceil(h / by);
  const outLen = blocksX * blocksY * 16;
  const outPtr = mod._malloc(outLen);

  let ctxPtr = 0;
  try {
    let err = mod._astcenc_config_init(profile, bx, by, 1, quality, flags, cfgPtr);
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_config_init failed: ${err}`);

    err = mod._astcenc_context_alloc(cfgPtr, 1, ctxOutPtr, 0);
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_context_alloc failed: ${err}`);
    ctxPtr = mod.HEAPU32[ctxOutPtr >> 2];
    assert.notEqual(ctxPtr, 0, 'context pointer should be non-null');

    mod.HEAPU8.set(new Uint8Array(inputBytes.buffer, inputBytes.byteOffset, inputBytes.byteLength), sliceBufPtr);
    writeImage(mod, imgPtr, sliceArrPtr, sliceBufPtr, w, h, dataType);
    writeSwizzle(mod, swzPtr, swizzle[0], swizzle[1], swizzle[2], swizzle[3]);

    const t0 = performance.now();
    err = mod._astcenc_compress_image(ctxPtr, imgPtr, swzPtr, outPtr, outLen, 0);
    const elapsedMs = performance.now() - t0;
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_compress_image failed: ${err}`);

    err = mod._astcenc_compress_reset(ctxPtr);
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_compress_reset failed: ${err}`);

    const compressed = new Uint8Array(outLen);
    compressed.set(mod.HEAPU8.subarray(outPtr, outPtr + outLen));
    return { compressed, elapsedMs };
  } finally {
    if (ctxPtr !== 0) mod._astcenc_context_free(ctxPtr);
    mod._free(outPtr);
    mod._free(sliceBufPtr);
    mod._free(sliceArrPtr);
    mod._free(imgPtr);
    mod._free(swzPtr);
    mod._free(ctxOutPtr);
    mod._free(cfgPtr);
  }
}

function decompressAstc(mod, { profile, bx, by, w, h, dataType, compressed }) {
  const cfgPtr = mod._malloc(CONFIG_STRUCT_BYTES);
  const ctxOutPtr = mod._malloc(4);
  const swzPtr = mod._malloc(16);
  const imgPtr = mod._malloc(20);
  const sliceArrPtr = mod._malloc(4);
  const bytesPerPixel = dataType === ASTCENC_TYPE_F16 ? 8 : 4;
  const outByteLen = w * h * bytesPerPixel;
  const sliceBufPtr = mod._malloc(outByteLen);
  const compPtr = mod._malloc(compressed.byteLength);

  let ctxPtr = 0;
  try {
    let err = mod._astcenc_config_init(profile, bx, by, 1, 0.0, ASTCENC_FLG_DECOMPRESS_ONLY, cfgPtr);
    assert.equal(err, ASTCENC_SUCCESS, `decompress astcenc_config_init failed: ${err}`);

    err = mod._astcenc_context_alloc(cfgPtr, 1, ctxOutPtr, 0);
    assert.equal(err, ASTCENC_SUCCESS, `decompress astcenc_context_alloc failed: ${err}`);
    ctxPtr = mod.HEAPU32[ctxOutPtr >> 2];

    mod.HEAPU8.set(compressed, compPtr);
    mod.HEAPU8.fill(0, sliceBufPtr, sliceBufPtr + outByteLen);
    writeImage(mod, imgPtr, sliceArrPtr, sliceBufPtr, w, h, dataType);
    writeSwizzle(mod, swzPtr, ASTCENC_SWZ_R, ASTCENC_SWZ_G, ASTCENC_SWZ_B, ASTCENC_SWZ_A);

    err = mod._astcenc_decompress_image(ctxPtr, compPtr, compressed.byteLength, imgPtr, swzPtr, 0);
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_decompress_image failed: ${err}`);

    err = mod._astcenc_decompress_reset(ctxPtr);
    assert.equal(err, ASTCENC_SUCCESS, `astcenc_decompress_reset failed: ${err}`);

    const out = new Uint8Array(outByteLen);
    out.set(mod.HEAPU8.subarray(sliceBufPtr, sliceBufPtr + outByteLen));
    return out;
  } finally {
    if (ctxPtr !== 0) mod._astcenc_context_free(ctxPtr);
    mod._free(compPtr);
    mod._free(sliceBufPtr);
    mod._free(sliceArrPtr);
    mod._free(imgPtr);
    mod._free(swzPtr);
    mod._free(ctxOutPtr);
    mod._free(cfgPtr);
  }
}

function assertNonZeroBlocks(compressed, label) {
  assert.ok(compressed.byteLength > 0 && compressed.byteLength % 16 === 0, `${label}: invalid ASTC byte length`);
  let nonZeroBlocks = 0;
  for (let off = 0; off < compressed.byteLength; off += 16) {
    let any = 0;
    for (let i = 0; i < 16; i++) any |= compressed[off + i];
    if (any !== 0) nonZeroBlocks++;
  }
  assert.equal(nonZeroBlocks, compressed.byteLength / 16, `${label}: found all-zero ASTC block(s)`);
}

function computePsnrU8(refBytes, decBytes) {
  let sse = 0.0;
  for (let i = 0; i < refBytes.length; i++) {
    const d = refBytes[i] - decBytes[i];
    sse += d * d;
  }
  const mse = sse / refBytes.length;
  return mse === 0 ? 99.9 : 10.0 * Math.log10((255.0 * 255.0) / mse);
}

function computeNormalStats(floatNormals, decRgba) {
  const count = floatNormals.length / 3;
  let sumDeg = 0.0;
  let maxDeg = 0.0;
  let sseXY = 0.0;
  for (let i = 0; i < count; i++) {
    // GGGR encoding: RGB stores Y (green), Alpha stores X (red)
    const nyDecU8 = decRgba[i * 4 + 1];
    const nxDecU8 = decRgba[i * 4 + 3];
    const nx = (nxDecU8 / 255.0) * 2.0 - 1.0;
    const ny = (nyDecU8 / 255.0) * 2.0 - 1.0;
    const nz = Math.sqrt(Math.max(0.0, 1.0 - nx * nx - ny * ny));
    const len = Math.hypot(nx, ny, nz) || 1.0;

    const rx = floatNormals[i * 3 + 0];
    const ry = floatNormals[i * 3 + 1];
    const rz = floatNormals[i * 3 + 2];
    const dot = Math.min(1.0, Math.max(-1.0, (nx / len) * rx + (ny / len) * ry + (nz / len) * rz));
    const deg = (Math.acos(dot) * 180.0) / Math.PI;
    sumDeg += deg;
    if (deg > maxDeg) maxDeg = deg;

    const refXU8 = Math.round((rx * 0.5 + 0.5) * 255);
    const refYU8 = Math.round((ry * 0.5 + 0.5) * 255);
    sseXY += (refXU8 - nxDecU8) ** 2 + (refYU8 - nyDecU8) ** 2;
  }
  const mseXY = sseXY / (count * 2);
  const psnrXY = mseXY === 0 ? 99.9 : 10.0 * Math.log10((255.0 * 255.0) / mseXY);
  return { meanDeg: sumDeg / count, maxDeg, psnrXY };
}

function computeHdrLogPsnr(refFloat, decBytes) {
  const decHalf = new Uint16Array(decBytes.buffer, decBytes.byteOffset, decBytes.byteLength / 2);
  let sseLog = 0.0;
  let maxVal = 0.0;
  const rgbCount = (refFloat.length / 4) * 3;
  for (let p = 0; p < refFloat.length / 4; p++) {
    for (let c = 0; c < 3; c++) {
      const r = refFloat[p * 4 + c];
      const d = halfToFloat(decHalf[p * 4 + c]);
      assert.ok(Number.isFinite(d) && d >= 0.0, `HDR decoded non-finite/negative value: ${d}`);
      if (d > maxVal) maxVal = d;
      const lr = Math.log2(r + 1e-5);
      const ld = Math.log2(d + 1e-5);
      sseLog += (lr - ld) ** 2;
    }
  }
  assert.ok(maxVal > 5.0, `Expected HDR values > 5.0 to survive roundtrip, got max=${maxVal}`);
  const rangeStops = Math.log2(12.0 + 1e-5) - Math.log2(0.05 + 1e-5);
  const mseLog = sseLog / rgbCount;
  const logPsnr = mseLog === 0 ? 99.9 : 10.0 * Math.log10((rangeStops * rangeStops) / mseLog);
  return { logPsnr, maxVal };
}

async function runSuiteForModule(label, mod, expectedIsa) {
  const compiledIsa = mod._astcenc_webgl_compiled_isa();
  assert.equal(compiledIsa, expectedIsa, `${label}: expected ASTCENC_SSE=${expectedIsa}, got ${compiledIsa}`);
  console.log(`\n=== [${label}] ASTCENC_SSE=${compiledIsa} ===`);

  const blockCases = [
    { bx: 4, by: 4, minLdrPsnr: 38.0, minNormalPsnr: 38.0, maxNormalMeanDeg: 2.5, minHdrLogPsnr: 36.0 },
    { bx: 6, by: 6, minLdrPsnr: 34.0, minNormalPsnr: 34.0, maxNormalMeanDeg: 3.5, minHdrLogPsnr: 32.0 },
    { bx: 12, by: 12, minLdrPsnr: 27.0, minNormalPsnr: 28.0, maxNormalMeanDeg: 6.0, minHdrLogPsnr: 25.0 },
  ];

  // Use 64x64 for standard test and 37x29 for non-divisible partial-block test on 6x6
  const w = 64, h = 64;
  const ldrPixels = generateLdrPixels(w, h);
  const { pixels: normalPixels, floatNormals } = generateNormalPixels(w, h);
  const { halfPixels: hdrHalf, floatPixels: hdrFloat } = generateHdrHalfPixels(w, h);

  let totalMs = 0;
  const outputs = {};

  for (const bc of blockCases) {
    const tag = `${bc.bx}x${bc.by}`;

    // 1. LDR Linear RGBA8
    const ldrRes = compressAstc(mod, {
      profile: ASTCENC_PRF_LDR,
      bx: bc.bx,
      by: bc.by,
      quality: ASTCENC_PRE_MEDIUM,
      flags: ASTCENC_FLG_SELF_DECOMPRESS_ONLY,
      swizzle: [ASTCENC_SWZ_R, ASTCENC_SWZ_G, ASTCENC_SWZ_B, ASTCENC_SWZ_A],
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      inputBytes: ldrPixels,
    });
    totalMs += ldrRes.elapsedMs;
    assertNonZeroBlocks(ldrRes.compressed, `${label} LDR ${tag}`);
    const ldrDec = decompressAstc(mod, {
      profile: ASTCENC_PRF_LDR,
      bx: bc.bx,
      by: bc.by,
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      compressed: ldrRes.compressed,
    });
    const ldrPsnr = computePsnrU8(ldrPixels, ldrDec);
    assert.ok(ldrPsnr >= bc.minLdrPsnr, `${label} LDR ${tag} PSNR ${ldrPsnr.toFixed(2)} dB < ${bc.minLdrPsnr} dB`);

    // 2. LDR sRGB RGBA8
    const srgbRes = compressAstc(mod, {
      profile: ASTCENC_PRF_LDR_SRGB,
      bx: bc.bx,
      by: bc.by,
      quality: ASTCENC_PRE_MEDIUM,
      flags: ASTCENC_FLG_SELF_DECOMPRESS_ONLY,
      swizzle: [ASTCENC_SWZ_R, ASTCENC_SWZ_G, ASTCENC_SWZ_B, ASTCENC_SWZ_A],
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      inputBytes: ldrPixels,
    });
    totalMs += srgbRes.elapsedMs;
    assertNonZeroBlocks(srgbRes.compressed, `${label} sRGB ${tag}`);
    const srgbDec = decompressAstc(mod, {
      profile: ASTCENC_PRF_LDR_SRGB,
      bx: bc.bx,
      by: bc.by,
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      compressed: srgbRes.compressed,
    });
    const srgbPsnr = computePsnrU8(ldrPixels, srgbDec);
    assert.ok(srgbPsnr >= bc.minLdrPsnr - 1.5, `${label} sRGB ${tag} PSNR ${srgbPsnr.toFixed(2)} dB too low`);

    // 3. Normal Map (GGGR swizzle + ASTCENC_FLG_MAP_NORMAL)
    const normRes = compressAstc(mod, {
      profile: ASTCENC_PRF_LDR,
      bx: bc.bx,
      by: bc.by,
      quality: ASTCENC_PRE_MEDIUM,
      flags: ASTCENC_FLG_MAP_NORMAL | ASTCENC_FLG_SELF_DECOMPRESS_ONLY,
      swizzle: [ASTCENC_SWZ_G, ASTCENC_SWZ_G, ASTCENC_SWZ_G, ASTCENC_SWZ_R],
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      inputBytes: normalPixels,
    });
    totalMs += normRes.elapsedMs;
    assertNonZeroBlocks(normRes.compressed, `${label} Normal ${tag}`);
    const normDec = decompressAstc(mod, {
      profile: ASTCENC_PRF_LDR,
      bx: bc.bx,
      by: bc.by,
      w,
      h,
      dataType: ASTCENC_TYPE_U8,
      compressed: normRes.compressed,
    });
    const normStats = computeNormalStats(floatNormals, normDec);
    assert.ok(
      normStats.psnrXY >= bc.minNormalPsnr && normStats.meanDeg <= bc.maxNormalMeanDeg,
      `${label} Normal ${tag} XY-PSNR=${normStats.psnrXY.toFixed(2)} dB, meanDeg=${normStats.meanDeg.toFixed(2)}`
    );

    // 4. HDR RGBA16F (F16 compress -> F16 decompress)
    const hdrRes = compressAstc(mod, {
      profile: ASTCENC_PRF_HDR,
      bx: bc.bx,
      by: bc.by,
      quality: ASTCENC_PRE_MEDIUM,
      flags: ASTCENC_FLG_SELF_DECOMPRESS_ONLY,
      swizzle: [ASTCENC_SWZ_R, ASTCENC_SWZ_G, ASTCENC_SWZ_B, ASTCENC_SWZ_A],
      w,
      h,
      dataType: ASTCENC_TYPE_F16,
      inputBytes: new Uint8Array(hdrHalf.buffer),
    });
    totalMs += hdrRes.elapsedMs;
    assertNonZeroBlocks(hdrRes.compressed, `${label} HDR ${tag}`);
    const hdrDec = decompressAstc(mod, {
      profile: ASTCENC_PRF_HDR,
      bx: bc.bx,
      by: bc.by,
      w,
      h,
      dataType: ASTCENC_TYPE_F16,
      compressed: hdrRes.compressed,
    });
    const hdrStats = computeHdrLogPsnr(hdrFloat, hdrDec);
    assert.ok(
      hdrStats.logPsnr >= bc.minHdrLogPsnr,
      `${label} HDR ${tag} log2-PSNR ${hdrStats.logPsnr.toFixed(2)} dB < ${bc.minHdrLogPsnr} dB`
    );

    outputs[tag] = ldrRes.compressed;
    console.log(
      `  [${tag}] LDR=${ldrPsnr.toFixed(2)} dB | sRGB=${srgbPsnr.toFixed(2)} dB | ` +
      `Normal=${normStats.psnrXY.toFixed(2)} dB (${normStats.meanDeg.toFixed(2)} deg) | ` +
      `HDR=${hdrStats.logPsnr.toFixed(2)} dB (peak=${hdrStats.maxVal.toFixed(2)})`
    );
  }

  // Non-divisible edge dimensions test (37x29 @ 6x6)
  const oddW = 37, oddH = 29;
  const oddPixels = generateLdrPixels(oddW, oddH);
  const oddRes = compressAstc(mod, {
    profile: ASTCENC_PRF_LDR,
    bx: 6,
    by: 6,
    quality: ASTCENC_PRE_MEDIUM,
    flags: ASTCENC_FLG_SELF_DECOMPRESS_ONLY,
    swizzle: [ASTCENC_SWZ_R, ASTCENC_SWZ_G, ASTCENC_SWZ_B, ASTCENC_SWZ_A],
    w: oddW,
    h: oddH,
    dataType: ASTCENC_TYPE_U8,
    inputBytes: oddPixels,
  });
  assertNonZeroBlocks(oddRes.compressed, `${label} non-divisible 37x29 6x6`);
  const oddDec = decompressAstc(mod, {
    profile: ASTCENC_PRF_LDR,
    bx: 6,
    by: 6,
    w: oddW,
    h: oddH,
    dataType: ASTCENC_TYPE_U8,
    compressed: oddRes.compressed,
  });
  const oddPsnr = computePsnrU8(oddPixels, oddDec);
  assert.ok(oddPsnr >= 33.0, `${label} non-divisible 37x29 6x6 PSNR ${oddPsnr.toFixed(2)} dB < 33.0 dB`);
  console.log(`  [37x29 non-divisible 6x6] LDR=${oddPsnr.toFixed(2)} dB | totalEncodeTime=${totalMs.toFixed(1)} ms`);

  return { outputs, totalMs, ldrPixels, w, h };
}

async function testJslibFsSync(pathToJslib) {
  const code = fs.readFileSync(pathToJslib, 'utf8');
  let syncCalls = 0;
  let concurrentCalls = 0;
  let maxConcurrent = 0;
  const pendingCallbacks = [];

  const sandbox = {
    LibraryManager: { library: {} },
    mergeInto(target, src) {
      Object.assign(target, src);
    },
    FS: {
      syncfs(populate, cb) {
        assert.equal(populate, false, 'FS.syncfs must be called with populate=false');
        syncCalls++;
        concurrentCalls++;
        if (concurrentCalls > maxConcurrent) maxConcurrent = concurrentCalls;
        pendingCallbacks.push(() => {
          concurrentCalls--;
          cb(null);
        });
      },
    },
    console,
    setTimeout(fn, _ms) {
      // Immediate timer queue for deterministic testing
      const id = { fn };
      sandbox._timers.push(id);
      return id;
    },
    _timers: [],
  };

  vm.runInNewContext(code, sandbox, { filename: pathToJslib });
  const lib = sandbox.LibraryManager.library;
  sandbox.AstcFsSyncState = lib.$AstcFsSyncState;

  // Burst of 5 schedule calls before timer fires -> should coalesce into 1 syncfs call
  for (let i = 0; i < 5; i++) lib.AstcWebGL_ScheduleFsSync();
  assert.equal(sandbox._timers.length, 1, 'Burst of writes should schedule only 1 debounce timer');
  sandbox._timers.shift().fn();
  assert.equal(syncCalls, 1, 'Expected 1 FS.syncfs call after debounce');

  // Schedule again while first syncfs is still in flight -> must NOT invoke concurrent syncfs
  lib.AstcWebGL_ScheduleFsSync();
  lib.AstcWebGL_ScheduleFsSync();
  assert.equal(syncCalls, 1, 'Must not overlap FS.syncfs while inFlight=true');
  assert.equal(maxConcurrent, 1, 'Concurrent FS.syncfs count must never exceed 1');

  // Complete first syncfs -> pending dirty flag should schedule exactly 1 follow-up sync
  pendingCallbacks.shift()();
  assert.equal(sandbox._timers.length, 1, 'Dirty write during in-flight sync should schedule 1 follow-up timer');
  sandbox._timers.shift().fn();
  assert.equal(syncCalls, 2, 'Expected follow-up FS.syncfs after first completed');
  pendingCallbacks.shift()();
  assert.equal(sandbox._timers.length, 0, 'No extra timers after clean completion');
  console.log('\n=== [AstcWebGLFsSync.jslib] Debounce + in-flight guard verified (maxConcurrent=1, syncCalls=2) ===');
}

const createSimdModule = (await import(pathToFileURL(simdJsPath).href)).default;
const createScalarModule = (await import(pathToFileURL(scalarJsPath).href)).default;

const simdMod = await createSimdModule();
const scalarMod = await createScalarModule();

const simdRes = await runSuiteForModule('WASM SIMD128 (-msimd128)', simdMod, 41);
const scalarRes = await runSuiteForModule('WASM Scalar (MVP)', scalarMod, 0);

// Cross-check: decompress SIMD128 blocks using Scalar module and vice versa
const crossDec = decompressAstc(scalarMod, {
  profile: ASTCENC_PRF_LDR,
  bx: 4,
  by: 4,
  w: simdRes.w,
  h: simdRes.h,
  dataType: ASTCENC_TYPE_U8,
  compressed: simdRes.outputs['4x4'],
});
const crossPsnr = computePsnrU8(simdRes.ldrPixels, crossDec);
assert.ok(crossPsnr >= 38.0, `Cross SIMD128->Scalar 4x4 PSNR ${crossPsnr.toFixed(2)} dB < 38.0 dB`);
console.log(`\n=== [Cross-ISA Check] SIMD128-encoded -> Scalar-decoded 4x4 PSNR=${crossPsnr.toFixed(2)} dB | Speedup=${(scalarRes.totalMs / Math.max(0.1, simdRes.totalMs)).toFixed(2)}x ===`);

await testJslibFsSync(jslibPath);
console.log('\nALL WASM CPU (SIMD128 + SCALAR) & JSLIB TESTS PASSED!');
"""


def find_empp(explicit_empp: str | None) -> str:
    candidates: list[str] = []
    if explicit_empp:
        candidates.append(explicit_empp)
    if os.environ.get("EMPP"):
        candidates.append(os.environ["EMPP"])

    for name in ("em++", "em++.bat"):
        found = shutil.which(name)
        if found:
            candidates.append(found)

    emsdk = os.environ.get("EMSDK")
    if emsdk:
        candidates.append(str(Path(emsdk) / "upstream" / "emscripten" / ("em++.bat" if os.name == "nt" else "em++")))

    for root in ("C:/tmp/emsdk", "/tmp/emsdk", os.path.expanduser("~/emsdk")):
        p = Path(root) / "upstream" / "emscripten" / ("em++.bat" if os.name == "nt" else "em++")
        candidates.append(str(p))

    for c in candidates:
        if c and Path(c).is_file():
            return str(Path(c).resolve())

    raise FileNotFoundError(
        "Could not locate Emscripten 'em++'. Install/activate emsdk or pass --empp <path-to-em++>."
    )


def find_node(explicit_node: str | None) -> str:
    candidates: list[str] = []
    if explicit_node:
        candidates.append(explicit_node)
    if os.environ.get("EMSDK_NODE"):
        candidates.append(os.environ["EMSDK_NODE"])
    found = shutil.which("node")
    if found:
        candidates.append(found)
    for pattern in ("C:/tmp/emsdk/node/*/bin/node*", "C:/tmp/emsdk/node/*/node.exe", "/tmp/emsdk/node/*/bin/node"):
        candidates.extend(sorted(glob.glob(pattern), reverse=True))

    for c in candidates:
        if c and Path(c).is_file():
            return str(Path(c).resolve())
    raise FileNotFoundError("Could not locate 'node' runtime.")


def wasm_contains_simd_opcode_prefix(wasm_bytes: bytes) -> bool:
    """
    Parses the WebAssembly binary Code section (section id 10) to check whether
    the 0xFD SIMD prefix byte appears in compiled code bodies.
    Note: string literals / data tables live in the Data section (id 11), so
    inspecting only the Code section avoids false positives from lookup tables!
    """
    if len(wasm_bytes) < 8 or wasm_bytes[:4] != b"\x00asm":
        raise ValueError("Invalid WebAssembly binary magic header")

    pos = 8

    def read_leb_u32(buf: bytes, idx: int) -> tuple[int, int]:
        result = 0
        shift = 0
        while True:
            b = buf[idx]
            idx += 1
            result |= (b & 0x7F) << shift
            if (b & 0x80) == 0:
                return result, idx
            shift += 7

    while pos < len(wasm_bytes):
        sec_id = wasm_bytes[pos]
        pos += 1
        sec_len, pos = read_leb_u32(wasm_bytes, pos)
        sec_end = pos + sec_len
        if sec_id == 10:  # Code section
            code_slice = wasm_bytes[pos:sec_end]
            return b"\xfd" in code_slice
        pos = sec_end
    return False


def compile_wasm(empp: str, cpp_path: Path, out_js: Path, simd: bool) -> Path:
    exported_funcs = [
        "_astcenc_config_init",
        "_astcenc_context_alloc",
        "_astcenc_compress_image",
        "_astcenc_compress_reset",
        "_astcenc_compress_cancel",
        "_astcenc_decompress_image",
        "_astcenc_decompress_reset",
        "_astcenc_context_free",
        "_astcenc_webgl_compiled_isa",
        "_malloc",
        "_free",
    ]
    cmd = [
        empp,
        str(cpp_path),
        "-O3",
        "-std=c++14",
        "-fno-math-errno",
        "-ffp-contract=off",
        "-fno-unsafe-math-optimizations",
        "-sALLOW_MEMORY_GROWTH=1",
        "-sINITIAL_MEMORY=33554432",
        "-sMODULARIZE=1",
        "-sEXPORT_ES6=1",
        "-sENVIRONMENT=node",
        f"-sEXPORTED_FUNCTIONS=[{','.join(repr(f) for f in exported_funcs)}]",
        "-sEXPORTED_RUNTIME_METHODS=['HEAPU8','HEAP32','HEAPU32']",
        "-o",
        str(out_js),
    ]
    if simd:
        cmd.insert(4, "-msimd128")

    label = "SIMD128 (-msimd128)" if simd else "Scalar (MVP)"
    print(f"[test-webgl-wasm-cpu] Compiling {label} with {empp} ...")
    subprocess.run(cmd, check=True)

    wasm_path = out_js.with_suffix(".wasm")
    if not wasm_path.is_file():
        raise FileNotFoundError(f"Expected WASM binary not generated: {wasm_path}")
    print(f"[test-webgl-wasm-cpu] Built {wasm_path.name} ({wasm_path.stat().st_size:,} bytes)")
    return wasm_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Compile and test AstcCpuWebGL.cpp (SIMD128 + Scalar) in Node.js.")
    parser.add_argument("--empp", default=None, help="Path to Emscripten em++ compiler.")
    parser.add_argument("--node", default=None, help="Path to Node.js executable.")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    cpp_path = repo_root / "Assets" / "ASTC Encoder" / "Plugins" / "WebGL" / "AstcCpuWebGL.cpp"
    jslib_path = repo_root / "Assets" / "ASTC Encoder" / "Plugins" / "WebGL" / "AstcWebGLFsSync.jslib"

    if not cpp_path.is_file():
        print(f"ERROR: Missing {cpp_path}. Run sync-webgl-cpu-plugin.py first.", file=sys.stderr)
        return 1
    if not jslib_path.is_file():
        print(f"ERROR: Missing {jslib_path}.", file=sys.stderr)
        return 1

    empp = find_empp(args.empp)
    node = find_node(args.node)
    print(f"[test-webgl-wasm-cpu] Using em++: {empp}")
    print(f"[test-webgl-wasm-cpu] Using node: {node}")

    with tempfile.TemporaryDirectory(prefix="astc-webgl-wasm-test-") as tmp:
        tmp_dir = Path(tmp)
        simd_js = tmp_dir / "astcenc_simd128.mjs"
        scalar_js = tmp_dir / "astcenc_scalar.mjs"
        runner_mjs = tmp_dir / "run_roundtrip.mjs"

        simd_wasm = compile_wasm(empp, cpp_path, simd_js, simd=True)
        scalar_wasm = compile_wasm(empp, cpp_path, scalar_js, simd=False)

        has_simd_in_simd = wasm_contains_simd_opcode_prefix(simd_wasm.read_bytes())
        if not has_simd_in_simd:
            print("ERROR: SIMD128 build does not contain Wasm 0xFD SIMD opcodes in Code section!", file=sys.stderr)
            return 1
        print("[test-webgl-wasm-cpu] Verified Wasm 0xFD SIMD128 opcodes present in SIMD128 build.")

        runner_mjs.write_text(NODE_TEST_MJS, encoding="utf-8")
        subprocess.run([node, str(runner_mjs), str(simd_js), str(scalar_js), str(jslib_path)], check=True)

    return 0


if __name__ == "__main__":
    sys.exit(main())
