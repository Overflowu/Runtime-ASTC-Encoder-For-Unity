// SPDX-License-Identifier: MIT
// Zero-readback WebGL 2.0 GPU ASTC encoding pipeline (#version 300 es fullscreen triangle
// fragment shader -> GL_RGBA32UI FBO -> dual-bound PIXEL_PACK_BUFFER / PIXEL_UNPACK_BUFFER
// -> compressedTexSubImage2D/3D, plus non-blocking fenceSync + getBufferSubData async readback).

var AstcWebGL2GpuLibrary = {
  $AstcWebGL2State: {
    gl: null,
    extChecked: false,
    astcExt: null,
    supportsAstcLdr: false,
    supportsAstcHdr: false,
    hasColorBufferFloat: false,
    parallelCompileExt: null,

    // Cached WebGL2 GPU objects
    programs: {},
    vao: null,
    nearestSampler: null,
    immutableTexCache: (typeof WeakMap !== 'undefined') ? new WeakMap() : null,
    fbo: null,
    readFbo: null,
    blockTex: null,
    blockTexW: 0,
    blockTexH: 0,
    // Dual-PBO ping-pong ring prevents consecutive mip / strip / batched-texture GPU WAR stalls.
    pboRing: [null, null],
    pboRingCap: [0, 0],
    pboRingIdx: 0,
    // Staging PBO for non-block-multiple-width Y-strip accumulation (satisfies Chromium/ANGLE
    // WEBGL_compressed_texture_astc ValidateCompressedTexSubDimensions on 5x5/6x6/10x10/12x12).
    stripPbo: null,
    stripPboCap: 0,
    // Re-entrant ref-counted GL state batch context (AstcWebGL2_BeginBatch / AstcWebGL2_EndBatch).
    batchDepth: 0,
    batchSavedState: null,
    // Two single-level 2D scratch textures for ping-pong mip generation (avoids WebGL 2.0 Spec §4.1.2
    // rendering feedback loops that forbid sampling & attaching different levels of the same texture).
    mipScratch: [null, null],
    mipScratchW: [0, 0],
    mipScratchH: [0, 0],
    mipScratchFormat: [0, 0],
    sliceTex: null,
    sliceTexW: 0,
    sliceTexH: 0,
    sliceTexFormat: 0,
    sliceArrayProg: null,
    sliceCubeProg: null,

    // Async PBO readback jobs
    nextJobId: 1,
    asyncJobs: {},
    asyncPboPool: [],

    // Constants
    COMPLETION_STATUS_KHR: 0x91B1,
    BLOCK_DIMS: [4, 5, 6, 8, 10, 12],
    ASTC_RGBA_FORMATS: [0x93B0, 0x93B2, 0x93B4, 0x93B7, 0x93BB, 0x93BD],
    ASTC_SRGB_FORMATS: [0x93D0, 0x93D2, 0x93D4, 0x93D7, 0x93DB, 0x93DD],

    getContext: function() {
      var ctx = null;
      if (typeof GLctx !== 'undefined' && GLctx) {
        ctx = GLctx;
      } else if (typeof GL !== 'undefined' && GL && GL.currentContext && GL.currentContext.GLctx) {
        ctx = GL.currentContext.GLctx;
      } else if (typeof Module !== 'undefined' && Module && Module.ctx) {
        ctx = Module.ctx;
      }
      if (!ctx) return null;
      if (typeof ctx.isContextLost === 'function' && ctx.isContextLost()) return null;

      var isWebGL2 = (typeof WebGL2RenderingContext !== 'undefined' && ctx instanceof WebGL2RenderingContext) ||
        (typeof ctx.texStorage2D === 'function' &&
         typeof ctx.fenceSync === 'function' &&
         typeof ctx.clientWaitSync === 'function' &&
         typeof ctx.getBufferSubData === 'function' &&
         typeof ctx.createVertexArray === 'function');
      if (!isWebGL2) return null;

      if (this.gl && this.gl !== ctx) {
        this.resetStateWithoutDelete();
      }
      if (!this.gl) {
        this.gl = ctx;
        this.extChecked = false;
      }
      if (!this.extChecked) {
        this.inspectExtensions(ctx);
      }
      return ctx;
    },

    inspectExtensions: function(gl) {
      this.extChecked = true;
      this.astcExt = gl.getExtension('WEBGL_compressed_texture_astc');
      this.supportsAstcLdr = false;
      this.supportsAstcHdr = false;
      if (this.astcExt) {
        if (typeof this.astcExt.getSupportedProfiles === 'function') {
          var profiles = this.astcExt.getSupportedProfiles();
          if (Array.isArray(profiles)) {
            this.supportsAstcLdr = profiles.length === 0 || profiles.indexOf('ldr') !== -1 || profiles.indexOf('hdr') !== -1;
            this.supportsAstcHdr = profiles.indexOf('hdr') !== -1;
          } else {
            this.supportsAstcLdr = true;
          }
        } else {
          this.supportsAstcLdr = true;
        }
      }
      var cbf = gl.getExtension('EXT_color_buffer_float') || gl.getExtension('EXT_color_buffer_half_float');
      this.hasColorBufferFloat = !!cbf;
      this.parallelCompileExt = gl.getExtension('KHR_parallel_shader_compile');
    },

    resetStateWithoutDelete: function() {
      this.gl = null;
      this.extChecked = false;
      this.astcExt = null;
      this.supportsAstcLdr = false;
      this.supportsAstcHdr = false;
      this.hasColorBufferFloat = false;
      this.parallelCompileExt = null;
      this.programs = {};
      this.vao = null;
      this.nearestSampler = null;
      this.immutableTexCache = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;
      this.fbo = null;
      this.readFbo = null;
      this.blockTex = null;
      this.blockTexW = 0;
      this.blockTexH = 0;
      this.pboRing = [null, null];
      this.pboRingCap = [0, 0];
      this.pboRingIdx = 0;
      this.stripPbo = null;
      this.stripPboCap = 0;
      this.batchDepth = 0;
      this.batchSavedState = null;
      this.mipScratch = [null, null];
      this.mipScratchW = [0, 0];
      this.mipScratchH = [0, 0];
      this.mipScratchFormat = [0, 0];
      this.sliceTex = null;
      this.sliceTexW = 0;
      this.sliceTexH = 0;
      this.sliceTexFormat = 0;
      this.sliceArrayProg = null;
      this.sliceCubeProg = null;
      this.asyncJobs = {};
      this.asyncPboPool = [];
    },

    getGlTexture: function(texId) {
      if (!texId || typeof GL === 'undefined' || !GL || !GL.textures) return null;
      return GL.textures[texId] || null;
    },

    getHeapU8: function() {
      if (typeof HEAPU8 !== 'undefined' && HEAPU8 && HEAPU8.buffer) return HEAPU8;
      if (typeof Module !== 'undefined' && Module && Module.HEAPU8) return Module.HEAPU8;
      return null;
    },

    saveGlState: function(gl) {
      // Only capture state that this pipeline actually mutates.
      // UNPACK_* pixel store parameters are deliberately untouched: WebGL 2.0 compressedTex*
      // ignores all UNPACK_* parameters (ES 3.0.6 §3.8.5), avoiding 5 synchronous GPU IPC stalls.
      // ARRAY_BUFFER is never bound; READ_BUFFER is per-FBO and only changed on our private FBOs.
      var st = {
        blend: gl.isEnabled(gl.BLEND),
        depthTest: gl.isEnabled(gl.DEPTH_TEST),
        stencilTest: gl.isEnabled(gl.STENCIL_TEST),
        cullFace: gl.isEnabled(gl.CULL_FACE),
        scissorTest: gl.isEnabled(gl.SCISSOR_TEST),
        rasterizerDiscard: gl.isEnabled(gl.RASTERIZER_DISCARD),
        dither: gl.isEnabled(gl.DITHER),
        polygonOffsetFill: gl.isEnabled(gl.POLYGON_OFFSET_FILL),
        sampleAlphaToCoverage: gl.isEnabled(gl.SAMPLE_ALPHA_TO_COVERAGE),
        sampleCoverage: gl.isEnabled(gl.SAMPLE_COVERAGE),

        program: gl.getParameter(gl.CURRENT_PROGRAM),
        vao: gl.getParameter(gl.VERTEX_ARRAY_BINDING),
        drawFbo: gl.getParameter(gl.DRAW_FRAMEBUFFER_BINDING),
        readFbo: gl.getParameter(gl.READ_FRAMEBUFFER_BINDING),
        viewport: gl.getParameter(gl.VIEWPORT),
        colorMask: gl.getParameter(gl.COLOR_WRITEMASK),
        activeTexture: gl.getParameter(gl.ACTIVE_TEXTURE),

        packBuffer: gl.getParameter(gl.PIXEL_PACK_BUFFER_BINDING),
        unpackBuffer: gl.getParameter(gl.PIXEL_UNPACK_BUFFER_BINDING),

        packAlignment: gl.getParameter(gl.PACK_ALIGNMENT),
        packRowLength: gl.getParameter(gl.PACK_ROW_LENGTH),
        packSkipPixels: gl.getParameter(gl.PACK_SKIP_PIXELS),
        packSkipRows: gl.getParameter(gl.PACK_SKIP_ROWS),

        tex0_2d: null,
        tex0_cube: null,
        tex0_2dArray: null,
        sampler0: null,

        savedSrcTextures: [],
        lastSrcTex: null,
        lastSrcTarget: 0
      };

      gl.activeTexture(gl.TEXTURE0);
      st.tex0_2d = gl.getParameter(gl.TEXTURE_BINDING_2D);
      st.tex0_cube = gl.getParameter(gl.TEXTURE_BINDING_CUBE_MAP);
      st.tex0_2dArray = gl.getParameter(gl.TEXTURE_BINDING_2D_ARRAY);
      st.sampler0 = gl.getParameter(gl.SAMPLER_BINDING);
      return st;
    },

    preparePipelineGlState: function(gl, st) {
      if (st.blend) gl.disable(gl.BLEND);
      if (st.depthTest) gl.disable(gl.DEPTH_TEST);
      if (st.stencilTest) gl.disable(gl.STENCIL_TEST);
      if (st.cullFace) gl.disable(gl.CULL_FACE);
      if (st.scissorTest) gl.disable(gl.SCISSOR_TEST);
      if (st.rasterizerDiscard) gl.disable(gl.RASTERIZER_DISCARD);
      if (st.dither) gl.disable(gl.DITHER);
      if (st.polygonOffsetFill) gl.disable(gl.POLYGON_OFFSET_FILL);
      if (st.sampleAlphaToCoverage) gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE);
      if (st.sampleCoverage) gl.disable(gl.SAMPLE_COVERAGE);

      var cm = st.colorMask;
      if (!cm || !cm[0] || !cm[1] || !cm[2] || !cm[3]) {
        gl.colorMask(true, true, true, true);
      }

      // Bind a cached NEAREST WebGLSampler on unit 0 so texelFetch never needs to query or mutate
      // source texture MIN_FILTER / MAG_FILTER (saves 2 synchronous getTexParameter IPC stalls).
      if (this.nearestSampler) {
        if (st.sampler0 !== this.nearestSampler) {
          gl.bindSampler(0, this.nearestSampler);
        }
      } else if (st.sampler0) {
        gl.bindSampler(0, null);
      }

      if (st.packAlignment !== 4) gl.pixelStorei(gl.PACK_ALIGNMENT, 4);
      if (st.packRowLength !== 0) gl.pixelStorei(gl.PACK_ROW_LENGTH, 0);
      if (st.packSkipPixels !== 0) gl.pixelStorei(gl.PACK_SKIP_PIXELS, 0);
      if (st.packSkipRows !== 0) gl.pixelStorei(gl.PACK_SKIP_ROWS, 0);
    },

    hasSavedSourceTex: function(st, srcTex, srcTarget) {
      var list = st.savedSrcTextures;
      for (var i = 0; i < list.length; i++) {
        if (list[i].tex === srcTex && list[i].target === srcTarget) return true;
      }
      return false;
    },

    ensureSourceTexParamsSaved: function(gl, st, srcTex, srcTarget, needMaxLevel) {
      var list = st.savedSrcTextures;
      var rec = null;
      for (var i = 0; i < list.length; i++) {
        if (list[i].tex === srcTex && list[i].target === srcTarget) {
          rec = list[i];
          break;
        }
      }
      if (rec) {
        if (needMaxLevel && !rec.maxLevelSaved) {
          gl.activeTexture(gl.TEXTURE0);
          gl.bindTexture(srcTarget, srcTex);
          rec.maxLevel = gl.getTexParameter(srcTarget, gl.TEXTURE_MAX_LEVEL);
          rec.maxLevelSaved = true;
        }
        st.lastSrcTex = srcTex;
        st.lastSrcTarget = srcTarget;
        return;
      }
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(srcTarget, srcTex);
      rec = {
        tex: srcTex,
        target: srcTarget,
        baseLevel: gl.getTexParameter(srcTarget, gl.TEXTURE_BASE_LEVEL),
        maxLevelSaved: false,
        maxLevel: 1000,
        filtersSaved: false,
        minFilter: 0,
        magFilter: 0
      };
      if (needMaxLevel || !this.nearestSampler) {
        rec.maxLevel = gl.getTexParameter(srcTarget, gl.TEXTURE_MAX_LEVEL);
        rec.maxLevelSaved = true;
      }
      if (!this.nearestSampler) {
        rec.filtersSaved = true;
        rec.minFilter = gl.getTexParameter(srcTarget, gl.TEXTURE_MIN_FILTER);
        rec.magFilter = gl.getTexParameter(srcTarget, gl.TEXTURE_MAG_FILTER);
      }
      list.push(rec);
      st.lastSrcTex = srcTex;
      st.lastSrcTarget = srcTarget;
    },

    acquireGlState: function(gl) {
      if (this.batchDepth > 0 && this.batchSavedState) {
        return { st: this.batchSavedState, ownsState: false };
      }
      var st = this.saveGlState(gl);
      this.preparePipelineGlState(gl, st);
      return { st: st, ownsState: true };
    },

    releaseGlState: function(gl, handle) {
      if (handle && handle.ownsState && handle.st) {
        this.restoreGlState(gl, handle.st);
      }
    },

    restoreGlState: function(gl, st) {
      if (!st) return;

      gl.activeTexture(gl.TEXTURE0);
      var list = st.savedSrcTextures;
      if (list) {
        for (var i = 0; i < list.length; i++) {
          var rec = list[i];
          gl.bindTexture(rec.target, rec.tex);
          gl.texParameteri(rec.target, gl.TEXTURE_BASE_LEVEL, rec.baseLevel);
          if (rec.maxLevelSaved) {
            gl.texParameteri(rec.target, gl.TEXTURE_MAX_LEVEL, rec.maxLevel);
          }
          if (rec.filtersSaved) {
            gl.texParameteri(rec.target, gl.TEXTURE_MIN_FILTER, rec.minFilter);
            gl.texParameteri(rec.target, gl.TEXTURE_MAG_FILTER, rec.magFilter);
          }
        }
      }

      gl.bindTexture(gl.TEXTURE_2D, st.tex0_2d);
      gl.bindTexture(gl.TEXTURE_CUBE_MAP, st.tex0_cube);
      gl.bindTexture(gl.TEXTURE_2D_ARRAY, st.tex0_2dArray);
      gl.bindSampler(0, st.sampler0 || null);
      gl.activeTexture(st.activeTexture);

      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, st.packBuffer);
      gl.bindBuffer(gl.PIXEL_UNPACK_BUFFER, st.unpackBuffer);

      if (st.packAlignment !== 4) gl.pixelStorei(gl.PACK_ALIGNMENT, st.packAlignment);
      if (st.packRowLength !== 0) gl.pixelStorei(gl.PACK_ROW_LENGTH, st.packRowLength);
      if (st.packSkipPixels !== 0) gl.pixelStorei(gl.PACK_SKIP_PIXELS, st.packSkipPixels);
      if (st.packSkipRows !== 0) gl.pixelStorei(gl.PACK_SKIP_ROWS, st.packSkipRows);

      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, st.drawFbo);
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, st.readFbo);

      gl.bindVertexArray(st.vao);
      gl.useProgram(st.program);

      if (st.viewport) {
        gl.viewport(st.viewport[0], st.viewport[1], st.viewport[2], st.viewport[3]);
      }
      var cm = st.colorMask;
      if (cm && (!cm[0] || !cm[1] || !cm[2] || !cm[3])) {
        gl.colorMask(cm[0], cm[1], cm[2], cm[3]);
      }

      if (st.blend) gl.enable(gl.BLEND);
      if (st.depthTest) gl.enable(gl.DEPTH_TEST);
      if (st.stencilTest) gl.enable(gl.STENCIL_TEST);
      if (st.cullFace) gl.enable(gl.CULL_FACE);
      if (st.scissorTest) gl.enable(gl.SCISSOR_TEST);
      if (st.rasterizerDiscard) gl.enable(gl.RASTERIZER_DISCARD);
      if (st.dither) gl.enable(gl.DITHER);
      if (st.polygonOffsetFill) gl.enable(gl.POLYGON_OFFSET_FILL);
      if (st.sampleAlphaToCoverage) gl.enable(gl.SAMPLE_ALPHA_TO_COVERAGE);
      if (st.sampleCoverage) gl.enable(gl.SAMPLE_COVERAGE);
    },

    registerProgram: function(gl, key, vsSource, fsSource, asyncCompile) {
      var existing = this.programs[key];
      if (existing && !existing.failed) {
        return true;
      }

      var vs = gl.createShader(gl.VERTEX_SHADER);
      gl.shaderSource(vs, vsSource);
      gl.compileShader(vs);

      var fs = gl.createShader(gl.FRAGMENT_SHADER);
      gl.shaderSource(fs, fsSource);
      gl.compileShader(fs);

      var prog = gl.createProgram();
      gl.attachShader(prog, vs);
      gl.attachShader(prog, fs);
      gl.linkProgram(prog);

      var entry = {
        program: prog,
        vs: vs,
        fs: fs,
        linked: false,
        failed: false,
        locs: null
      };
      this.programs[key] = entry;

      if (asyncCompile && this.parallelCompileExt) {
        // Defer COMPILE_STATUS / LINK_STATUS checks so ANGLE compiles in background threads.
        return true;
      }
      return this.finalizeProgram(gl, entry);
    },

    finalizeProgram: function(gl, entry) {
      if (!entry || entry.failed) return false;
      if (entry.linked) return true;

      var ok = !!gl.getProgramParameter(entry.program, gl.LINK_STATUS);
      if (!ok) {
        var vsLog = entry.vs ? gl.getShaderInfoLog(entry.vs) : '';
        var fsLog = entry.fs ? gl.getShaderInfoLog(entry.fs) : '';
        var progLog = gl.getProgramInfoLog(entry.program);
        if (typeof console !== 'undefined' && console.error) {
          console.error('[AstcWebGL2Gpu] Shader link failed:', progLog, vsLog, fsLog);
        }
        if (entry.vs) {
          gl.detachShader(entry.program, entry.vs);
          gl.deleteShader(entry.vs);
          entry.vs = null;
        }
        if (entry.fs) {
          gl.detachShader(entry.program, entry.fs);
          gl.deleteShader(entry.fs);
          entry.fs = null;
        }
        gl.deleteProgram(entry.program);
        entry.program = null;
        entry.failed = true;
        return false;
      }

      if (entry.vs) {
        gl.detachShader(entry.program, entry.vs);
        gl.deleteShader(entry.vs);
        entry.vs = null;
      }
      if (entry.fs) {
        gl.detachShader(entry.program, entry.fs);
        gl.deleteShader(entry.fs);
        entry.fs = null;
      }

      var p = entry.program;
      entry.locs = {
        // Encode fragment uniforms (AstcWebGL2Shaders.GetEncodeFragmentShader)
        _AstcSourceTex: gl.getUniformLocation(p, '_AstcSourceTex'),
        _AstcSrcWidth: gl.getUniformLocation(p, '_AstcSrcWidth'),
        _AstcSrcHeight: gl.getUniformLocation(p, '_AstcSrcHeight'),
        _AstcMipLevel: gl.getUniformLocation(p, '_AstcMipLevel'),
        _AstcMode: gl.getUniformLocation(p, '_AstcMode'),
        _AstcIsSRGB: gl.getUniformLocation(p, '_AstcIsSRGB'),
        _AstcUseAlphaWeight: gl.getUniformLocation(p, '_AstcUseAlphaWeight'),
        _AstcBlockOffsetY: gl.getUniformLocation(p, '_AstcBlockOffsetY'),

        // Mip downsample fragment uniforms (AstcWebGL2Shaders.GetMipFragmentShader)
        _MipSrcTex: gl.getUniformLocation(p, '_MipSrcTex'),
        _MipSrcWidth: gl.getUniformLocation(p, '_MipSrcWidth'),
        _MipSrcHeight: gl.getUniformLocation(p, '_MipSrcHeight'),
        _MipDstWidth: gl.getUniformLocation(p, '_MipDstWidth'),
        _MipDstHeight: gl.getUniformLocation(p, '_MipDstHeight'),
        _MipSrcLevel: gl.getUniformLocation(p, '_MipSrcLevel'),
        _MipIsSRGBSrc: gl.getUniformLocation(p, '_MipIsSRGBSrc'),
        _MipIsAlphaWeighted: gl.getUniformLocation(p, '_MipIsAlphaWeighted'),
        _MipIsNormal: gl.getUniformLocation(p, '_MipIsNormal')
      };
      entry.linked = true;
      return true;
    },

    getReadyProgram: function(gl, key) {
      var entry = this.programs[key];
      if (!entry || entry.failed) return null;
      if (!entry.linked && !this.finalizeProgram(gl, entry)) return null;
      return entry;
    },

    ensureBaseResources: function(gl) {
      if (!this.vao) {
        this.vao = gl.createVertexArray();
      }
      if (!this.fbo) {
        this.fbo = gl.createFramebuffer();
      }
      if (!this.nearestSampler && typeof gl.createSampler === 'function') {
        this.nearestSampler = gl.createSampler();
        if (this.nearestSampler) {
          gl.samplerParameteri(this.nearestSampler, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
          gl.samplerParameteri(this.nearestSampler, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
          gl.samplerParameteri(this.nearestSampler, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
          gl.samplerParameteri(this.nearestSampler, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        }
      }
      return !!(this.vao && this.fbo);
    },

    ensureBlockTexture: function(gl, bw, bh) {
      if (!this.blockTex || bw > this.blockTexW || bh > this.blockTexH) {
        var newW = Math.max(this.blockTexW, bw);
        var newH = Math.max(this.blockTexH, bh);
        if (this.blockTex) {
          gl.deleteTexture(this.blockTex);
        }
        this.blockTex = gl.createTexture();
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.blockTex);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA32UI, newW, newH);
        this.blockTexW = newW;
        this.blockTexH = newH;
      }
      return this.blockTex;
    },

    ensureStripPbo: function(gl, requiredBytes) {
      if (!this.stripPbo) {
        this.stripPbo = gl.createBuffer();
        this.stripPboCap = 0;
      }
      if (requiredBytes > this.stripPboCap) {
        var alloc = Math.max(4096, this.stripPboCap * 2, requiredBytes);
        gl.bindBuffer(gl.PIXEL_PACK_BUFFER, this.stripPbo);
        gl.bufferData(gl.PIXEL_PACK_BUFFER, alloc, gl.STREAM_COPY);
        this.stripPboCap = alloc;
      }
      return this.stripPbo;
    },

    ensureSharedPbo: function(gl, requiredBytes) {
      var idx = this.pboRingIdx;
      this.pboRingIdx = idx ^ 1;
      if (!this.pboRing[idx]) {
        this.pboRing[idx] = gl.createBuffer();
        this.pboRingCap[idx] = 0;
      }
      if (requiredBytes > this.pboRingCap[idx]) {
        var alloc = Math.max(4096, this.pboRingCap[idx] * 2, requiredBytes);
        gl.bindBuffer(gl.PIXEL_PACK_BUFFER, this.pboRing[idx]);
        gl.bufferData(gl.PIXEL_PACK_BUFFER, alloc, gl.STREAM_COPY);
        this.pboRingCap[idx] = alloc;
      }
      return this.pboRing[idx];
    },

    acquireAsyncPbo: function(gl, requiredBytes) {
      var bestIdx = -1;
      for (var i = 0; i < this.asyncPboPool.length; i++) {
        if (this.asyncPboPool[i].capacity >= requiredBytes) {
          bestIdx = i;
          break;
        }
      }
      if (bestIdx !== -1) {
        return this.asyncPboPool.splice(bestIdx, 1)[0];
      }
      var item = this.asyncPboPool.length > 0 ? this.asyncPboPool.pop() : { pbo: gl.createBuffer(), capacity: 0 };
      var alloc = Math.max(4096, requiredBytes);
      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, item.pbo);
      gl.bufferData(gl.PIXEL_PACK_BUFFER, alloc, gl.STREAM_COPY);
      item.capacity = alloc;
      return item;
    },

    returnAsyncPbo: function(gl, pbo, capacity) {
      if (!pbo) return;
      if (this.asyncPboPool.length < 4 && capacity <= 32 * 1024 * 1024) {
        this.asyncPboPool.push({ pbo: pbo, capacity: capacity });
      } else {
        gl.deleteBuffer(pbo);
      }
    },

    resolveMipInternalFormat: function(gl, mode, isSrgb, isHdr) {
      if (mode === 2) {
        // Normal maps downsample to linear renormalized [0, 1] RG in RGBA8.
        return gl.RGBA8;
      }
      if (isHdr) {
        return this.hasColorBufferFloat ? gl.RGBA16F : 0;
      }
      if (isSrgb) {
        return this.hasColorBufferFloat ? gl.RGBA16F : gl.SRGB8_ALPHA8;
      }
      return gl.RGBA8;
    },

    ensureMipScratchTexture: function(gl, slot, width, height, internalFormat) {
      var tex = this.mipScratch[slot];
      var curW = this.mipScratchW[slot];
      var curH = this.mipScratchH[slot];
      var curFmt = this.mipScratchFormat[slot];
      if (!tex || curW < width || curH < height || curFmt !== internalFormat) {
        var newW = (curFmt === internalFormat) ? Math.max(curW, width) : width;
        var newH = (curFmt === internalFormat) ? Math.max(curH, height) : height;
        if (tex) {
          gl.deleteTexture(tex);
        }
        tex = gl.createTexture();
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, tex);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texStorage2D(gl.TEXTURE_2D, 1, internalFormat, newW, newH);
        this.mipScratch[slot] = tex;
        this.mipScratchW[slot] = newW;
        this.mipScratchH[slot] = newH;
        this.mipScratchFormat[slot] = internalFormat;
      }
      return tex;
    },

    ensureSliceTexture: function(gl, width, height, internalFormat) {
      if (!this.sliceTex ||
          this.sliceTexW < width ||
          this.sliceTexH < height ||
          this.sliceTexFormat !== internalFormat) {
        var newW = this.sliceTexFormat === internalFormat ? Math.max(this.sliceTexW, width) : width;
        var newH = this.sliceTexFormat === internalFormat ? Math.max(this.sliceTexH, height) : height;
        if (this.sliceTex) {
          gl.deleteTexture(this.sliceTex);
        }
        this.sliceTex = gl.createTexture();
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, this.sliceTex);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texStorage2D(gl.TEXTURE_2D, 1, internalFormat, newW, newH);
        this.sliceTexW = newW;
        this.sliceTexH = newH;
        this.sliceTexFormat = internalFormat;
      }
      return this.sliceTex;
    },

    ensureSliceFallbackProgram: function(gl, isCube) {
      if (isCube && this.sliceCubeProg) return this.sliceCubeProg;
      if (!isCube && this.sliceArrayProg) return this.sliceArrayProg;

      var vsSrc = '#version 300 es\nvoid main() {\n  vec2 uv = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);\n  gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);\n}\n';
      var fsSrc = isCube
        ? ('#version 300 es\nprecision highp float;\nprecision highp int;\nuniform highp samplerCube uSrc;\nuniform int uSlice;\nuniform int uLod;\nuniform vec2 uInvSize;\nlayout(location = 0) out highp vec4 oColor;\nvoid main() {\n  vec2 uv = gl_FragCoord.xy * uInvSize * 2.0 - 1.0;\n  vec3 dir;\n  if (uSlice == 0) dir = vec3(1.0, -uv.y, -uv.x);\n  else if (uSlice == 1) dir = vec3(-1.0, -uv.y, uv.x);\n  else if (uSlice == 2) dir = vec3(uv.x, 1.0, uv.y);\n  else if (uSlice == 3) dir = vec3(uv.x, -1.0, -uv.y);\n  else if (uSlice == 4) dir = vec3(uv.x, -uv.y, 1.0);\n  else dir = vec3(-uv.x, -uv.y, -1.0);\n  oColor = textureLod(uSrc, dir, float(uLod));\n}\n')
        : ('#version 300 es\nprecision highp float;\nprecision highp int;\nprecision highp sampler2DArray;\nuniform highp sampler2DArray uSrc;\nuniform int uSlice;\nuniform int uLod;\nlayout(location = 0) out highp vec4 oColor;\nvoid main() {\n  oColor = texelFetch(uSrc, ivec3(ivec2(gl_FragCoord.xy), uSlice), uLod);\n}\n');

      var vs = gl.createShader(gl.VERTEX_SHADER);
      gl.shaderSource(vs, vsSrc);
      gl.compileShader(vs);
      var fs = gl.createShader(gl.FRAGMENT_SHADER);
      gl.shaderSource(fs, fsSrc);
      gl.compileShader(fs);
      var prog = gl.createProgram();
      gl.attachShader(prog, vs);
      gl.attachShader(prog, fs);
      gl.linkProgram(prog);
      gl.detachShader(prog, vs);
      gl.deleteShader(vs);
      gl.detachShader(prog, fs);
      gl.deleteShader(fs);
      if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
        gl.deleteProgram(prog);
        return null;
      }
      var obj = {
        program: prog,
        uSrc: gl.getUniformLocation(prog, 'uSrc'),
        uSlice: gl.getUniformLocation(prog, 'uSlice'),
        uLod: gl.getUniformLocation(prog, 'uLod'),
        uInvSize: isCube ? gl.getUniformLocation(prog, 'uInvSize') : null
      };
      if (isCube) this.sliceCubeProg = obj;
      else this.sliceArrayProg = obj;
      return obj;
    },

    extractSliceTo2D: function(gl, st, srcGlTex, srcKind, srcSlice, srcMip, mipW, mipH, isSrgb, isHdr) {
      var internalFmt = isHdr
        ? (this.hasColorBufferFloat ? gl.RGBA16F : gl.RGBA8)
        : (isSrgb ? gl.SRGB8_ALPHA8 : gl.RGBA8);
      var dst2D = this.ensureSliceTexture(gl, mipW, mipH, internalFmt);

      if (!this.readFbo) {
        this.readFbo = gl.createFramebuffer();
      }

      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.readFbo);
      if (srcKind === 1) {
        gl.framebufferTexture2D(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_CUBE_MAP_POSITIVE_X + srcSlice, srcGlTex, srcMip);
      } else {
        gl.framebufferTextureLayer(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, srcGlTex, srcMip, srcSlice);
      }
      gl.readBuffer(gl.COLOR_ATTACHMENT0);

      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.fbo);
      gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, dst2D, 0);

      var readComplete = gl.checkFramebufferStatus(gl.READ_FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
      var drawComplete = gl.checkFramebufferStatus(gl.DRAW_FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;

      if (readComplete && drawComplete) {
        gl.blitFramebuffer(0, 0, mipW, mipH, 0, 0, mipW, mipH, gl.COLOR_BUFFER_BIT, gl.NEAREST);
        gl.framebufferTexture2D(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
        return dst2D;
      }

      gl.framebufferTexture2D(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
      if (!drawComplete) return null;

      var isCube = (srcKind === 1);
      var fbProg = this.ensureSliceFallbackProgram(gl, isCube);
      if (!fbProg) return null;

      var srcTarget = isCube ? gl.TEXTURE_CUBE_MAP : gl.TEXTURE_2D_ARRAY;
      this.ensureSourceTexParamsSaved(gl, st, srcGlTex, srcTarget, true);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(srcTarget, srcGlTex);
      gl.texParameteri(srcTarget, gl.TEXTURE_BASE_LEVEL, srcMip);
      gl.texParameteri(srcTarget, gl.TEXTURE_MAX_LEVEL, srcMip);
      if (!this.nearestSampler) {
        gl.texParameteri(srcTarget, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
        gl.texParameteri(srcTarget, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
      }

      gl.useProgram(fbProg.program);
      gl.uniform1i(fbProg.uSrc, 0);
      gl.uniform1i(fbProg.uSlice, srcSlice);
      gl.uniform1i(fbProg.uLod, 0);
      if (isCube && fbProg.uInvSize !== null) {
        gl.uniform2f(fbProg.uInvSize, 1.0 / mipW, 1.0 / mipH);
      }
      gl.bindVertexArray(this.vao);
      gl.viewport(0, 0, mipW, mipH);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      return dst2D;
    },

    renderMipDownsampleStep: function(gl, st, mipEntry, src2DTex, srcIsUserTex, dst2DTex, prevW, prevH, dstW, dstH, isSrgbSrc, useAlphaWeight, isNormal) {
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.fbo);
      gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, dst2DTex, 0);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, src2DTex);
      if (srcIsUserTex) {
        if (!this.nearestSampler) {
          this.ensureSourceTexParamsSaved(gl, st, src2DTex, gl.TEXTURE_2D, true);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 0);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, 0);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
        } else if (this.hasSavedSourceTex(st, src2DTex, gl.TEXTURE_2D)) {
          // Only re-pin BASE_LEVEL=0 if an earlier mip>0 pass in this batch mutated BASE_LEVEL.
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 0);
        }
      }

      gl.useProgram(mipEntry.program);
      var u = mipEntry.locs;
      if (u._MipSrcTex !== null) gl.uniform1i(u._MipSrcTex, 0);
      if (u._MipSrcWidth !== null) gl.uniform1ui(u._MipSrcWidth, prevW >>> 0);
      if (u._MipSrcHeight !== null) gl.uniform1ui(u._MipSrcHeight, prevH >>> 0);
      if (u._MipDstWidth !== null) gl.uniform1ui(u._MipDstWidth, dstW >>> 0);
      if (u._MipDstHeight !== null) gl.uniform1ui(u._MipDstHeight, dstH >>> 0);
      // Source is either level 0 of a 1-level scratch texture or user texture pinned to BASE_LEVEL=0.
      if (u._MipSrcLevel !== null) gl.uniform1ui(u._MipSrcLevel, 0);
      if (u._MipIsSRGBSrc !== null) gl.uniform1ui(u._MipIsSRGBSrc, isSrgbSrc ? 1 : 0);
      if (u._MipIsAlphaWeighted !== null) gl.uniform1ui(u._MipIsAlphaWeighted, useAlphaWeight ? 1 : 0);
      if (u._MipIsNormal !== null) gl.uniform1ui(u._MipIsNormal, isNormal >>> 0);

      gl.bindVertexArray(this.vao);
      gl.viewport(0, 0, dstW, dstH);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    },

    renderEncodeMipToFbo: function(gl, st, encodeEntry, src2DTex, srcIsUserTex, srcBaseLevel, mipW, mipH, bw, bh, mode, encodeIsSrgb, useAlphaWeight, blockOffsetY) {
      var blockTex = this.ensureBlockTexture(gl, bw, bh);
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.fbo);
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.fbo);
      gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, blockTex, 0);
      gl.readBuffer(gl.COLOR_ATTACHMENT0);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, src2DTex);
      if (srcIsUserTex) {
        if (srcBaseLevel > 0 || !this.nearestSampler) {
          this.ensureSourceTexParamsSaved(gl, st, src2DTex, gl.TEXTURE_2D, true);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, srcBaseLevel);
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, srcBaseLevel);
          if (!this.nearestSampler) {
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
          }
        } else if (this.hasSavedSourceTex(st, src2DTex, gl.TEXTURE_2D)) {
          // Only re-pin BASE_LEVEL=0 if an earlier mip>0 pass in this batch mutated BASE_LEVEL;
          // otherwise leave BASE_LEVEL/MAX_LEVEL untouched (saves 2 sync getTexParameter IPC stalls).
          gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 0);
        }
      }

      gl.useProgram(encodeEntry.program);
      var u = encodeEntry.locs;
      if (u._AstcSourceTex !== null) gl.uniform1i(u._AstcSourceTex, 0);
      if (u._AstcSrcWidth !== null) gl.uniform1ui(u._AstcSrcWidth, mipW >>> 0);
      if (u._AstcSrcHeight !== null) gl.uniform1ui(u._AstcSrcHeight, mipH >>> 0);
      // TEXTURE_BASE_LEVEL is pinned to srcBaseLevel (or 0 on 1-level scratch), so texelFetch reads offset 0.
      if (u._AstcMipLevel !== null) gl.uniform1ui(u._AstcMipLevel, 0);
      if (u._AstcMode !== null) gl.uniform1ui(u._AstcMode, mode >>> 0);
      if (u._AstcIsSRGB !== null) gl.uniform1ui(u._AstcIsSRGB, encodeIsSrgb ? 1 : 0);
      if (u._AstcUseAlphaWeight !== null) gl.uniform1ui(u._AstcUseAlphaWeight, useAlphaWeight ? 1 : 0);
      if (u._AstcBlockOffsetY !== null) gl.uniform1ui(u._AstcBlockOffsetY, (blockOffsetY || 0) >>> 0);

      gl.bindVertexArray(this.vao);
      gl.viewport(0, 0, bw, bh);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    },

    isDestinationTextureImmutable: function(gl, bindTarget, dstGlTex) {
      if (this.immutableTexCache && this.immutableTexCache.get(dstGlTex) === true) {
        return true;
      }
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(bindTarget, dstGlTex);
      var isImmutable = !!gl.getTexParameter(bindTarget, gl.TEXTURE_IMMUTABLE_FORMAT);
      if (isImmutable && this.immutableTexCache) {
        this.immutableTexCache.set(dstGlTex, true);
      }
      return isImmutable;
    },

    uploadPboToCompressedDestination: function(gl, pbo, pboOffset, dstGlTex, dstKind, dstSlice, dstMip, dstMipW, dstMipH, destX, destY, uploadW, uploadH, glAstcFormat, mipBytes, knownImmutable) {
      gl.bindBuffer(gl.PIXEL_UNPACK_BUFFER, pbo);
      gl.activeTexture(gl.TEXTURE0);

      if (dstKind === 2) {
        gl.bindTexture(gl.TEXTURE_2D_ARRAY, dstGlTex);
        gl.compressedTexSubImage3D(
          gl.TEXTURE_2D_ARRAY,
          dstMip,
          destX,
          destY,
          dstSlice,
          uploadW,
          uploadH,
          1,
          glAstcFormat,
          mipBytes,
          pboOffset
        );
        return;
      }

      var bindTarget = (dstKind === 1) ? gl.TEXTURE_CUBE_MAP : gl.TEXTURE_2D;
      var uploadTarget = (dstKind === 1) ? (gl.TEXTURE_CUBE_MAP_POSITIVE_X + dstSlice) : gl.TEXTURE_2D;
      gl.bindTexture(bindTarget, dstGlTex);

      var isFullLevel = (destX === 0 && destY === 0 && uploadW === dstMipW && uploadH === dstMipH);
      var isImmutable = !isFullLevel ? true : (typeof knownImmutable === 'boolean' ? knownImmutable : this.isDestinationTextureImmutable(gl, bindTarget, dstGlTex));
      if (!isImmutable && isFullLevel) {
        gl.compressedTexImage2D(
          uploadTarget,
          dstMip,
          glAstcFormat,
          uploadW,
          uploadH,
          0,
          mipBytes,
          pboOffset
        );
      } else {
        gl.compressedTexSubImage2D(
          uploadTarget,
          dstMip,
          destX,
          destY,
          uploadW,
          uploadH,
          glAstcFormat,
          mipBytes,
          pboOffset
        );
      }
    },

    packSliceMipsToPbo: function(gl, st, encodeEntry, mipEntry, srcGlTex, srcKind, srcSlice, width, height, mipCount, generateMipmaps, blockDim, mode, isSrgb, isHdr, useAlphaWeight, targetPbo, baseByteOffset) {
      var mipFmt = 0;
      if (generateMipmaps && mipCount > 1) {
        if (!mipEntry) return -1;
        mipFmt = this.resolveMipInternalFormat(gl, mode, isSrgb, isHdr);
        if (!mipFmt) return -1;
      }

      var base2DTex = srcGlTex;
      var baseIsUserTex = (srcKind === 0);
      if (generateMipmaps && mipCount > 1 && srcKind !== 0) {
        base2DTex = this.extractSliceTo2D(gl, st, srcGlTex, srcKind, srcSlice, 0, width, height, isSrgb, isHdr);
        if (!base2DTex) return -1;
        baseIsUserTex = false;
      }

      var byteOffset = baseByteOffset;
      var generatedMipIsSrgb = (isSrgb && mode !== 2) ? 1 : 0;
      var isNormal = (mode === 2) ? 1 : 0;
      var prevMipTex = base2DTex;
      var prevIsUserTex = baseIsUserTex;

      for (var mip = 0; mip < mipCount; mip++) {
        var mipW = Math.max(1, width >> mip);
        var mipH = Math.max(1, height >> mip);
        var bw = Math.ceil(mipW / blockDim) | 0;
        var bh = Math.ceil(mipH / blockDim) | 0;
        var mipBytes = bw * bh * 16;

        var encodeSrc2D = null;
        var encodeSrcIsUserTex = false;
        var encodeBaseLevel = 0;
        var encodeIsSrgb = isSrgb ? 1 : 0;

        if (generateMipmaps && mip > 0) {
          var prevW = Math.max(1, width >> (mip - 1));
          var prevH = Math.max(1, height >> (mip - 1));
          var dstScratch = this.ensureMipScratchTexture(gl, (mip & 1) ? 0 : 1, mipW, mipH, mipFmt);
          this.renderMipDownsampleStep(
            gl, st, mipEntry,
            prevMipTex, prevIsUserTex, dstScratch,
            prevW, prevH, mipW, mipH,
            (mip === 1 && isSrgb) ? 1 : 0,
            useAlphaWeight, isNormal
          );
          prevMipTex = dstScratch;
          prevIsUserTex = false;
          encodeSrc2D = dstScratch;
          encodeSrcIsUserTex = false;
          encodeBaseLevel = 0;
          encodeIsSrgb = generatedMipIsSrgb;
        } else if (srcKind === 0) {
          encodeSrc2D = srcGlTex;
          encodeSrcIsUserTex = true;
          encodeBaseLevel = mip;
        } else if (generateMipmaps && mip === 0) {
          encodeSrc2D = base2DTex;
          encodeSrcIsUserTex = false;
          encodeBaseLevel = 0;
        } else {
          encodeSrc2D = this.extractSliceTo2D(gl, st, srcGlTex, srcKind, srcSlice, mip, mipW, mipH, isSrgb, isHdr);
          if (!encodeSrc2D) return -1;
          encodeSrcIsUserTex = false;
          encodeBaseLevel = 0;
        }

        this.renderEncodeMipToFbo(gl, st, encodeEntry, encodeSrc2D, encodeSrcIsUserTex, encodeBaseLevel, mipW, mipH, bw, bh, mode, encodeIsSrgb, useAlphaWeight, 0);

        gl.bindBuffer(gl.PIXEL_PACK_BUFFER, targetPbo);
        gl.readPixels(0, 0, bw, bh, gl.RGBA_INTEGER, gl.UNSIGNED_INT, byteOffset);
        byteOffset += mipBytes;
      }

      if (this.fbo) {
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.fbo);
        gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
      }
      return byteOffset - baseByteOffset;
    },

    encodeMipTailToTexture: function(
      encodeProgKey,
      mipProgKey,
      srcTexId,
      srcKind,
      srcSlice,
      dstTexId,
      dstKind,
      dstSlice,
      width,
      height,
      startMip,
      mipCount,
      generateMipmaps,
      blockSlot,
      mode,
      isSrgb,
      isHdr,
      useAlphaWeight
    ) {
      var gl = this.getContext();
      if (!gl) return 0;
      if (blockSlot < 0 || blockSlot >= 6 || width <= 0 || height <= 0 || mipCount <= 0 || startMip < 0 || startMip >= mipCount) return 0;
      if (!(isHdr ? this.supportsAstcHdr : this.supportsAstcLdr)) return 0;

      var srcGlTex = this.getGlTexture(srcTexId);
      var dstGlTex = this.getGlTexture(dstTexId);
      if (!srcGlTex || !dstGlTex || srcGlTex === dstGlTex) return 0;

      var encodeEntry = this.getReadyProgram(gl, encodeProgKey);
      if (!encodeEntry) return 0;

      var mipEntry = null;
      var mipFmt = 0;
      if (generateMipmaps && mipCount > 1) {
        mipEntry = this.getReadyProgram(gl, mipProgKey);
        if (!mipEntry) return 0;
        mipFmt = this.resolveMipInternalFormat(gl, mode, isSrgb, isHdr);
        if (!mipFmt) return 0;
      }

      if (!this.ensureBaseResources(gl)) return 0;

      var blockDim = this.BLOCK_DIMS[blockSlot];
      var glAstcFormat = (isSrgb && !isHdr && mode !== 2)
        ? this.ASTC_SRGB_FORMATS[blockSlot]
        : this.ASTC_RGBA_FORMATS[blockSlot];

      var startSlice = srcSlice;
      var sliceCount = 1;
      if (srcSlice < 0) {
        startSlice = 0;
        sliceCount = (srcKind === 1) ? 6 : (-srcSlice);
      }

      var glHandle = this.acquireGlState(gl);
      var saved = glHandle.st;
      try {
        var generatedMipIsSrgb = (isSrgb && mode !== 2) ? 1 : 0;
        var isNormal = (mode === 2) ? 1 : 0;
        var dstBindTarget = (dstKind === 1) ? gl.TEXTURE_CUBE_MAP : gl.TEXTURE_2D;
        var dstIsImmutable = (dstKind === 2)
          ? true
          : this.isDestinationTextureImmutable(gl, dstBindTarget, dstGlTex);

        for (var s = 0; s < sliceCount; s++) {
          var curSrcSlice = startSlice + s;
          var curDstSlice = (srcSlice < 0) ? curSrcSlice : dstSlice;
          var base2DTex = srcGlTex;
          var baseIsUserTex = (srcKind === 0);

          if (generateMipmaps && mipCount > 1 && srcKind !== 0) {
            base2DTex = this.extractSliceTo2D(gl, saved, srcGlTex, srcKind, curSrcSlice, 0, width, height, isSrgb, isHdr);
            if (!base2DTex) return 0;
            baseIsUserTex = false;
          }

          var prevMipTex = base2DTex;
          var prevIsUserTex = baseIsUserTex;

          if (generateMipmaps && startMip > 1) {
            for (var gm = 1; gm < startMip; gm++) {
              var gmPrevW = Math.max(1, width >> (gm - 1));
              var gmPrevH = Math.max(1, height >> (gm - 1));
              var gmW = Math.max(1, width >> gm);
              var gmH = Math.max(1, height >> gm);
              var gmScratch = this.ensureMipScratchTexture(gl, (gm & 1) ? 0 : 1, gmW, gmH, mipFmt);
              this.renderMipDownsampleStep(
                gl, saved, mipEntry,
                prevMipTex, prevIsUserTex, gmScratch,
                gmPrevW, gmPrevH, gmW, gmH,
                (gm === 1 && isSrgb) ? 1 : 0,
                useAlphaWeight, isNormal
              );
              prevMipTex = gmScratch;
              prevIsUserTex = false;
            }
          }

          for (var mip = startMip; mip < mipCount; mip++) {
            var mipW = Math.max(1, width >> mip);
            var mipH = Math.max(1, height >> mip);
            var bw = Math.ceil(mipW / blockDim) | 0;
            var bh = Math.ceil(mipH / blockDim) | 0;
            var mipBytes = bw * bh * 16;

            var encodeSrc2D = null;
            var encodeSrcIsUserTex = false;
            var encodeBaseLevel = 0;
            var encodeIsSrgb = isSrgb ? 1 : 0;

            if (generateMipmaps && mip > 0) {
              var prevW = Math.max(1, width >> (mip - 1));
              var prevH = Math.max(1, height >> (mip - 1));
              var dstScratch = this.ensureMipScratchTexture(gl, (mip & 1) ? 0 : 1, mipW, mipH, mipFmt);
              this.renderMipDownsampleStep(
                gl, saved, mipEntry,
                prevMipTex, prevIsUserTex, dstScratch,
                prevW, prevH, mipW, mipH,
                (mip === 1 && isSrgb) ? 1 : 0,
                useAlphaWeight, isNormal
              );
              prevMipTex = dstScratch;
              prevIsUserTex = false;
              encodeSrc2D = dstScratch;
              encodeSrcIsUserTex = false;
              encodeBaseLevel = 0;
              encodeIsSrgb = generatedMipIsSrgb;
            } else if (srcKind === 0) {
              encodeSrc2D = srcGlTex;
              encodeSrcIsUserTex = true;
              encodeBaseLevel = mip;
            } else if (generateMipmaps && mip === 0) {
              encodeSrc2D = base2DTex;
              encodeSrcIsUserTex = false;
              encodeBaseLevel = 0;
            } else {
              encodeSrc2D = this.extractSliceTo2D(gl, saved, srcGlTex, srcKind, curSrcSlice, mip, mipW, mipH, isSrgb, isHdr);
              if (!encodeSrc2D) return 0;
              encodeSrcIsUserTex = false;
              encodeBaseLevel = 0;
            }

            this.renderEncodeMipToFbo(gl, saved, encodeEntry, encodeSrc2D, encodeSrcIsUserTex, encodeBaseLevel, mipW, mipH, bw, bh, mode, encodeIsSrgb, useAlphaWeight, 0);

            // Dual-PBO ping-pong zero-readback GPU DMA transfer: GL_RGBA32UI FBO -> PIXEL_PACK_BUFFER -> PIXEL_UNPACK_BUFFER -> ASTC texture
            var pbo = this.ensureSharedPbo(gl, mipBytes);
            gl.bindBuffer(gl.PIXEL_PACK_BUFFER, pbo);
            gl.readPixels(0, 0, bw, bh, gl.RGBA_INTEGER, gl.UNSIGNED_INT, 0);

            this.uploadPboToCompressedDestination(
              gl,
              pbo,
              0,
              dstGlTex,
              dstKind,
              curDstSlice,
              mip,
              mipW,
              mipH,
              0,
              0,
              mipW,
              mipH,
              glAstcFormat,
              mipBytes,
              dstIsImmutable
            );
          }
        }

        if (glHandle.ownsState && this.fbo) {
          gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.fbo);
          gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
        }
        return 1;
      } finally {
        this.releaseGlState(gl, glHandle);
      }
    },

    releaseAll: function() {
      var gl = this.gl;
      if (gl && !(typeof gl.isContextLost === 'function' && gl.isContextLost())) {
        var keys = Object.keys(this.programs);
        for (var i = 0; i < keys.length; i++) {
          var entry = this.programs[keys[i]];
          if (!entry) continue;
          if (entry.vs) {
            if (entry.program) gl.detachShader(entry.program, entry.vs);
            gl.deleteShader(entry.vs);
          }
          if (entry.fs) {
            if (entry.program) gl.detachShader(entry.program, entry.fs);
            gl.deleteShader(entry.fs);
          }
          if (entry.program) {
            gl.deleteProgram(entry.program);
          }
        }
        if (this.sliceArrayProg && this.sliceArrayProg.program) {
          gl.deleteProgram(this.sliceArrayProg.program);
        }
        if (this.sliceCubeProg && this.sliceCubeProg.program) {
          gl.deleteProgram(this.sliceCubeProg.program);
        }
        if (this.blockTex) gl.deleteTexture(this.blockTex);
        if (this.mipScratch[0]) gl.deleteTexture(this.mipScratch[0]);
        if (this.mipScratch[1]) gl.deleteTexture(this.mipScratch[1]);
        if (this.sliceTex) gl.deleteTexture(this.sliceTex);
        if (this.pboRing[0]) gl.deleteBuffer(this.pboRing[0]);
        if (this.pboRing[1]) gl.deleteBuffer(this.pboRing[1]);
        if (this.stripPbo) gl.deleteBuffer(this.stripPbo);
        for (var p = 0; p < this.asyncPboPool.length; p++) {
          if (this.asyncPboPool[p].pbo) gl.deleteBuffer(this.asyncPboPool[p].pbo);
        }
        var jobIds = Object.keys(this.asyncJobs);
        for (var j = 0; j < jobIds.length; j++) {
          var job = this.asyncJobs[jobIds[j]];
          if (job) {
            if (job.sync) gl.deleteSync(job.sync);
            if (job.pbo) gl.deleteBuffer(job.pbo);
          }
        }
        if (this.fbo) gl.deleteFramebuffer(this.fbo);
        if (this.readFbo) gl.deleteFramebuffer(this.readFbo);
        if (this.vao) gl.deleteVertexArray(this.vao);
        if (this.nearestSampler && typeof gl.deleteSampler === 'function') gl.deleteSampler(this.nearestSampler);
      }

      this.programs = {};
      this.vao = null;
      this.nearestSampler = null;
      this.immutableTexCache = (typeof WeakMap !== 'undefined') ? new WeakMap() : null;
      this.fbo = null;
      this.readFbo = null;
      this.blockTex = null;
      this.blockTexW = 0;
      this.blockTexH = 0;
      this.pboRing = [null, null];
      this.pboRingCap = [0, 0];
      this.pboRingIdx = 0;
      this.stripPbo = null;
      this.stripPboCap = 0;
      this.batchDepth = 0;
      this.batchSavedState = null;
      this.mipScratch = [null, null];
      this.mipScratchW = [0, 0];
      this.mipScratchH = [0, 0];
      this.mipScratchFormat = [0, 0];
      this.sliceTex = null;
      this.sliceTexW = 0;
      this.sliceTexH = 0;
      this.sliceTexFormat = 0;
      this.sliceArrayProg = null;
      this.sliceCubeProg = null;
      this.asyncJobs = {};
      this.asyncPboPool = [];
    }
  },

  AstcWebGL2_IsSupported: function() {
    return AstcWebGL2State.getContext() ? 1 : 0;
  },

  AstcWebGL2_SupportsHardwareAstc: function(isHdr) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    return (isHdr ? AstcWebGL2State.supportsAstcHdr : AstcWebGL2State.supportsAstcLdr) ? 1 : 0;
  },

  AstcWebGL2_SupportsFloatColorBuffer: function() {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    return AstcWebGL2State.hasColorBufferFloat ? 1 : 0;
  },

  AstcWebGL2_HasProgram: function(programKey) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    var entry = AstcWebGL2State.programs[programKey];
    return (entry && !entry.failed) ? 1 : 0;
  },

  AstcWebGL2_RegisterProgram: function(programKey, vsPtr, fsPtr, asyncCompile) {
    var gl = AstcWebGL2State.getContext();
    if (!gl || !vsPtr || !fsPtr) return 0;
    var vsSrc = UTF8ToString(vsPtr);
    var fsSrc = UTF8ToString(fsPtr);
    if (!vsSrc || !fsSrc) return 0;
    return AstcWebGL2State.registerProgram(gl, programKey, vsSrc, fsSrc, !!asyncCompile) ? 1 : 0;
  },

  AstcWebGL2_PollProgramReady: function(programKey) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return -1;
    var entry = AstcWebGL2State.programs[programKey];
    if (!entry || entry.failed) return -1;
    if (entry.linked) return 1;
    if (AstcWebGL2State.parallelCompileExt) {
      var done = gl.getProgramParameter(entry.program, AstcWebGL2State.COMPLETION_STATUS_KHR);
      if (!done) return 0;
    }
    return AstcWebGL2State.finalizeProgram(gl, entry) ? 1 : -1;
  },

  AstcWebGL2_ReleaseCache: function() {
    AstcWebGL2State.releaseAll();
  },

  AstcWebGL2_BeginBatch: function() {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    if (!AstcWebGL2State.ensureBaseResources(gl)) return 0;
    if (AstcWebGL2State.batchDepth === 0) {
      var st = AstcWebGL2State.saveGlState(gl);
      AstcWebGL2State.preparePipelineGlState(gl, st);
      AstcWebGL2State.batchSavedState = st;
    }
    AstcWebGL2State.batchDepth++;
    return AstcWebGL2State.batchDepth;
  },

  AstcWebGL2_EndBatch: function() {
    if (AstcWebGL2State.batchDepth <= 0) return 0;
    AstcWebGL2State.batchDepth--;
    if (AstcWebGL2State.batchDepth === 0) {
      var gl = AstcWebGL2State.gl;
      var st = AstcWebGL2State.batchSavedState;
      AstcWebGL2State.batchSavedState = null;
      if (gl && !(typeof gl.isContextLost === 'function' && gl.isContextLost())) {
        if (AstcWebGL2State.fbo) {
          gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, AstcWebGL2State.fbo);
          gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
        }
        AstcWebGL2State.restoreGlState(gl, st);
      }
    }
    return AstcWebGL2State.batchDepth;
  },

  AstcWebGL2_EncodeMipTailToTexture: function(
    encodeProgKey,
    mipProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    dstTexId,
    dstKind,
    dstSlice,
    width,
    height,
    startMip,
    mipCount,
    generateMipmaps,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight
  ) {
    return AstcWebGL2State.encodeMipTailToTexture(
      encodeProgKey, mipProgKey, srcTexId, srcKind, srcSlice, dstTexId, dstKind, dstSlice,
      width, height, startMip, mipCount, generateMipmaps, blockSlot, mode, isSrgb, isHdr, useAlphaWeight
    );
  },

  AstcWebGL2_EncodeToTexture: function(
    encodeProgKey,
    mipProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    dstTexId,
    dstKind,
    dstSlice,
    width,
    height,
    mipCount,
    generateMipmaps,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight
  ) {
    return AstcWebGL2State.encodeMipTailToTexture(
      encodeProgKey, mipProgKey, srcTexId, srcKind, srcSlice, dstTexId, dstKind, dstSlice,
      width, height, 0, mipCount, generateMipmaps, blockSlot, mode, isSrgb, isHdr, useAlphaWeight
    );
  },

  AstcWebGL2_EncodeStripToTexture: function(
    encodeProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    srcMip,
    dstTexId,
    dstKind,
    dstSlice,
    dstMip,
    mipW,
    mipH,
    stripY,
    stripH,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight
  ) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    if (blockSlot < 0 || blockSlot >= 6 || mipW <= 0 || mipH <= 0 || stripH <= 0) return 0;
    if (!(isHdr ? AstcWebGL2State.supportsAstcHdr : AstcWebGL2State.supportsAstcLdr)) return 0;

    var srcGlTex = AstcWebGL2State.getGlTexture(srcTexId);
    var dstGlTex = AstcWebGL2State.getGlTexture(dstTexId);
    if (!srcGlTex || !dstGlTex || srcGlTex === dstGlTex) return 0;

    var blockDim = AstcWebGL2State.BLOCK_DIMS[blockSlot];
    if (stripY < 0 || stripY >= mipH || (stripY % blockDim) !== 0) return 0;

    var effStripH = Math.min(stripH, mipH - stripY);
    if ((effStripH % blockDim) !== 0 && (stripY + effStripH) !== mipH) return 0;

    var bw = Math.ceil(mipW / blockDim) | 0;
    var stripBh = Math.ceil(effStripH / blockDim) | 0;
    var blockOffsetY = (stripY / blockDim) | 0;
    var stripBytes = bw * stripBh * 16;

    var encodeEntry = AstcWebGL2State.getReadyProgram(gl, encodeProgKey);
    if (!encodeEntry) return 0;
    if (!AstcWebGL2State.ensureBaseResources(gl)) return 0;

    var glAstcFormat = (isSrgb && !isHdr && mode !== 2)
      ? AstcWebGL2State.ASTC_SRGB_FORMATS[blockSlot]
      : AstcWebGL2State.ASTC_RGBA_FORMATS[blockSlot];

    var glHandle = AstcWebGL2State.acquireGlState(gl);
    var saved = glHandle.st;
    try {
      var encodeSrc2D = srcGlTex;
      var encodeSrcIsUserTex = (srcKind === 0);
      var encodeBaseLevel = srcMip;
      if (srcKind !== 0) {
        encodeSrc2D = AstcWebGL2State.extractSliceTo2D(gl, saved, srcGlTex, srcKind, srcSlice, srcMip, mipW, mipH, isSrgb, isHdr);
        if (!encodeSrc2D) return 0;
        encodeSrcIsUserTex = false;
        encodeBaseLevel = 0;
      }

      // Pass full (mipW, mipH) so bottom-edge block clamping is 100% byte-identical to untiled encode.
      AstcWebGL2State.renderEncodeMipToFbo(gl, saved, encodeEntry, encodeSrc2D, encodeSrcIsUserTex, encodeBaseLevel, mipW, mipH, bw, stripBh, mode, isSrgb ? 1 : 0, useAlphaWeight, blockOffsetY);

      var widthMultiple = (mipW % blockDim) === 0;
      var isFinalStrip = (stripY + effStripH) === mipH;
      if (widthMultiple) {
        // Direct per-strip compressedTexSubImage2D/3D upload (0 extra PBO staging memory).
        var pbo = AstcWebGL2State.ensureSharedPbo(gl, stripBytes);
        gl.bindBuffer(gl.PIXEL_PACK_BUFFER, pbo);
        gl.readPixels(0, 0, bw, stripBh, gl.RGBA_INTEGER, gl.UNSIGNED_INT, 0);

        AstcWebGL2State.uploadPboToCompressedDestination(
          gl,
          pbo,
          0,
          dstGlTex,
          dstKind,
          dstSlice,
          dstMip,
          mipW,
          mipH,
          0,
          stripY,
          mipW,
          effStripH,
          glAstcFormat,
          stripBytes
        );
      } else {
        // Chromium/ANGLE WEBGL_compressed_texture_astc forbids non-block-multiple sub-image widths
        // unless yoffset + height == mipH. Accumulate strip blocks into stripPbo via GPU-local
        // readPixels(offset) and commit the full mip in one GPU-to-GPU DMA on the final strip.
        var fullBh = Math.ceil(mipH / blockDim) | 0;
        var fullMipBytes = bw * fullBh * 16;
        var stripByteOffset = blockOffsetY * bw * 16;
        var stagePbo = AstcWebGL2State.ensureStripPbo(gl, fullMipBytes);
        gl.bindBuffer(gl.PIXEL_PACK_BUFFER, stagePbo);
        gl.readPixels(0, 0, bw, stripBh, gl.RGBA_INTEGER, gl.UNSIGNED_INT, stripByteOffset);

        if (isFinalStrip) {
          AstcWebGL2State.uploadPboToCompressedDestination(
            gl,
            stagePbo,
            0,
            dstGlTex,
            dstKind,
            dstSlice,
            dstMip,
            mipW,
            mipH,
            0,
            0,
            mipW,
            mipH,
            glAstcFormat,
            fullMipBytes
          );
        }
      }

      if (glHandle.ownsState && AstcWebGL2State.fbo) {
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, AstcWebGL2State.fbo);
        gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
      }
      return 1;
    } finally {
      AstcWebGL2State.releaseGlState(gl, glHandle);
    }
  },

  AstcWebGL2_EncodeRegionToTexture: function(
    encodeProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    srcMip,
    srcMipW,
    srcMipH,
    dstTexId,
    dstKind,
    dstSlice,
    dstMip,
    dstMipW,
    dstMipH,
    destX,
    destY,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight
  ) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return 0;
    if (blockSlot < 0 || blockSlot >= 6 || srcMipW <= 0 || srcMipH <= 0 || dstMipW <= 0 || dstMipH <= 0) return 0;
    if (!(isHdr ? AstcWebGL2State.supportsAstcHdr : AstcWebGL2State.supportsAstcLdr)) return 0;

    var srcGlTex = AstcWebGL2State.getGlTexture(srcTexId);
    var dstGlTex = AstcWebGL2State.getGlTexture(dstTexId);
    if (!srcGlTex || !dstGlTex || srcGlTex === dstGlTex) return 0;

    var blockDim = AstcWebGL2State.BLOCK_DIMS[blockSlot];
    if (destX < 0 || destY < 0 || (destX % blockDim) !== 0 || (destY % blockDim) !== 0) return 0;
    if (destX >= dstMipW || destY >= dstMipH) return 0;

    var srcRegionW = Math.min(srcMipW, dstMipW - destX);
    var srcRegionH = Math.min(srcMipH, dstMipH - destY);
    var bw = Math.ceil(srcRegionW / blockDim) | 0;
    var bh = Math.ceil(srcRegionH / blockDim) | 0;
    var dstUploadW = Math.min(bw * blockDim, dstMipW - destX);
    var dstUploadH = Math.min(bh * blockDim, dstMipH - destY);
    var mipBytes = bw * bh * 16;

    var encodeEntry = AstcWebGL2State.getReadyProgram(gl, encodeProgKey);
    if (!encodeEntry) return 0;
    if (!AstcWebGL2State.ensureBaseResources(gl)) return 0;

    var glAstcFormat = (isSrgb && !isHdr && mode !== 2)
      ? AstcWebGL2State.ASTC_SRGB_FORMATS[blockSlot]
      : AstcWebGL2State.ASTC_RGBA_FORMATS[blockSlot];

    var glHandle = AstcWebGL2State.acquireGlState(gl);
    var saved = glHandle.st;
    try {
      var pbo = AstcWebGL2State.ensureSharedPbo(gl, mipBytes);
      var encodeSrc2D = srcGlTex;
      var encodeSrcIsUserTex = (srcKind === 0);
      var encodeBaseLevel = srcMip;
      if (srcKind !== 0) {
        encodeSrc2D = AstcWebGL2State.extractSliceTo2D(gl, saved, srcGlTex, srcKind, srcSlice, srcMip, srcMipW, srcMipH, isSrgb, isHdr);
        if (!encodeSrc2D) return 0;
        encodeSrcIsUserTex = false;
        encodeBaseLevel = 0;
      }

      AstcWebGL2State.renderEncodeMipToFbo(gl, saved, encodeEntry, encodeSrc2D, encodeSrcIsUserTex, encodeBaseLevel, srcRegionW, srcRegionH, bw, bh, mode, isSrgb ? 1 : 0, useAlphaWeight, 0);

      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, pbo);
      gl.readPixels(0, 0, bw, bh, gl.RGBA_INTEGER, gl.UNSIGNED_INT, 0);

      AstcWebGL2State.uploadPboToCompressedDestination(
        gl,
        pbo,
        0,
        dstGlTex,
        dstKind,
        dstSlice,
        dstMip,
        dstMipW,
        dstMipH,
        destX,
        destY,
        dstUploadW,
        dstUploadH,
        glAstcFormat,
        mipBytes
      );

      if (glHandle.ownsState && AstcWebGL2State.fbo) {
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, AstcWebGL2State.fbo);
        gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
      }
      return 1;
    } finally {
      AstcWebGL2State.releaseGlState(gl, glHandle);
    }
  },

  AstcWebGL2_EncodeToBytesSync: function(
    encodeProgKey,
    mipProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    width,
    height,
    mipCount,
    generateMipmaps,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight,
    dstPtr,
    totalBytes
  ) {
    var gl = AstcWebGL2State.getContext();
    if (!gl || !dstPtr || totalBytes <= 0) return 0;
    if (blockSlot < 0 || blockSlot >= 6 || width <= 0 || height <= 0 || mipCount <= 0) return 0;

    var srcGlTex = AstcWebGL2State.getGlTexture(srcTexId);
    if (!srcGlTex) return 0;

    var encodeEntry = AstcWebGL2State.getReadyProgram(gl, encodeProgKey);
    if (!encodeEntry) return 0;

    var mipEntry = null;
    if (generateMipmaps && mipCount > 1) {
      mipEntry = AstcWebGL2State.getReadyProgram(gl, mipProgKey);
      if (!mipEntry) return 0;
    }

    if (!AstcWebGL2State.ensureBaseResources(gl)) return 0;

    var blockDim = AstcWebGL2State.BLOCK_DIMS[blockSlot];

    var glHandle = AstcWebGL2State.acquireGlState(gl);
    var saved = glHandle.st;
    try {
      var pbo = AstcWebGL2State.ensureSharedPbo(gl, totalBytes);
      var written = AstcWebGL2State.packSliceMipsToPbo(
        gl,
        saved,
        encodeEntry,
        mipEntry,
        srcGlTex,
        srcKind,
        srcSlice,
        width,
        height,
        mipCount,
        generateMipmaps,
        blockDim,
        mode,
        isSrgb,
        isHdr,
        useAlphaWeight,
        pbo,
        0
      );
      if (written !== totalBytes) return 0;

      var heapU8 = AstcWebGL2State.getHeapU8();
      if (!heapU8) return 0;
      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, pbo);
      gl.getBufferSubData(gl.PIXEL_PACK_BUFFER, 0, heapU8.subarray(dstPtr >>> 0, (dstPtr >>> 0) + totalBytes));
      return 1;
    } finally {
      AstcWebGL2State.releaseGlState(gl, glHandle);
    }
  },

  AstcWebGL2_BeginEncodeToBytesAsync: function(
    encodeProgKey,
    mipProgKey,
    srcTexId,
    srcKind,
    srcSlice,
    width,
    height,
    mipCount,
    generateMipmaps,
    blockSlot,
    mode,
    isSrgb,
    isHdr,
    useAlphaWeight,
    totalBytes
  ) {
    var gl = AstcWebGL2State.getContext();
    if (!gl || totalBytes <= 0) return 0;
    if (blockSlot < 0 || blockSlot >= 6 || width <= 0 || height <= 0 || mipCount <= 0) return 0;

    var srcGlTex = AstcWebGL2State.getGlTexture(srcTexId);
    if (!srcGlTex) return 0;

    var encodeEntry = AstcWebGL2State.getReadyProgram(gl, encodeProgKey);
    if (!encodeEntry) return 0;

    var mipEntry = null;
    if (generateMipmaps && mipCount > 1) {
      mipEntry = AstcWebGL2State.getReadyProgram(gl, mipProgKey);
      if (!mipEntry) return 0;
    }

    if (!AstcWebGL2State.ensureBaseResources(gl)) return 0;

    var blockDim = AstcWebGL2State.BLOCK_DIMS[blockSlot];

    var glHandle = AstcWebGL2State.acquireGlState(gl);
    var saved = glHandle.st;
    var pboItem = null;
    var jobCreated = false;
    try {
      pboItem = AstcWebGL2State.acquireAsyncPbo(gl, totalBytes);
      var written = AstcWebGL2State.packSliceMipsToPbo(
        gl,
        saved,
        encodeEntry,
        mipEntry,
        srcGlTex,
        srcKind,
        srcSlice,
        width,
        height,
        mipCount,
        generateMipmaps,
        blockDim,
        mode,
        isSrgb,
        isHdr,
        useAlphaWeight,
        pboItem.pbo,
        0
      );
      if (written !== totalBytes) return 0;

      var sync = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
      if (!sync) return 0;
      gl.flush();

      var jobId = AstcWebGL2State.nextJobId++;
      if (AstcWebGL2State.nextJobId > 0x7FFFFFF0) {
        AstcWebGL2State.nextJobId = 1;
      }
      AstcWebGL2State.asyncJobs[jobId] = {
        pbo: pboItem.pbo,
        capacity: pboItem.capacity,
        sync: sync,
        totalBytes: totalBytes
      };
      jobCreated = true;
      return jobId;
    } finally {
      if (!jobCreated && pboItem && pboItem.pbo) {
        gl.deleteBuffer(pboItem.pbo);
      }
      AstcWebGL2State.releaseGlState(gl, glHandle);
    }
  },

  AstcWebGL2_PollAsyncReadback: function(jobId) {
    var gl = AstcWebGL2State.getContext();
    if (!gl) return -1;
    var job = AstcWebGL2State.asyncJobs[jobId];
    if (!job || !job.sync) return -1;

    var status = gl.clientWaitSync(job.sync, 0, 0);
    if (status === gl.ALREADY_SIGNALED || status === gl.CONDITION_SATISFIED) {
      return 1;
    }
    if (status === gl.TIMEOUT_EXPIRED) {
      return 0;
    }
    return -1;
  },

  AstcWebGL2_CopyAsyncReadback: function(jobId, dstPtr, maxBytes) {
    var gl = AstcWebGL2State.getContext();
    if (!gl || !dstPtr) return 0;
    var job = AstcWebGL2State.asyncJobs[jobId];
    if (!job || maxBytes < job.totalBytes) return 0;

    var heapU8 = AstcWebGL2State.getHeapU8();
    if (!heapU8) return 0;

    var prevPackBuffer = gl.getParameter(gl.PIXEL_PACK_BUFFER_BINDING);
    try {
      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, job.pbo);
      gl.getBufferSubData(gl.PIXEL_PACK_BUFFER, 0, heapU8.subarray(dstPtr >>> 0, (dstPtr >>> 0) + job.totalBytes));
      return 1;
    } finally {
      gl.bindBuffer(gl.PIXEL_PACK_BUFFER, prevPackBuffer);
      if (job.sync) gl.deleteSync(job.sync);
      AstcWebGL2State.returnAsyncPbo(gl, job.pbo, job.capacity);
      delete AstcWebGL2State.asyncJobs[jobId];
    }
  },

  AstcWebGL2_FreeAsyncReadback: function(jobId) {
    var job = AstcWebGL2State.asyncJobs[jobId];
    if (!job) return;
    var gl = AstcWebGL2State.getContext();
    if (gl) {
      if (job.sync) gl.deleteSync(job.sync);
      // Delete rather than pool when cancelled mid-flight so no subsequent job touches an in-flight PBO.
      if (job.pbo) gl.deleteBuffer(job.pbo);
    }
    delete AstcWebGL2State.asyncJobs[jobId];
  }
};

autoAddDeps(AstcWebGL2GpuLibrary, '$AstcWebGL2State');
mergeInto(LibraryManager.library, AstcWebGL2GpuLibrary);
