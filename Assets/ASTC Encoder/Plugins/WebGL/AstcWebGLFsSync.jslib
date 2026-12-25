var AstcWebGLFsSyncPlugin = {
  $AstcFsSyncState: {
    inFlight: false,
    pending: false,
    timerId: null,
    debounceMs: 50,

    resolveFs: function() {
      if (typeof FS !== 'undefined' && FS && typeof FS.syncfs === 'function') {
        return FS;
      }
      if (typeof Module !== 'undefined' && Module && Module.FS && typeof Module.FS.syncfs === 'function') {
        return Module.FS;
      }
      return null;
    },

    runSync: function() {
      AstcFsSyncState.timerId = null;
      var fsObj = AstcFsSyncState.resolveFs();
      if (!fsObj) {
        AstcFsSyncState.pending = false;
        return;
      }
      if (AstcFsSyncState.inFlight) {
        AstcFsSyncState.pending = true;
        return;
      }

      AstcFsSyncState.inFlight = true;
      AstcFsSyncState.pending = false;
      try {
        // populate=false flushes Emscripten in-memory IDBFS (/idbfs) changes to browser IndexedDB.
        fsObj.syncfs(false, function(err) {
          AstcFsSyncState.inFlight = false;
          if (err && typeof console !== 'undefined' && console.warn) {
            console.warn('[AstcDiskCache] FS.syncfs warning:', err);
          }
          if (AstcFsSyncState.pending) {
            AstcFsSyncState.schedule();
          }
        });
      } catch (e) {
        AstcFsSyncState.inFlight = false;
        if (typeof console !== 'undefined' && console.warn) {
          console.warn('[AstcDiskCache] FS.syncfs exception:', e);
        }
      }
    },

    schedule: function() {
      if (AstcFsSyncState.timerId !== null) {
        return;
      }
      if (AstcFsSyncState.inFlight) {
        AstcFsSyncState.pending = true;
        return;
      }
      if (typeof setTimeout === 'function') {
        AstcFsSyncState.timerId = setTimeout(AstcFsSyncState.runSync, AstcFsSyncState.debounceMs);
      } else {
        AstcFsSyncState.runSync();
      }
    }
  },

  AstcWebGL_ScheduleFsSync__deps: ['$AstcFsSyncState'],
  AstcWebGL_ScheduleFsSync: function() {
    AstcFsSyncState.schedule();
  }
};

mergeInto(LibraryManager.library, AstcWebGLFsSyncPlugin);
