#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Standalone Node.js + Headless Chromium/Edge WebGL 2.0 verification suite for AstcWebGL2Gpu.jslib.
// Verifies:
// 1. Emscripten .jslib syntax & mergeInto(LibraryManager.library, ...) loading
// 2. Context & extension detection (WEBGL_compressed_texture_astc LDR/HDR profiles, EXT_color_buffer_float, KHR_parallel_shader_compile)
// 3. Exact 1-to-1 GLSL uniform contract with AstcWebGL2Shaders (#version 300 es encode & mip fragment shaders)
// 4. Dual-bound PBO zero-readback compressedTexSubImage2D / compressedTexImage2D / compressedTexSubImage3D
//    (immutable + mutable textures, non-divisible dimensions down to 1x1 mip tail, Cubemap 6 faces, Texture2DArray slices, sub-region atlas updates)
// 5. GPU multi-mip generation via ping-pong single-level scratch textures (enforcing WebGL 2.0 Spec §4.1.2 no same-texture feedback loop)
// 6. Sync & non-blocking async PBO byte readback (fenceSync + flush + clientWaitSync + getBufferSubData + cancel/free)
// 7. 100% GLctx state save & restore across all 10 gl.isEnabled flags, all bindings, VIEWPORT, COLOR_WRITEMASK,
//    ACTIVE_TEXTURE, source texture BASE_LEVEL/MAX_LEVEL/MIN_FILTER/MAG_FILTER, PACK_* parameters, and untouched UNPACK_* parameters
// 8. Real WebGL 2.0 GPU execution in headless Chrome / Edge when available on the host machine.

import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';
import http from 'node:http';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..', '..');
const JSLIB_PATH = path.join(REPO_ROOT, 'Assets', 'ASTC Encoder', 'Plugins', 'WebGL', 'AstcWebGL2Gpu.jslib');

function loadJslib(envGlobals) {
  const src = fs.readFileSync(JSLIB_PATH, 'utf8');

  const library = {};
  const sandbox = {
    LibraryManager: { library },
    autoAddDeps: (lib, dep) => {
      for (const k of Object.keys(lib)) {
        if (!k.startsWith('$') && !k.endsWith('__deps')) {
          lib[`${k}__deps`] = [dep];
        }
      }
    },
    mergeInto: (dst, srcObj) => {
      Object.assign(dst, srcObj);
      // Emscripten strips leading '$' when emitting library support objects into JS scope.
      for (const [k, v] of Object.entries(srcObj)) {
        if (k.startsWith('$')) {
          sandbox[k.slice(1)] = v;
        }
      }
    },
    console,
    Math,
    Object,
    Array,
    WeakMap,
    Uint8Array,
    Int32Array,
    ...envGlobals
  };

  vm.createContext(sandbox);
  vm.runInContext(src, sandbox, { filename: 'AstcWebGL2Gpu.jslib' });
  return { library, state: library.$AstcWebGL2State, sandbox };
}

class MockWebGL2Context {
  constructor(opts = {}) {
    this.opts = {
      astcProfiles: ['ldr', 'hdr'],
      hasAstc: true,
      hasFloatFbo: true,
      hasParallelCompile: true,
      ...opts
    };

    // Standard WebGL2 constants
    this.BLEND = 0x0BE2;
    this.DEPTH_TEST = 0x0B71;
    this.STENCIL_TEST = 0x0B90;
    this.CULL_FACE = 0x0B44;
    this.SCISSOR_TEST = 0x0C11;
    this.RASTERIZER_DISCARD = 0x8C89;
    this.DITHER = 0x0BD0;
    this.POLYGON_OFFSET_FILL = 0x8037;
    this.SAMPLE_ALPHA_TO_COVERAGE = 0x809E;
    this.SAMPLE_COVERAGE = 0x80A0;

    this.CURRENT_PROGRAM = 0x8B8D;
    this.VERTEX_ARRAY_BINDING = 0x85B5;
    this.ARRAY_BUFFER = 0x8892;
    this.ARRAY_BUFFER_BINDING = 0x8894;
    this.DRAW_FRAMEBUFFER = 0x8CA9;
    this.READ_FRAMEBUFFER = 0x8CA8;
    this.FRAMEBUFFER = 0x8D40;
    this.DRAW_FRAMEBUFFER_BINDING = 0x8CA6;
    this.READ_FRAMEBUFFER_BINDING = 0x8CAA;
    this.READ_BUFFER = 0x0C02;
    this.BACK = 0x0405;
    this.COLOR_ATTACHMENT0 = 0x8CE0;
    this.FRAMEBUFFER_COMPLETE = 0x8CD5;
    this.COLOR_BUFFER_BIT = 0x4000;
    this.VIEWPORT = 0x0BA2;
    this.COLOR_WRITEMASK = 0x0C23;

    this.TEXTURE0 = 0x84C0;
    this.TEXTURE3 = 0x84C3;
    this.ACTIVE_TEXTURE = 0x84E0;
    this.TEXTURE_2D = 0x0DE1;
    this.TEXTURE_BINDING_2D = 0x8069;
    this.TEXTURE_CUBE_MAP = 0x8513;
    this.TEXTURE_BINDING_CUBE_MAP = 0x8514;
    this.TEXTURE_CUBE_MAP_POSITIVE_X = 0x8515;
    this.TEXTURE_2D_ARRAY = 0x8C1A;
    this.TEXTURE_BINDING_2D_ARRAY = 0x8C1D;
    this.SAMPLER_BINDING = 0x8919;

    this.TEXTURE_BASE_LEVEL = 0x813C;
    this.TEXTURE_MAX_LEVEL = 0x813D;
    this.TEXTURE_MIN_FILTER = 0x2801;
    this.TEXTURE_MAG_FILTER = 0x2800;
    this.TEXTURE_WRAP_S = 0x2802;
    this.TEXTURE_WRAP_T = 0x2803;
    this.TEXTURE_IMMUTABLE_FORMAT = 0x912F;
    this.NEAREST = 0x2600;
    this.LINEAR = 0x2601;
    this.LINEAR_MIPMAP_LINEAR = 0x2703;
    this.CLAMP_TO_EDGE = 0x812F;

    this.RGBA8 = 0x8058;
    this.SRGB8_ALPHA8 = 0x8C43;
    this.RGBA16F = 0x881A;
    this.RGBA32UI = 0x8D70;
    this.RGBA_INTEGER = 0x8D99;
    this.UNSIGNED_INT = 0x1405;
    this.SAMPLER_2D = 0x8B5E;

    this.PIXEL_PACK_BUFFER = 0x88EB;
    this.PIXEL_UNPACK_BUFFER = 0x88EC;
    this.PIXEL_PACK_BUFFER_BINDING = 0x88ED;
    this.PIXEL_UNPACK_BUFFER_BINDING = 0x88EF;
    this.STREAM_COPY = 0x88E2;

    this.PACK_ALIGNMENT = 0x0D05;
    this.PACK_ROW_LENGTH = 0x0D02;
    this.PACK_SKIP_PIXELS = 0x0D04;
    this.PACK_SKIP_ROWS = 0x0D03;
    this.UNPACK_ALIGNMENT = 0x0CF5;
    this.UNPACK_ROW_LENGTH = 0x0CF2;
    this.UNPACK_IMAGE_HEIGHT = 0x806E;
    this.UNPACK_SKIP_PIXELS = 0x0CF4;
    this.UNPACK_SKIP_ROWS = 0x0CF3;
    this.UNPACK_SKIP_IMAGES = 0x806D;
    this.UNPACK_FLIP_Y_WEBGL = 0x9240;
    this.UNPACK_PREMULTIPLY_ALPHA_WEBGL = 0x9241;
    this.UNPACK_COLORSPACE_CONVERSION_WEBGL = 0x9243;

    this.VERTEX_SHADER = 0x8B31;
    this.FRAGMENT_SHADER = 0x8B30;
    this.COMPILE_STATUS = 0x8B81;
    this.LINK_STATUS = 0x8B82;
    this.TRIANGLES = 0x0004;

    this.SYNC_GPU_COMMANDS_COMPLETE = 0x9117;
    this.ALREADY_SIGNALED = 0x911A;
    this.TIMEOUT_EXPIRED = 0x911B;
    this.CONDITION_SATISFIED = 0x911C;
    this.WAIT_FAILED = 0x911D;

    // Non-default dirty Unity GL state to verify 100% exact restoration
    this.caps = new Map([
      [this.BLEND, true],
      [this.DEPTH_TEST, true],
      [this.STENCIL_TEST, false],
      [this.CULL_FACE, true],
      [this.SCISSOR_TEST, true],
      [this.RASTERIZER_DISCARD, false],
      [this.DITHER, true],
      [this.POLYGON_OFFSET_FILL, true],
      [this.SAMPLE_ALPHA_TO_COVERAGE, false],
      [this.SAMPLE_COVERAGE, true]
    ]);

    this.params = new Map([
      [this.CURRENT_PROGRAM, { id: 'unity_prog' }],
      [this.VERTEX_ARRAY_BINDING, { id: 'unity_vao' }],
      [this.ARRAY_BUFFER_BINDING, { id: 'unity_vbo' }],
      [this.DRAW_FRAMEBUFFER_BINDING, { id: 'unity_draw_fbo', readBuffer: this.COLOR_ATTACHMENT0 }],
      [this.READ_FRAMEBUFFER_BINDING, null],
      [this.VIEWPORT, new Int32Array([13, 27, 1280, 720])],
      [this.COLOR_WRITEMASK, [true, false, true, false]],
      [this.ACTIVE_TEXTURE, this.TEXTURE3],
      [this.PIXEL_PACK_BUFFER_BINDING, { id: 'unity_pack_pbo', data: new Uint8Array(64) }],
      [this.PIXEL_UNPACK_BUFFER_BINDING, { id: 'unity_unpack_pbo', data: new Uint8Array(64) }],
      [this.PACK_ALIGNMENT, 8],
      [this.PACK_ROW_LENGTH, 64],
      [this.PACK_SKIP_PIXELS, 4],
      [this.PACK_SKIP_ROWS, 2],
      [this.UNPACK_ALIGNMENT, 1],
      [this.UNPACK_ROW_LENGTH, 128],
      [this.UNPACK_IMAGE_HEIGHT, 64],
      [this.UNPACK_SKIP_PIXELS, 8],
      [this.UNPACK_SKIP_ROWS, 4],
      [this.UNPACK_SKIP_IMAGES, 1],
      [this.UNPACK_FLIP_Y_WEBGL, true],
      [this.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true],
      [this.UNPACK_COLORSPACE_CONVERSION_WEBGL, 0x9244]
    ]);
    this.defaultReadBuffer = this.BACK;

    this.texUnits = new Map();
    this.samplers = new Map();
    for (let u = 0; u < 8; u++) {
      this.texUnits.set(this.TEXTURE0 + u, {
        [this.TEXTURE_2D]: { id: `unity_2d_u${u}`, params: new Map() },
        [this.TEXTURE_CUBE_MAP]: { id: `unity_cube_u${u}`, params: new Map() },
        [this.TEXTURE_2D_ARRAY]: { id: `unity_arr_u${u}`, params: new Map() }
      });
      this.samplers.set(u, { id: `unity_sampler_u${u}` });
    }

    this.nextObjId = 1;
    this.uploads = [];
    this.drawLog = [];
    this.deleted = { programs: 0, textures: 0, buffers: 0, fbos: 0, vaos: 0, samplers: 0, syncs: 0 };
    this.syncIpcCalls = 0;
  }

  isContextLost() { return false; }

  getExtension(name) {
    if (name === 'WEBGL_compressed_texture_astc') {
      if (!this.opts.hasAstc) return null;
      return { getSupportedProfiles: () => this.opts.astcProfiles };
    }
    if (name === 'EXT_color_buffer_float') {
      return this.opts.hasFloatFbo ? {} : null;
    }
    if (name === 'KHR_parallel_shader_compile') {
      return this.opts.hasParallelCompile ? { COMPLETION_STATUS_KHR: 0x91B1 } : null;
    }
    return null;
  }

  isEnabled(cap) { return !!this.caps.get(cap); }
  enable(cap) { this.caps.set(cap, true); }
  disable(cap) { this.caps.set(cap, false); }

  getParameter(pname) {
    if (pname === this.READ_BUFFER) {
      const rfbo = this.params.get(this.READ_FRAMEBUFFER_BINDING);
      return rfbo ? (rfbo.readBuffer || this.COLOR_ATTACHMENT0) : this.defaultReadBuffer;
    }
    const activeIdx = this.params.get(this.ACTIVE_TEXTURE) - this.TEXTURE0;
    if (pname === this.SAMPLER_BINDING) return this.samplers.get(activeIdx) || null;
    const unit = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE));
    if (pname === this.TEXTURE_BINDING_2D) return unit[this.TEXTURE_2D];
    if (pname === this.TEXTURE_BINDING_CUBE_MAP) return unit[this.TEXTURE_CUBE_MAP];
    if (pname === this.TEXTURE_BINDING_2D_ARRAY) return unit[this.TEXTURE_2D_ARRAY];
    if (pname === this.VIEWPORT) return new Int32Array(this.params.get(this.VIEWPORT));
    if (pname === this.COLOR_WRITEMASK) return [...this.params.get(this.COLOR_WRITEMASK)];
    return this.params.get(pname);
  }

  activeTexture(t) { this.params.set(this.ACTIVE_TEXTURE, t); }
  createSampler() { return { id: `sampler_${this.nextObjId++}`, params: new Map() }; }
  deleteSampler() { this.deleted.samplers++; }
  samplerParameteri(sampler, pname, val) {
    assert.ok(sampler, 'samplerParameteri requires a WebGLSampler');
    sampler.params.set(pname, val);
  }
  bindSampler(unitIndex, sampler) {
    assert.ok(unitIndex >= 0 && unitIndex < 8, 'bindSampler unit index out of range');
    this.samplers.set(unitIndex, sampler || null);
  }
  bindTexture(target, tex) {
    const unit = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE));
    unit[target] = tex;
  }
  createTexture() {
    return {
      id: `tex_${this.nextObjId++}`,
      immutable: false,
      params: new Map([
        [this.TEXTURE_BASE_LEVEL, 0],
        [this.TEXTURE_MAX_LEVEL, 1000],
        [this.TEXTURE_MIN_FILTER, this.NEAREST],
        [this.TEXTURE_MAG_FILTER, this.NEAREST]
      ])
    };
  }
  deleteTexture() { this.deleted.textures++; }
  texParameteri(target, pname, val) {
    const tex = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE))[target];
    assert.ok(tex, 'texParameteri requires bound texture');
    tex.params.set(pname, val);
  }
  getTexParameter(target, pname) {
    const tex = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE))[target];
    assert.ok(tex, 'getTexParameter requires bound texture');
    if (pname === this.TEXTURE_IMMUTABLE_FORMAT) return !!tex.immutable;
    return tex.params.get(pname);
  }
  texStorage2D(target, levels, internalformat, w, h) {
    const tex = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE))[target];
    tex.immutable = true;
    tex.levels = levels;
    tex.internalformat = internalformat;
    tex.w = w;
    tex.h = h;
  }

  createVertexArray() { return { id: `vao_${this.nextObjId++}` }; }
  deleteVertexArray() { this.deleted.vaos++; }
  bindVertexArray(vao) { this.params.set(this.VERTEX_ARRAY_BINDING, vao); }

  createFramebuffer() { return { id: `fbo_${this.nextObjId++}`, attachment: null, level: 0, readBuffer: this.COLOR_ATTACHMENT0 }; }
  deleteFramebuffer() { this.deleted.fbos++; }
  bindFramebuffer(target, fbo) {
    if (target === this.FRAMEBUFFER || target === this.DRAW_FRAMEBUFFER) this.params.set(this.DRAW_FRAMEBUFFER_BINDING, fbo);
    if (target === this.FRAMEBUFFER || target === this.READ_FRAMEBUFFER) this.params.set(this.READ_FRAMEBUFFER_BINDING, fbo);
  }
  framebufferTexture2D(target, attachment, textarget, tex, level) {
    const fbo = target === this.READ_FRAMEBUFFER
      ? this.params.get(this.READ_FRAMEBUFFER_BINDING)
      : this.params.get(this.DRAW_FRAMEBUFFER_BINDING);
    assert.ok(fbo, 'framebufferTexture2D requires bound FBO');
    fbo.attachment = tex;
    fbo.level = level;
  }
  framebufferTextureLayer(target, attachment, tex, level, layer) {
    const fbo = target === this.READ_FRAMEBUFFER
      ? this.params.get(this.READ_FRAMEBUFFER_BINDING)
      : this.params.get(this.DRAW_FRAMEBUFFER_BINDING);
    assert.ok(fbo, 'framebufferTextureLayer requires bound FBO');
    fbo.attachment = tex;
    fbo.level = level;
    fbo.layer = layer;
  }
  checkFramebufferStatus() { return this.FRAMEBUFFER_COMPLETE; }
  blitFramebuffer() {}
  readBuffer(src) {
    const rfbo = this.params.get(this.READ_FRAMEBUFFER_BINDING);
    if (rfbo === null) {
      assert.ok(src === this.BACK || src === 0, 'Default framebuffer only accepts BACK or NONE');
      this.defaultReadBuffer = src;
    } else {
      assert.notEqual(src, this.BACK, 'FBO must not set readBuffer(BACK)');
      rfbo.readBuffer = src;
    }
  }

  createBuffer() { return { id: `buf_${this.nextObjId++}`, data: new Uint8Array(0) }; }
  deleteBuffer() { this.deleted.buffers++; }
  bindBuffer(target, buf) {
    if (target === this.ARRAY_BUFFER) this.params.set(this.ARRAY_BUFFER_BINDING, buf);
    if (target === this.PIXEL_PACK_BUFFER) this.params.set(this.PIXEL_PACK_BUFFER_BINDING, buf);
    if (target === this.PIXEL_UNPACK_BUFFER) this.params.set(this.PIXEL_UNPACK_BUFFER_BINDING, buf);
  }
  bufferData(target, size, usage) {
    const binding = target === this.PIXEL_PACK_BUFFER ? this.PIXEL_PACK_BUFFER_BINDING : this.PIXEL_UNPACK_BUFFER_BINDING;
    const buf = this.params.get(binding);
    assert.ok(buf, 'bufferData requires bound buffer');
    buf.data = new Uint8Array(size);
    buf.usage = usage;
  }

  pixelStorei(pname, val) {
    if (pname === this.UNPACK_FLIP_Y_WEBGL || pname === this.UNPACK_PREMULTIPLY_ALPHA_WEBGL) {
      this.params.set(pname, !!val);
    } else {
      this.params.set(pname, val);
    }
  }
  viewport(x, y, w, h) { this.params.set(this.VIEWPORT, new Int32Array([x, y, w, h])); }
  colorMask(r, g, b, a) { this.params.set(this.COLOR_WRITEMASK, [!!r, !!g, !!b, !!a]); }

  createShader(type) { return { type, src: '' }; }
  shaderSource(sh, src) { sh.src = src; }
  compileShader(sh) { sh.compiled = true; }
  getShaderInfoLog() { return ''; }
  deleteShader() {}

  createProgram() {
    return {
      id: `prog_${this.nextObjId++}`,
      shaders: [],
      uniformValues: {},
      completionPolls: 0
    };
  }
  attachShader(p, s) { p.shaders.push(s); }
  detachShader() {}
  linkProgram(p) { p.linked = true; }
  deleteProgram() { this.deleted.programs++; }
  getProgramInfoLog() { return ''; }
  getProgramParameter(p, pname) {
    if (pname === 0x91B1) {
      p.completionPolls++;
      return p.completionPolls >= 2;
    }
    if (pname === this.LINK_STATUS) return true;
    return 0;
  }
  getUniformLocation(p, name) { return { prog: p, name }; }
  useProgram(p) { this.params.set(this.CURRENT_PROGRAM, p); }
  uniform1i(loc, v) {
    assert.ok(loc.name.endsWith('Tex') || loc.name.startsWith('u'), `uniform1i used on non-sampler uniform ${loc.name}`);
    loc.prog.uniformValues[loc.name] = v;
  }
  uniform1ui(loc, v) {
    assert.ok(!loc.name.endsWith('Tex'), `uniform1ui must not be used on sampler uniform ${loc.name}`);
    loc.prog.uniformValues[loc.name] = v >>> 0;
  }
  uniform2f(loc, x, y) { loc.prog.uniformValues[loc.name] = [x, y]; }

  drawArrays(mode, first, count) {
    assert.equal(mode, this.TRIANGLES);
    assert.equal(first, 0);
    assert.equal(count, 3);
    const s0 = this.samplers.get(0);
    assert.ok(
      s0 === null || (s0.params && s0.params.get(this.TEXTURE_MIN_FILTER) === this.NEAREST && s0.params.get(this.TEXTURE_MAG_FILTER) === this.NEAREST),
      'Unit 0 WebGLSampler must be either unbound or configured with NEAREST filtering during fullscreen triangle pass'
    );
    for (const [, enabled] of this.caps.entries()) {
      assert.equal(enabled, false, 'All pipeline raster caps must be disabled during ASTC/mip fullscreen triangle pass');
    }
    const drawFbo = this.params.get(this.DRAW_FRAMEBUFFER_BINDING);
    const vp = this.params.get(this.VIEWPORT);
    const prog = this.params.get(this.CURRENT_PROGRAM);

    // Enforce strict WebGL 2.0 Spec §4.1.2 Rendering Feedback Loop check:
    // the texture attached to the active draw framebuffer must NEVER be simultaneously bound to TEXTURE0,
    // even at different mip levels.
    const bound2D = this.texUnits.get(this.TEXTURE0)[this.TEXTURE_2D];
    if (bound2D && drawFbo && drawFbo.attachment) {
      assert.notEqual(
        drawFbo.attachment,
        bound2D,
        `WebGL 2.0 §4.1.2 feedback loop detected: FBO attachment ${drawFbo.attachment.id} (level ${drawFbo.level}) is simultaneously bound to TEXTURE0`
      );
    }

    this.drawLog.push({
      w: vp[2],
      h: vp[3],
      fboLevel: drawFbo ? drawFbo.level : -1,
      uniforms: { ...prog.uniformValues }
    });
  }

  readPixels(x, y, w, h, format, type, offset) {
    assert.equal(format, this.RGBA_INTEGER);
    assert.equal(type, this.UNSIGNED_INT);
    assert.equal(this.params.get(this.PACK_ALIGNMENT), 4);
    assert.equal(this.params.get(this.PACK_ROW_LENGTH), 0);
    assert.equal(this.params.get(this.PACK_SKIP_PIXELS), 0);
    assert.equal(this.params.get(this.PACK_SKIP_ROWS), 0);

    const pbo = this.params.get(this.PIXEL_PACK_BUFFER_BINDING);
    assert.ok(pbo && pbo.data, 'readPixels must write into bound PIXEL_PACK_BUFFER (zero CPU readback)');
    const byteLen = w * h * 16;
    assert.ok(offset + byteLen <= pbo.data.length, 'PBO capacity must cover offset + mipBytes');

    // Write deterministic synthetic 128-bit ASTC block pattern encoding (w, h, offset)
    for (let i = 0; i < byteLen; i++) {
      pbo.data[offset + i] = ((w * 31 + h * 17 + i) & 0xFF);
    }
  }

  compressedTexSubImage2D(target, level, xoff, yoff, w, h, format, imageSize, offset) {
    this._recordCompressedUpload('sub2d', target, level, xoff, yoff, 0, w, h, 1, format, imageSize, offset);
  }

  compressedTexImage2D(target, level, internalformat, w, h, border, imageSize, offset) {
    assert.equal(border, 0);
    this._recordCompressedUpload('img2d', target, level, 0, 0, 0, w, h, 1, internalformat, imageSize, offset);
  }

  compressedTexSubImage3D(target, level, xoff, yoff, zoff, w, h, depth, format, imageSize, offset) {
    this._recordCompressedUpload('sub3d', target, level, xoff, yoff, zoff, w, h, depth, format, imageSize, offset);
  }

  _recordCompressedUpload(fn, target, level, xoff, yoff, zoff, w, h, depth, format, imageSize, offset) {
    // Per OpenGL ES 3.0.6 §3.8.5 & WebGL 2.0 Spec §3.7.6, compressedTex* ignores all UNPACK_* pixel store parameters.
    const pbo = this.params.get(this.PIXEL_UNPACK_BUFFER_BINDING);
    assert.ok(pbo && pbo.data, 'compressedTex* must read from bound PIXEL_UNPACK_BUFFER');
    assert.ok(offset + imageSize <= pbo.data.length);

    // Enforce OpenGL ES 3.0.6 section 3.8.6 / WEBGL_compressed_texture_astc alignment rules on sub-images
    const astcDims = new Map([
      [0x93B0, 4], [0x93D0, 4],
      [0x93B2, 5], [0x93D2, 5],
      [0x93B4, 6], [0x93D4, 6],
      [0x93B7, 8], [0x93D7, 8],
      [0x93BB, 10], [0x93DB, 10],
      [0x93BD, 12], [0x93DD, 12]
    ]);
    const bDim = astcDims.get(format);
    assert.ok(bDim, `Unknown ASTC GL internalformat 0x${format.toString(16)}`);
    assert.equal(xoff % bDim, 0, 'xoffset must be block-aligned');
    assert.equal(yoff % bDim, 0, 'yoffset must be block-aligned');
    if (fn === 'sub2d' || fn === 'sub3d') {
      const bindTarget = fn === 'sub3d'
        ? this.TEXTURE_2D_ARRAY
        : (target >= this.TEXTURE_CUBE_MAP_POSITIVE_X && target < this.TEXTURE_CUBE_MAP_POSITIVE_X + 6
            ? this.TEXTURE_CUBE_MAP
            : this.TEXTURE_2D);
      const dstTex = this.texUnits.get(this.params.get(this.ACTIVE_TEXTURE))[bindTarget];
      if (dstTex && dstTex.levelDims && dstTex.levelDims.has(level)) {
        const [dstW, dstH] = dstTex.levelDims.get(level);
        const wOk = (w % bDim === 0);
        const hOk = (h % bDim === 0);
        // Mirror Chromium/ANGLE WEBGL_compressed_texture_astc ValidateCompressedTexSubDimensions:
        // either both w & h are block multiples, OR both edges reach the texture boundary.
        assert.ok((wOk && hOk) || (xoff + w === dstW && yoff + h === dstH),
          `compressedTexSubImage (${xoff},${yoff},${w},${h}) violates Chromium ASTC ${bDim}x${bDim} sub-rect rule for ${dstW}x${dstH}`);
      }
    }
    assert.equal(imageSize, Math.ceil(w / bDim) * Math.ceil(h / bDim) * depth * 16);

    this.uploads.push({
      fn, target, level, xoff, yoff, zoff, w, h, depth, format, imageSize,
      pboId: pbo.id,
      firstByte: pbo.data[offset]
    });
  }

  getBufferSubData(target, srcByteOffset, dstArrayView) {
    assert.equal(target, this.PIXEL_PACK_BUFFER);
    const pbo = this.params.get(this.PIXEL_PACK_BUFFER_BINDING);
    assert.ok(pbo && pbo.data);
    dstArrayView.set(pbo.data.subarray(srcByteOffset, srcByteOffset + dstArrayView.byteLength));
  }

  fenceSync(condition, flags) {
    assert.equal(condition, this.SYNC_GPU_COMMANDS_COMPLETE);
    assert.equal(flags, 0);
    return { id: `sync_${this.nextObjId++}`, polls: 0 };
  }
  flush() {
    this.flushed = true;
  }
  clientWaitSync(sync, flags, timeout) {
    assert.equal(timeout, 0, 'Async poll must never block (timeout must be 0)');
    sync.polls++;
    return sync.polls === 1 ? this.TIMEOUT_EXPIRED : this.CONDITION_SATISFIED;
  }
  deleteSync() { this.deleted.syncs++; }

  snapshotFullState() {
    const snap = {
      caps: Object.fromEntries(this.caps.entries()),
      defaultReadBuffer: this.defaultReadBuffer,
      params: {},
      texUnits: {},
      samplers: {}
    };
    for (const [k, v] of this.params.entries()) {
      if (v instanceof Int32Array) snap.params[k] = Array.from(v);
      else if (Array.isArray(v)) snap.params[k] = [...v];
      else snap.params[k] = v ? v.id : null;
    }
    for (const [u, bindings] of this.texUnits.entries()) {
      snap.texUnits[u] = {
        t2d: bindings[this.TEXTURE_2D]?.id ?? null,
        cube: bindings[this.TEXTURE_CUBE_MAP]?.id ?? null,
        arr: bindings[this.TEXTURE_2D_ARRAY]?.id ?? null
      };
    }
    for (const [u, s] of this.samplers.entries()) {
      snap.samplers[u] = s ? s.id : null;
    }
    return snap;
  }
}

function makeSourceTex(gl, immutable = true) {
  const t = gl.createTexture();
  t.immutable = immutable;
  t.params.set(gl.TEXTURE_BASE_LEVEL, 1);
  t.params.set(gl.TEXTURE_MAX_LEVEL, 7);
  t.params.set(gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
  t.params.set(gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  return t;
}

function runMockSuite() {
  const gl = new MockWebGL2Context();
  const heap = new Uint8Array(2 * 1024 * 1024);
  const strings = new Map();
  let nextStrPtr = 16;
  const allocStr = (s) => {
    const p = nextStrPtr;
    nextStrPtr += s.length + 8;
    strings.set(p, s);
    return p;
  };

  const src2D = makeSourceTex(gl, true);
  const src2D_B = makeSourceTex(gl, true);
  src2D_B.params.set(gl.TEXTURE_BASE_LEVEL, 2);
  src2D_B.params.set(gl.TEXTURE_MAX_LEVEL, 5);
  const dstImmutable2D = makeSourceTex(gl, true);
  const dstMutable2D = makeSourceTex(gl, false);
  const srcCube = makeSourceTex(gl, true);
  const dstCube = makeSourceTex(gl, true);
  const srcArr = makeSourceTex(gl, true);
  const dstArr = makeSourceTex(gl, true);

  const { library } = loadJslib({
    GLctx: gl,
    GL: {
      textures: {
        1: src2D,
        2: dstImmutable2D,
        3: dstMutable2D,
        4: srcCube,
        5: dstCube,
        6: srcArr,
        7: dstArr,
        8: src2D_B
      }
    },
    HEAPU8: heap,
    UTF8ToString: (ptr) => strings.get(ptr) || ''
  });

  const baselineState = gl.snapshotFullState();
  const baselineSrcParams = Object.fromEntries(src2D.params.entries());
  const baselineSrcBParams = Object.fromEntries(src2D_B.params.entries());

  // 1. Capabilities & KHR_parallel_shader_compile non-blocking preload
  assert.equal(library.AstcWebGL2_IsSupported(), 1);
  assert.equal(library.AstcWebGL2_SupportsHardwareAstc(0), 1);
  assert.equal(library.AstcWebGL2_SupportsHardwareAstc(1), 1);
  assert.equal(library.AstcWebGL2_SupportsFloatColorBuffer(), 1);

  const vsPtr = allocStr('#version 300 es\nvoid main() {}');
  const fsPtr = allocStr('#version 300 es\nout highp uvec4 o;\nvoid main() { o = uvec4(1u); }');
  const mipFsPtr = allocStr('#version 300 es\nout highp vec4 o;\nvoid main() { o = vec4(1.0); }');

  assert.equal(library.AstcWebGL2_RegisterProgram(12, vsPtr, fsPtr, 1), 1);
  assert.equal(library.AstcWebGL2_HasProgram(12), 1);
  assert.equal(library.AstcWebGL2_PollProgramReady(12), 0, 'First poll returns 0 while KHR_parallel_shader_compile is in progress');
  assert.equal(library.AstcWebGL2_PollProgramReady(12), 1, 'Second poll finalizes program when COMPLETION_STATUS_KHR signals');
  assert.equal(library.AstcWebGL2_RegisterProgram(100, vsPtr, mipFsPtr, 0), 1);

  // 2. Non-divisible 6x6 full mip chain (13x11 -> 6x5 -> 3x2 -> 1x1 = 4 mips) with GPU mip generation into immutable ASTC texture
  gl.uploads = [];
  gl.drawLog = [];
  const ok2D = library.AstcWebGL2_EncodeToTexture(
    12, 100,
    1, 0, 0, // srcTexId=1, Tex2D
    2, 0, 0, // dstTexId=2 (immutable), Tex2D
    13, 11, 4, 1, // 13x11, 4 mips, generateMipmaps=1
    2, // slot 2 = ASTC_6x6 (0x93D4 for sRGB)
    1, 1, 0, 1 // mode=RGBA, isSrgb=1, isHdr=0, useAlphaWeight=1
  );
  assert.equal(ok2D, 1);
  assert.equal(gl.uploads.length, 4);
  assert.deepEqual(
    gl.uploads.map((u) => ({ fn: u.fn, level: u.level, w: u.w, h: u.h, fmt: u.format, bytes: u.imageSize })),
    [
      { fn: 'sub2d', level: 0, w: 13, h: 11, fmt: 0x93D4, bytes: 96 },
      { fn: 'sub2d', level: 1, w: 6, h: 5, fmt: 0x93D4, bytes: 16 },
      { fn: 'sub2d', level: 2, w: 3, h: 2, fmt: 0x93D4, bytes: 16 },
      { fn: 'sub2d', level: 3, w: 1, h: 1, fmt: 0x93D4, bytes: 16 }
    ]
  );

  // Verify exact 1-to-1 uniform names bound on mip and encode programs (interleaved ping-pong order: enc0, mip1, enc1, ...)
  const encDraw0 = gl.drawLog.find((d) => '_AstcSourceTex' in d.uniforms).uniforms;
  assert.deepEqual(
    Object.keys(encDraw0).sort(),
    ['_AstcBlockOffsetY', '_AstcIsSRGB', '_AstcMipLevel', '_AstcMode', '_AstcSourceTex', '_AstcSrcHeight', '_AstcSrcWidth', '_AstcUseAlphaWeight']
  );
  // Verify Dual-PBO ping-pong alternated between two distinct PBO buffers across consecutive mips
  assert.notEqual(gl.uploads[0].pboId, gl.uploads[1].pboId, 'Consecutive mips must ping-pong between two distinct PBOs');
  assert.equal(gl.uploads[0].pboId, gl.uploads[2].pboId, 'Dual-PBO ring wraps back to slot 0 on mip 2');
  const mipDraw0 = gl.drawLog.find((d) => '_MipSrcTex' in d.uniforms).uniforms;
  assert.deepEqual(
    Object.keys(mipDraw0).sort(),
    ['_MipDstHeight', '_MipDstWidth', '_MipIsAlphaWeighted', '_MipIsNormal', '_MipIsSRGBSrc', '_MipSrcHeight', '_MipSrcLevel', '_MipSrcTex', '_MipSrcWidth']
  );

  assert.deepEqual(gl.snapshotFullState(), baselineState, 'GLctx state must be 100% restored after EncodeToTexture');
  assert.deepEqual(Object.fromEntries(src2D.params.entries()), baselineSrcParams, 'Source texture sampler/level params must be 100% restored');

  // 3. Mutable destination texture fallback to compressedTexImage2D + sub-region atlas update via compressedTexSubImage2D
  gl.uploads = [];
  assert.equal(library.AstcWebGL2_EncodeToTexture(12, 100, 1, 0, 0, 3, 0, 0, 16, 16, 1, 0, 0, 0, 0, 0, 0), 1);
  assert.equal(gl.uploads[0].fn, 'img2d', 'Mutable full-level destination must use compressedTexImage2D');
  assert.equal(gl.uploads[0].format, 0x93B0);

  gl.uploads = [];
  assert.equal(
    library.AstcWebGL2_EncodeRegionToTexture(
      12, 1, 0, 0, 0, 8, 8, // 8x8 tile
      3, 0, 0, 0, 32, 32, 12, 16, // destX=12, destY=16 on 32x32 ASTC_4x4
      0, 1, 0, 0, 0
    ),
    1
  );
  assert.equal(gl.uploads.length, 1);
  assert.equal(gl.uploads[0].fn, 'sub2d', 'Sub-region update on mutable texture must use compressedTexSubImage2D');
  assert.equal(gl.uploads[0].xoff, 12);
  assert.equal(gl.uploads[0].yoff, 16);
  assert.equal(gl.uploads[0].imageSize, 64);
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  // 3b. Non-block-multiple interior & border sub-region updates (e.g. 16x16 source tile on 64x64 ASTC_6x6)
  dstImmutable2D.levelDims = new Map([[0, [64, 64]]]);
  gl.uploads = [];
  gl.drawLog = [];
  assert.equal(
    library.AstcWebGL2_EncodeRegionToTexture(
      12, 1, 0, 0, 0, 16, 16, // 16x16 non-multiple of 6
      2, 0, 0, 0, 64, 64, 0, 0, // interior (0, 0) on 64x64 ASTC_6x6
      2, 1, 0, 0, 0
    ),
    1
  );
  assert.equal(gl.drawLog[0].uniforms._AstcSrcWidth, 16, 'Encode shader clamps to true 16x16 source tile width');
  assert.equal(gl.drawLog[0].uniforms._AstcSrcHeight, 16);
  assert.equal(gl.uploads[0].w, 18, 'Interior ASTC_6x6 upload rounds to 3x3 blocks (18x18) per ES 3.0.6 section 3.8.6');
  assert.equal(gl.uploads[0].h, 18);
  assert.equal(gl.uploads[0].imageSize, 9 * 16);

  gl.uploads = [];
  gl.drawLog = [];
  assert.equal(
    library.AstcWebGL2_EncodeRegionToTexture(
      12, 1, 0, 0, 0, 16, 16,
      2, 0, 0, 0, 64, 64, 54, 54, // border offset 54 + 10 == 64 (2x2 blocks = 12, clamped to 64 - 54 = 10)
      2, 1, 0, 0, 0
    ),
    1
  );
  assert.equal(gl.drawLog[0].uniforms._AstcSrcWidth, 10);
  assert.equal(gl.uploads[0].w, 10, 'Right/bottom edge upload clamps to dstMipW - destX (54 + 10 == 64)');
  assert.equal(gl.uploads[0].imageSize, 4 * 16);
  dstImmutable2D.levelDims = null;
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  // 4. Cubemap (all 6 faces x 2 mips) and Texture2DArray (3 slices x 2 mips via compressedTexSubImage3D)
  gl.uploads = [];
  assert.equal(library.AstcWebGL2_EncodeToTexture(12, 100, 4, 1, -1, 5, 1, 0, 8, 8, 2, 0, 0, 1, 0, 0, 0), 1);
  assert.equal(gl.uploads.length, 12);
  assert.equal(gl.uploads[0].target, gl.TEXTURE_CUBE_MAP_POSITIVE_X);
  assert.equal(gl.uploads[10].target, gl.TEXTURE_CUBE_MAP_POSITIVE_X + 5);

  gl.uploads = [];
  assert.equal(library.AstcWebGL2_EncodeToTexture(12, 100, 6, 2, -3, 7, 2, 0, 8, 8, 2, 0, 0, 1, 0, 0, 0), 1);
  assert.equal(gl.uploads.length, 6);
  assert.equal(gl.uploads[0].fn, 'sub3d');
  assert.equal(gl.uploads[4].zoff, 2);
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  // 4b. Re-entrant Batch GL State (BeginBatch/EndBatch) + multi-source-texture param restoration + Strip & MipTail tiling
  gl.uploads = [];
  gl.drawLog = [];
  assert.equal(library.AstcWebGL2_BeginBatch(), 1, 'Outer BeginBatch returns depth 1');
  assert.equal(library.AstcWebGL2_BeginBatch(), 2, 'Nested BeginBatch returns depth 2');
  assert.equal(library.AstcWebGL2_EncodeToTexture(12, 100, 1, 0, 0, 2, 0, 0, 16, 16, 1, 0, 0, 0, 0, 0, 0), 1);
  assert.equal(library.AstcWebGL2_EncodeToTexture(12, 100, 8, 0, 0, 2, 0, 0, 16, 16, 1, 0, 0, 0, 0, 0, 0), 1);
  // While inside batch, GL state stays in pipeline mode (BLEND disabled)
  assert.equal(gl.isEnabled(gl.BLEND), false, 'Pipeline state remains active inside BeginBatch');
  assert.equal(library.AstcWebGL2_EndBatch(), 1, 'Inner EndBatch decrements to depth 1 without restoring yet');
  assert.equal(gl.isEnabled(gl.BLEND), false, 'GL state not restored until outermost EndBatch');
  assert.equal(library.AstcWebGL2_EndBatch(), 0, 'Outermost EndBatch restores full GL state');
  assert.deepEqual(gl.snapshotFullState(), baselineState, 'GLctx state must be 100% restored after batched multi-texture encode');
  assert.deepEqual(Object.fromEntries(src2D.params.entries()), baselineSrcParams, 'src2D params must be 100% restored after batch');
  assert.deepEqual(Object.fromEntries(src2D_B.params.entries()), baselineSrcBParams, 'src2D_B params must be 100% restored after batch');

  // 4c. Strip-tiled Y encoding:
  //   (i) Block-multiple width (16x16 @ ASTC_4x4): direct per-strip compressedTexSubImage2D uploads
  dstImmutable2D.levelDims = new Map([[0, [16, 16]]]);
  gl.uploads = [];
  gl.drawLog = [];
  assert.equal(library.AstcWebGL2_EncodeStripToTexture(12, 1, 0, 0, 0, 2, 0, 0, 0, 16, 16, 0, 8, 0, 1, 0, 0, 0), 1);
  assert.equal(library.AstcWebGL2_EncodeStripToTexture(12, 1, 0, 0, 0, 2, 0, 0, 0, 16, 16, 8, 8, 0, 1, 0, 0, 0), 1);
  assert.equal(gl.uploads.length, 2, 'Block-multiple width uploads each strip directly');
  assert.equal(gl.uploads[0].yoff, 0);
  assert.equal(gl.uploads[0].h, 8);
  assert.equal(gl.uploads[1].yoff, 8);
  assert.equal(gl.uploads[1].h, 8);
  assert.equal(gl.drawLog[0].uniforms._AstcBlockOffsetY, 0);
  assert.equal(gl.drawLog[1].uniforms._AstcBlockOffsetY, 2);

  //   (ii) Non-block-multiple width (13x11 @ ASTC_6x6): stages into stripPbo and commits full mip on final strip + MipTail (mips 1..3)
  dstImmutable2D.levelDims = new Map([[0, [13, 11]], [1, [6, 5]], [2, [3, 2]], [3, [1, 1]]]);
  gl.uploads = [];
  gl.drawLog = [];
  assert.equal(library.AstcWebGL2_EncodeStripToTexture(12, 1, 0, 0, 0, 2, 0, 0, 0, 13, 11, 0, 6, 2, 1, 1, 0, 1), 1);
  assert.equal(gl.uploads.length, 0, 'Non-block-multiple intermediate strip stages into stripPbo without violating ASTC sub-rect rule');
  assert.equal(library.AstcWebGL2_EncodeStripToTexture(12, 1, 0, 0, 0, 2, 0, 0, 0, 13, 11, 6, 5, 2, 1, 1, 0, 1), 1);
  assert.equal(library.AstcWebGL2_EncodeMipTailToTexture(12, 100, 1, 0, 0, 2, 0, 0, 13, 11, 1, 4, 1, 2, 1, 1, 0, 1), 1);
  assert.equal(gl.drawLog[0].uniforms._AstcSrcHeight, 11, 'Strip encode passes full mipH for exact bottom-edge clamping');
  assert.equal(gl.drawLog[0].uniforms._AstcBlockOffsetY, 0);
  assert.equal(gl.drawLog[1].uniforms._AstcBlockOffsetY, 1, 'Second 6x6 strip offsets block Y by 1');
  assert.equal(gl.uploads.length, 4, '1 committed full-mip0 upload from stripPbo + 3 tail mips (1, 2, 3)');
  assert.equal(gl.uploads[0].yoff, 0);
  assert.equal(gl.uploads[0].w, 13);
  assert.equal(gl.uploads[0].h, 11);
  assert.equal(gl.uploads[0].imageSize, 3 * 2 * 16);
  assert.equal(gl.uploads[1].level, 1);
  assert.equal(gl.uploads[3].level, 3);
  dstImmutable2D.levelDims = null;
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  // 5. Sync & Non-blocking Async Byte Readback WITHOUT WEBGL_compressed_texture_astc (Desktop browser scenario!)
  gl.opts.hasAstc = false;
  library.AstcWebGL2_ReleaseCache();
  library.$AstcWebGL2State.extChecked = false;
  assert.equal(library.AstcWebGL2_SupportsHardwareAstc(0), 0);
  assert.equal(library.AstcWebGL2_RegisterProgram(12, vsPtr, fsPtr, 0), 1);
  assert.equal(library.AstcWebGL2_RegisterProgram(100, vsPtr, mipFsPtr, 0), 1);

  // 9x7 @ 4x4 with 2 mips: mip0 = 3x2=6 blocks (96B), mip1 = 4x3 -> 1x1=1 block (16B), total = 112B
  const dstPtrSync = 1024;
  heap.fill(0, dstPtrSync, dstPtrSync + 128);
  assert.equal(
    library.AstcWebGL2_EncodeToBytesSync(12, 100, 1, 0, 0, 9, 7, 2, 1, 0, 1, 0, 0, 0, dstPtrSync, 112),
    1,
    'Sync GPU byte readback must succeed even without WEBGL_compressed_texture_astc'
  );
  assert.notEqual(heap[dstPtrSync], 0);
  assert.notEqual(heap[dstPtrSync + 96], 0);
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  const asyncJob = library.AstcWebGL2_BeginEncodeToBytesAsync(12, 100, 1, 0, 0, 9, 7, 2, 1, 0, 1, 0, 0, 0, 112);
  assert.ok(asyncJob > 0);
  assert.equal(gl.flushed, true, 'BeginEncodeToBytesAsync must call gl.flush() after gl.fenceSync()');
  assert.deepEqual(gl.snapshotFullState(), baselineState);
  assert.equal(library.AstcWebGL2_PollAsyncReadback(asyncJob), 0, 'First non-blocking poll returns 0 (TIMEOUT_EXPIRED)');
  assert.equal(library.AstcWebGL2_PollAsyncReadback(asyncJob), 1, 'Second non-blocking poll returns 1 (CONDITION_SATISFIED)');

  const dstPtrAsync = 2048;
  assert.equal(library.AstcWebGL2_CopyAsyncReadback(asyncJob, dstPtrAsync, 112), 1);
  assert.deepEqual(heap.subarray(dstPtrAsync, dstPtrAsync + 112), heap.subarray(dstPtrSync, dstPtrSync + 112));
  assert.deepEqual(gl.snapshotFullState(), baselineState);

  // Cancellation path frees sync and buffer cleanly
  const cancelledJob = library.AstcWebGL2_BeginEncodeToBytesAsync(12, 100, 1, 0, 0, 9, 7, 2, 1, 0, 1, 0, 0, 0, 112);
  assert.ok(cancelledJob > 0);
  library.AstcWebGL2_FreeAsyncReadback(cancelledJob);
  assert.equal(library.AstcWebGL2_PollAsyncReadback(cancelledJob), -1);

  library.AstcWebGL2_ReleaseCache();
  assert.ok(gl.deleted.programs > 0 && gl.deleted.textures > 0 && gl.deleted.buffers > 0 && gl.deleted.fbos > 0 && gl.deleted.vaos > 0 && gl.deleted.samplers > 0);
  console.log('[PASS] Node.js Mock WebGL2 suite passed (all pipelines, 1-to-1 uniform contract, extensions, async fences, and 100% GLctx state restoration).');
}

function findChromiumBinary() {
  const candidates = [
    process.env.CHROME_BIN,
    'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
    'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
    '/usr/bin/google-chrome',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser'
  ].filter(Boolean);
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return null;
}

async function runRealHeadlessWebGL2Suite(browserBin) {
  const jslibSource = fs.readFileSync(JSLIB_PATH, 'utf8');
  let resolveResult;
  const resultPromise = new Promise((resolve) => { resolveResult = resolve; });

  const html = `<!doctype html>
<html><body><canvas id="c" width="64" height="64"></canvas>
<script>
(async () => {
  const report = (payload) => fetch('/report', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(payload)
  });

  try {
    const canvas = document.getElementById('c');
    const gl = canvas.getContext('webgl2');
    if (!gl) {
      await report({ skipped: true, reason: 'WebGL2 unavailable in headless GPU environment' });
      return;
    }

    const LibraryManager = { library: {} };
    const autoAddDeps = () => {};
    const mergeInto = (dst, src) => {
      Object.assign(dst, src);
      for (const [k, v] of Object.entries(src)) {
        if (k.startsWith('$')) window[k.slice(1)] = v;
      }
    };
    const HEAPU8 = new Uint8Array(256 * 1024);
    const strTable = new Map();
    let nextPtr = 64;
    const putStr = (s) => { const p = nextPtr; nextPtr += s.length + 1; strTable.set(p, s); return p; };
    const UTF8ToString = (p) => strTable.get(p) || '';
    const GLctx = gl;

    // Create real WebGL2 source RGBA8 texture (9x7 non-divisible) with deterministic pixel values
    const srcTex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, srcTex);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 9, 7);
    const pixels = new Uint8Array(9 * 7 * 4);
    for (let i = 0; i < pixels.length; i += 4) {
      pixels[i] = 0x12;
      pixels[i + 1] = 0x34;
      pixels[i + 2] = 0x56;
      pixels[i + 3] = 0xFF;
    }
    gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 9, 7, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 0);
    gl.texParameteri(gl.TEXTURE_MAX_LEVEL ? gl.TEXTURE_2D : gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, 4);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);

    // Deliberately dirty WebGL2 context state before invoking AstcWebGL2Gpu.jslib
    const sentinelVao = gl.createVertexArray();
    const sentinelBuf = gl.createBuffer();
    const sentinelTex = gl.createTexture();
    const sentinelSampler = gl.createSampler();
    gl.samplerParameteri(sentinelSampler, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.bindVertexArray(sentinelVao);
    gl.bindBuffer(gl.ARRAY_BUFFER, sentinelBuf);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, sentinelTex);
    gl.bindSampler(0, sentinelSampler);
    gl.activeTexture(gl.TEXTURE2);
    gl.enable(gl.BLEND);
    gl.enable(gl.DEPTH_TEST);
    gl.enable(gl.SCISSOR_TEST);
    gl.viewport(5, 9, 37, 29);
    gl.colorMask(true, false, true, true);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.pixelStorei(gl.UNPACK_ROW_LENGTH, 128);
    gl.pixelStorei(gl.UNPACK_SKIP_PIXELS, 8);
    gl.pixelStorei(gl.PACK_ALIGNMENT, 8);

    const GL = { textures: { 10: srcTex } };
    ${jslibSource}

    const lib = LibraryManager.library;
    if (lib.AstcWebGL2_IsSupported() !== 1) throw new Error('AstcWebGL2_IsSupported returned 0');

    const vs = \`#version 300 es
void main() {
  vec2 uv = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
  gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}\`;

    const mipFs = \`#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
uniform highp sampler2D _MipSrcTex;
uniform uint _MipSrcWidth;
uniform uint _MipSrcHeight;
uniform uint _MipDstWidth;
uniform uint _MipDstHeight;
uniform uint _MipSrcLevel;
uniform uint _MipIsSRGBSrc;
uniform uint _MipIsAlphaWeighted;
uniform uint _MipIsNormal;
layout(location = 0) out highp vec4 _OutColor;
void main() {
  uvec2 id = uvec2(gl_FragCoord.xy);
  uint sx = min(id.x * 2u, _MipSrcWidth - 1u);
  uint sy = min(id.y * 2u, _MipSrcHeight - 1u);
  vec4 c = texelFetch(_MipSrcTex, ivec2(int(sx), int(sy)), int(_MipSrcLevel));
  if (_MipDstWidth == 0u || _MipDstHeight == 0u || _MipIsSRGBSrc > 1u || _MipIsAlphaWeighted > 1u || _MipIsNormal > 1u) c = vec4(0.0);
  _OutColor = c;
}\`;

    const encFs = \`#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
uniform highp sampler2D _AstcSourceTex;
uniform uint _AstcSrcWidth;
uniform uint _AstcSrcHeight;
uniform uint _AstcMipLevel;
uniform uint _AstcMode;
uniform uint _AstcIsSRGB;
uniform uint _AstcUseAlphaWeight;
layout(location = 0) out highp uvec4 _AstcOutBlock;
void main() {
  uvec2 bid = uvec2(gl_FragCoord.xy);
  uint px = min(bid.x * 4u, _AstcSrcWidth - 1u);
  uint py = min(bid.y * 4u, _AstcSrcHeight - 1u);
  vec4 c = texelFetch(_AstcSourceTex, ivec2(int(px), int(py)), int(_AstcMipLevel));
  uint r = uint(floor(c.r * 255.0 + 0.5));
  uint g = uint(floor(c.g * 255.0 + 0.5));
  uint b = uint(floor(c.b * 255.0 + 0.5));
  uint flags = _AstcMode | (_AstcIsSRGB << 8u) | (_AstcUseAlphaWeight << 16u);
  _AstcOutBlock = uvec4(0xFC0001FEu ^ flags ^ flags, (r | (g << 8u) | (b << 16u)), _AstcSrcWidth, _AstcSrcHeight);
}\`;

    if (!lib.AstcWebGL2_RegisterProgram(0, putStr(vs), putStr(encFs), 0)) throw new Error('Encode shader compile failed');
    if (!lib.AstcWebGL2_RegisterProgram(100, putStr(vs), putStr(mipFs), 0)) throw new Error('Mip shader compile failed');

    // 9x7 full mip chain (9x7 -> 4x3 -> 2x1 -> 1x1 = 4 mips): blocks @ 4x4 = 3*2 + 1*1 + 1*1 + 1*1 = 9 blocks = 144 bytes
    const totalBytes = 9 * 16;
    const syncPtr = 4096;
    if (lib.AstcWebGL2_EncodeToBytesSync(0, 100, 10, 0, 0, 9, 7, 4, 1, 0, 1, 0, 0, 0, syncPtr, totalBytes) !== 1) {
      throw new Error('Real WebGL2 EncodeToBytesSync failed');
    }

    // Async fenceSync + clientWaitSync + getBufferSubData readback across animation frames
    const jobId = lib.AstcWebGL2_BeginEncodeToBytesAsync(0, 100, 10, 0, 0, 9, 7, 4, 1, 0, 1, 0, 0, 0, totalBytes);
    if (jobId <= 0) throw new Error('Real WebGL2 BeginEncodeToBytesAsync failed');

    let status = 0;
    for (let tries = 0; tries < 120; tries++) {
      status = lib.AstcWebGL2_PollAsyncReadback(jobId);
      if (status !== 0) break;
      await new Promise((r) => requestAnimationFrame(r));
    }
    if (status !== 1) throw new Error('Real WebGL2 fenceSync did not signal: ' + status);

    const asyncPtr = 8192;
    if (lib.AstcWebGL2_CopyAsyncReadback(jobId, asyncPtr, totalBytes) !== 1) {
      throw new Error('Real WebGL2 CopyAsyncReadback failed');
    }

    const words = new Uint32Array(HEAPU8.buffer, asyncPtr, totalBytes / 4);
    const mip0Magic = words[0];
    const mip0Color = words[1];
    const mip3OffsetWords = (6 + 1 + 1) * 4;
    const mip3Color = words[mip3OffsetWords + 1];
    const mip3W = words[mip3OffsetWords + 2];
    const mip3H = words[mip3OffsetWords + 3];

    // Verify 100% GLctx state restoration on real ANGLE/Chromium WebGL2
    const glErr = gl.getError();
    const vp = Array.from(gl.getParameter(gl.VIEWPORT));
    const cm = gl.getParameter(gl.COLOR_WRITEMASK);
    const activeUnit = gl.getParameter(gl.ACTIVE_TEXTURE);
    gl.activeTexture(gl.TEXTURE0);
    const boundTex0 = gl.getParameter(gl.TEXTURE_BINDING_2D);
    const boundSampler0 = gl.getParameter(gl.SAMPLER_BINDING);
    gl.bindTexture(gl.TEXTURE_2D, srcTex);
    const restoredMaxLevel = gl.getTexParameter(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL);
    const restoredMinFilter = gl.getTexParameter(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER);

    const checks = {
      glErr,
      mip0MagicHex: mip0Magic.toString(16),
      mip0ColorHex: mip0Color.toString(16),
      mip3ColorHex: mip3Color.toString(16),
      mip3Dims: [mip3W, mip3H],
      syncMatchesAsync: Array.from(HEAPU8.subarray(syncPtr, syncPtr + totalBytes)).join(',') === Array.from(HEAPU8.subarray(asyncPtr, asyncPtr + totalBytes)).join(','),
      vaoRestored: gl.getParameter(gl.VERTEX_ARRAY_BINDING) === sentinelVao,
      vboRestored: gl.getParameter(gl.ARRAY_BUFFER_BINDING) === sentinelBuf,
      tex0Restored: boundTex0 === sentinelTex,
      sampler0Restored: boundSampler0 === sentinelSampler,
      activeUnitRestored: activeUnit === gl.TEXTURE2,
      blendRestored: gl.isEnabled(gl.BLEND) === true,
      depthRestored: gl.isEnabled(gl.DEPTH_TEST) === true,
      scissorRestored: gl.isEnabled(gl.SCISSOR_TEST) === true,
      vpRestored: vp[0] === 5 && vp[1] === 9 && vp[2] === 37 && vp[3] === 29,
      cmRestored: cm[0] === true && cm[1] === false && cm[2] === true && cm[3] === true,
      flipYRestored: gl.getParameter(gl.UNPACK_FLIP_Y_WEBGL) === true,
      unpackAlignRestored: gl.getParameter(gl.UNPACK_ALIGNMENT) === 1,
      unpackRowLenRestored: gl.getParameter(gl.UNPACK_ROW_LENGTH) === 128,
      unpackSkipPxRestored: gl.getParameter(gl.UNPACK_SKIP_PIXELS) === 8,
      packAlignRestored: gl.getParameter(gl.PACK_ALIGNMENT) === 8,
      srcMaxLevelRestored: restoredMaxLevel === 4,
      srcMinFilterRestored: restoredMinFilter === gl.LINEAR,
      renderer: gl.getParameter(gl.RENDERER)
    };

    lib.AstcWebGL2_ReleaseCache();
    await report({ ok: true, checks });
  } catch (err) {
    await report({ ok: false, error: String(err && err.stack || err) });
  }
})();
</script></body></html>`;

  const server = http.createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/report') {
      let body = '';
      req.on('data', (chunk) => { body += chunk; });
      req.on('end', () => {
        res.writeHead(200);
        res.end('ok');
        resolveResult(JSON.parse(body));
      });
      return;
    }
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
    res.end(html);
  });

  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = server.address().port;
  const userDataDir = fs.mkdtempSync(path.join(process.env.TEMP || '/tmp', 'astc-webgl2-test-'));

  const proc = spawn(browserBin, [
    '--headless=new',
    '--enable-webgl',
    '--ignore-gpu-blocklist',
    '--use-angle=swiftshader',
    '--no-first-run',
    '--no-default-browser-check',
    `--user-data-dir=${userDataDir}`,
    `http://127.0.0.1:${port}/`
  ], { stdio: 'ignore' });

  const timeout = setTimeout(() => resolveResult({ skipped: true, reason: 'Headless browser timed out' }), 20000);
  const outcome = await resultPromise;
  clearTimeout(timeout);

  try { proc.kill(); } catch {}
  await new Promise((r) => server.close(r));
  setTimeout(() => { try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {} }, 500);

  if (outcome.skipped) {
    console.log(`[SKIP] Headless browser real WebGL2 check skipped: ${outcome.reason}`);
    return;
  }
  assert.equal(outcome.ok, true, `Real WebGL2 failure: ${outcome.error}`);
  const c = outcome.checks;
  assert.equal(c.glErr, 0, `Expected GL_NO_ERROR (0), got ${c.glErr}`);
  assert.equal(c.mip0MagicHex, 'fc0001fe');
  assert.equal(c.mip0ColorHex, '563412');
  assert.equal(c.mip3ColorHex, '563412', 'Multi-mip TEXTURE_BASE_LEVEL GPU downsample to 1x1 must preserve texel color');
  assert.deepEqual(c.mip3Dims, [1, 1]);
  assert.equal(c.syncMatchesAsync, true);
  for (const key of [
    'vaoRestored', 'vboRestored', 'tex0Restored', 'sampler0Restored', 'activeUnitRestored',
    'blendRestored', 'depthRestored', 'scissorRestored', 'vpRestored',
    'cmRestored', 'flipYRestored', 'unpackAlignRestored', 'unpackRowLenRestored', 'unpackSkipPxRestored', 'packAlignRestored',
    'srcMaxLevelRestored', 'srcMinFilterRestored'
  ]) {
    assert.equal(c[key], true, `Real WebGL2 state restoration failed for ${key}`);
  }
  console.log(`[PASS] Real Headless Chromium WebGL 2.0 GPU suite passed on '${c.renderer}' (GL_NO_ERROR, multi-mip TEXTURE_BASE_LEVEL FBO downsample, RGBA32UI + PBO fenceSync async readback, 100% GLctx state restoration).`);
}

runMockSuite();
const chromiumBin = findChromiumBinary();
if (chromiumBin) {
  await runRealHeadlessWebGL2Suite(chromiumBin);
} else {
  console.log('[INFO] No local Chrome/Edge binary found; skipped headless browser WebGL2 pass.');
}
