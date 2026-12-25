using System;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Configuration options for runtime ASTC texture compression.
    /// Provides a single extensible entry point for basic and advanced encoder settings.
    /// </summary>
    [Serializable]
    public struct AstcCompressOptions
    {
        /// <summary>Semantic texture type (Default color/data map or Normal map).</summary>
        public TextureType TextureType;

        /// <summary>ASTC block footprint (larger blocks yield higher compression ratio).</summary>
        public BlockSize BlockSize;

        /// <summary>Encoder search quality preset.</summary>
        public CompressQuality Quality;

        /// <summary>Execution backend (Auto prefers GPU with automatic CPU fallback).</summary>
        public EncodeBackend Backend;

        /// <summary>
        /// Worker thread count for the CPU backend.
        /// 1 = single-threaded, &lt;= 0 = auto-select based on CPU cores.
        /// </summary>
        public int ThreadCount;

        /// <summary>
        /// Weight RGB error by alpha transparency (recommended only for true transparency textures;
        /// leave false for channel-packed maps such as ORM/MRAO).
        /// </summary>
        public bool UseAlphaWeight;

        /// <summary>
        /// Radius for alpha-weight scaling in the CPU backend (defaults to 1 when <see cref="UseAlphaWeight"/> is true
        /// to minimize color bleed under bilinear filtering).
        /// </summary>
        public uint AlphaScaleRadius;

        /// <summary>
        /// Enable perceptual error metrics in the CPU backend (optimizes for visual quality rather than pure PSNR).
        /// </summary>
        public bool UsePerceptual;

        /// <summary>Whether to encode all mipmap levels present on the input texture (ignored by single-level .astc export).</summary>
        public bool IncludeMipmaps;

        /// <summary>
        /// When true and using the GPU backend on a single-mip source texture, automatically generates a full
        /// sRGB-aware / normal-renormalizing mipmap chain on the GPU and compresses all levels in one pass.
        /// </summary>
        public bool GenerateMipmaps;

        /// <summary>For in-place <see cref="Encoder.Compress(UnityEngine.Texture2D, AstcCompressOptions)"/>, whether to release CPU pixel memory after uploading.</summary>
        public bool MakeNoLongerReadable;

        /// <summary>
        /// When true on synchronous main-thread CPU compression calls, dispatches astcenc worker slices
        /// via Unity's native <see cref="Unity.Jobs.IJobParallelFor"/> Job System instead of .NET ThreadPool.
        /// Ignored on background async tasks where Unity Job scheduling is disallowed.
        /// </summary>
        public bool UseUnityJobSystem;

        /// <summary>
        /// When true and the target ASTC <see cref="UnityEngine.Experimental.Rendering.GraphicsFormat"/> is not supported
        /// for hardware sampling on the current device (e.g., desktop WebGL 2.0 / WebGPU browsers or desktop GPUs without
        /// hardware ASTC), texture-producing APIs (<see cref="Encoder.CompressToTexture(UnityEngine.Texture, AstcCompressOptions)"/>,
        /// <see cref="Encoder.CompressToTextureAsync(UnityEngine.Texture, AstcCompressOptions, System.Threading.CancellationToken)"/>,
        /// <see cref="AstcCompressionQueue.EnqueueToTexture"/>, <see cref="Encoder.CompressCubemap"/>, and
        /// <see cref="Encoder.CompressTexture2DArray"/>) first encode through the selected GPU or CPU ASTC pipeline and then
        /// software-decompress all mip levels via the CPU/WASM backend into an uncompressed RGBA8/sRGB or RGBA16F texture.
        /// </summary>
        public bool FallbackToSoftwareDecompress;

        /// <summary>Default balanced runtime compression options (Default color, ASTC 6x6, Fast, Auto backend).</summary>
        public static AstcCompressOptions Default => new AstcCompressOptions
        {
            TextureType = TextureType.Default,
            BlockSize = AstcEnumValues.DefaultBlockSize,
            Quality = AstcEnumValues.DefaultFastQuality,
            Backend = EncodeBackend.Auto,
            ThreadCount = 0,
            UseAlphaWeight = false,
            AlphaScaleRadius = 1u,
            UsePerceptual = false,
            IncludeMipmaps = true,
            GenerateMipmaps = false,
            MakeNoLongerReadable = true,
            UseUnityJobSystem = false,
            FallbackToSoftwareDecompress = false,
        };

        /// <summary>Preset configured for tangent-space normal maps (linear GGGR encoding).</summary>
        public static AstcCompressOptions NormalMap => new AstcCompressOptions
        {
            TextureType = TextureType.Normal,
            BlockSize = AstcEnumValues.DefaultBlockSize,
            Quality = AstcEnumValues.DefaultFastQuality,
            Backend = EncodeBackend.Auto,
            ThreadCount = 0,
            UseAlphaWeight = false,
            AlphaScaleRadius = 0u,
            UsePerceptual = false,
            IncludeMipmaps = true,
            GenerateMipmaps = false,
            MakeNoLongerReadable = true,
            UseUnityJobSystem = false,
            FallbackToSoftwareDecompress = false,
        };

        /// <summary>Preset configured for alpha-blended transparent textures (UI, foliage, decals).</summary>
        public static AstcCompressOptions Transparent => new AstcCompressOptions
        {
            TextureType = TextureType.Default,
            BlockSize = AstcEnumValues.DefaultBlockSize,
            Quality = AstcEnumValues.DefaultFastQuality,
            Backend = EncodeBackend.Auto,
            ThreadCount = 0,
            UseAlphaWeight = true,
            AlphaScaleRadius = 1u,
            UsePerceptual = false,
            IncludeMipmaps = true,
            GenerateMipmaps = false,
            MakeNoLongerReadable = true,
            UseUnityJobSystem = false,
            FallbackToSoftwareDecompress = false,
        };
    }
}
