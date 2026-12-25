using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using UnityEngine;
using UnityEngine.Experimental.Rendering;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Persistent on-disk ASTC texture cache backed by standard KTX v1 files (with full mipmap chains).
    /// Enables "compress once, load instantly on subsequent launches" workflows for downloaded or procedural textures.
    /// On WebGL builds, automatically flushes Emscripten's IDBFS (/idbfs) virtual filesystem to browser IndexedDB.
    /// </summary>
    public static class AstcDiskCache
    {
#if UNITY_WEBGL && !UNITY_EDITOR
        [DllImport("__Internal")]
        private static extern void AstcWebGL_ScheduleFsSync();
#endif

        /// <summary>
        /// Schedules a debounced, non-overlapping Emscripten <c>FS.syncfs(false, ...)</c> flush to browser IndexedDB on WebGL builds.
        /// Safe no-op on non-WebGL platforms and in the Unity Editor.
        /// </summary>
        internal static void SchedulePersistentFsSync()
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            try
            {
                AstcWebGL_ScheduleFsSync();
            }
            catch (Exception ex)
            {
                Debug.LogWarning($"[AstcDiskCache] Failed to schedule WebGL IndexedDB FS.syncfs: {ex.Message}");
            }
#endif
        }
        /// <summary>
        /// Attempts to load a cached KTX v1 ASTC texture from <paramref name="cachePath"/>.
        /// Returns null if the file does not exist or is corrupted.
        /// </summary>
        public static Texture2D TryLoad(string cachePath, bool makeNoLongerReadable = true, string textureName = null)
        {
            if (string.IsNullOrEmpty(cachePath) || !File.Exists(cachePath))
                return null;

            try
            {
                byte[] bytes = File.ReadAllBytes(cachePath);
                return AstcKtxContainer.LoadTexture(bytes, makeNoLongerReadable, textureName);
            }
            catch (Exception ex)
            {
                Debug.LogError($"Failed to load cached ASTC KTX from '{cachePath}': {ex.Message}");
                return null;
            }
        }

        /// <summary>
        /// Asynchronously loads a cached KTX v1 ASTC texture from disk (file I/O off the main thread, GPU upload on caller thread).
        /// </summary>
        public static async Task<Texture2D> TryLoadAsync(string cachePath, bool makeNoLongerReadable = true, string textureName = null, CancellationToken cancellationToken = default)
        {
            if (string.IsNullOrEmpty(cachePath) || !File.Exists(cachePath))
                return null;

            try
            {
#if UNITY_WEBGL && !UNITY_EDITOR
                await Task.Yield();
                cancellationToken.ThrowIfCancellationRequested();
                if (!File.Exists(cachePath))
                    return null;
                byte[] bytes = File.ReadAllBytes(cachePath);
#else
                byte[] bytes = await Task.Run(() => File.ReadAllBytes(cachePath), cancellationToken);
#endif
                cancellationToken.ThrowIfCancellationRequested();
                return await AstcKtxContainer.LoadTextureAsync(bytes, makeNoLongerReadable, textureName, fallbackToSoftwareDecompress: true, cancellationToken);
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception ex)
            {
                Debug.LogError($"Failed to asynchronously load cached ASTC KTX from '{cachePath}': {ex.Message}");
                return null;
            }
        }

        /// <summary>
        /// Compresses <paramref name="source"/> asynchronously, saves the resulting KTX v1 file atomically to <paramref name="cachePath"/>,
        /// and returns the GPU-ready ASTC <see cref="Texture2D"/>.
        /// </summary>
        public static async Task<Texture2D> CompressAndSaveAsync(
            Texture source,
            string cachePath,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (source == null)
                return null;

            int width = source.width;
            int height = source.height;
            string texName = source.name;
            GraphicsFormat targetFormat = Encoder.GetTargetAstcFormat(source.graphicsFormat, options.BlockSize, options.TextureType);

            using AstcRaw raw = await source.CompressTextureAsync(options, cancellationToken);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();
            int mipCount = AstcKtxContainer.InferMipCount(raw.Length, width, height, options.BlockSize);
            if (mipCount <= 0)
                return null;

            byte[] ktxBytes = AstcKtxContainer.Encode(raw, width, height, mipCount, targetFormat);

            if (!string.IsNullOrEmpty(cachePath))
            {
                await WriteFileAtomicAsync(cachePath, ktxBytes, cancellationToken);
            }

            cancellationToken.ThrowIfCancellationRequested();

            if (Encoder.CanCreateAstcTexture(targetFormat))
            {
                TextureCreationFlags flags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
                var tex = new Texture2D(width, height, targetFormat, mipCount, flags);
                try
                {
                    if (!string.IsNullOrEmpty(texName))
                        tex.name = texName;
                    tex.LoadRawTextureData(raw.Data, raw.Length);
                    tex.Apply(false, options.MakeNoLongerReadable);
                    return tex;
                }
                catch
                {
                    UnityEngine.Object.DestroyImmediate(tex);
                    throw;
                }
            }

            return await AstcKtxContainer.SoftwareDecompressRawToTextureAsync(
                raw,
                width,
                height,
                mipCount,
                options.BlockSize,
                targetFormat,
                options.MakeNoLongerReadable,
                texName,
                options.ThreadCount <= 0 ? 1 : options.ThreadCount,
                cancellationToken);
        }

        /// <summary>
        /// Loads the cached ASTC texture from <paramref name="cachePath"/> if present and valid;
        /// otherwise invokes <paramref name="sourceProvider"/>, compresses to ASTC, saves atomically to disk, and returns the texture.
        /// </summary>
        public static async Task<Texture2D> LoadOrCompressAsync(
            string cachePath,
            Func<Task<Texture>> sourceProvider,
            AstcCompressOptions options,
            bool destroySourceAfterCompress = false,
            CancellationToken cancellationToken = default)
        {
            Texture2D cached = await TryLoadAsync(cachePath, options.MakeNoLongerReadable, null, cancellationToken);
            if (cached != null)
                return cached;

            if (sourceProvider == null)
                return null;

            Texture source = await sourceProvider();
            if (source == null)
                return null;

            try
            {
                return await CompressAndSaveAsync(source, cachePath, options, cancellationToken);
            }
            finally
            {
                if (destroySourceAfterCompress && source != null)
                {
                    UnityEngine.Object.Destroy(source);
                }
            }
        }

#if UNITY_WEBGL && !UNITY_EDITOR
        private static async Task WriteFileAtomicAsync(string path, byte[] data, CancellationToken cancellationToken)
        {
            await Task.Yield();
            cancellationToken.ThrowIfCancellationRequested();

            string dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            // Emscripten's IDBFS/MEMFS does not reliably support Win32-style File.Replace;
            // write to a unique sibling temp file, remove any existing destination, move into place,
            // and schedule a debounced, guard-flagged FS.syncfs(false, ...) flush to IndexedDB.
            string tempPath = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllBytes(tempPath, data);
                if (File.Exists(path))
                {
                    File.Delete(path);
                }
                File.Move(tempPath, path);
            }
            catch
            {
                if (File.Exists(tempPath))
                {
                    try { File.Delete(tempPath); } catch { }
                }
                throw;
            }

            SchedulePersistentFsSync();
        }
#else
        private static Task WriteFileAtomicAsync(string path, byte[] data, CancellationToken cancellationToken)
        {
            return Task.Run(() =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                string dir = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
                {
                    Directory.CreateDirectory(dir);
                }

                string tempPath = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try
                {
                    File.WriteAllBytes(tempPath, data);
                    if (File.Exists(path))
                    {
                        File.Replace(tempPath, path, null);
                    }
                    else
                    {
                        try
                        {
                            File.Move(tempPath, path);
                        }
                        catch (IOException) when (File.Exists(path))
                        {
                            // Another concurrent writer created the cache file first; replace atomically.
                            File.Replace(tempPath, path, null);
                        }
                    }
                }
                catch
                {
                    if (File.Exists(tempPath))
                    {
                        try { File.Delete(tempPath); } catch { }
                    }
                    throw;
                }
            }, cancellationToken);
        }
#endif
    }
}
