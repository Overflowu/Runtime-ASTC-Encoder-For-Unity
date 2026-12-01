using Aperture.Astcenc.Runtime;
using System.IO;
using UnityEngine;

public class Sample : MonoBehaviour
{
    /// <summary>
    /// Input texture (CPU backend requires Read/Write enabled; GPU backend also supports non-readable textures).
    /// </summary>
    public Texture2D inputTexture;
    public Texture2D outputTexture;
    public BlockSize blockSize = BlockSize.ASTC_6x6;
    public CompressQuality quality = CompressQuality.Fast;
    public EncodeBackend backend = EncodeBackend.Auto;

    private bool m_OwnsOutputTexture;

    void Start()
    {
        if (inputTexture == null)
            return;

        bool includeMips = inputTexture.mipmapCount > 1;
        outputTexture = inputTexture.CompressToTexture(
            TextureType.Default,
            blockSize,
            quality,
            includeMipmaps: includeMips,
            backend: backend);
        if (outputTexture == null)
        {
            // Host GPU does not support hardware ASTC sampling (e.g., Windows desktop Editor):
            // encode to KTX and load with automatic CPU software-decompression fallback for preview.
            var options = AstcCompressOptions.Default;
            options.TextureType = TextureType.Default;
            options.BlockSize = blockSize;
            options.Quality = quality;
            options.IncludeMipmaps = includeMips;
            options.Backend = backend;
            byte[] ktxBytes = inputTexture.EncodeToKTX(options);
            if (ktxBytes != null)
            {
                outputTexture = Encoder.LoadFromKTX(ktxBytes, makeNoLongerReadable: false, textureName: inputTexture.name);
            }
        }
        m_OwnsOutputTexture = outputTexture != null;

        byte[] fileData = inputTexture.EncodeToASTC(TextureType.Default, blockSize, quality, backend: backend);
        if (fileData != null)
        {
            string outputDir = Application.isEditor ? Application.dataPath : Application.persistentDataPath;
            string filePath = Path.Combine(outputDir, "outputTexture.astc");
            try
            {
                File.WriteAllBytes(filePath, fileData);
            }
            catch (IOException ex)
            {
                Debug.LogError($"Failed to write ASTC file to '{filePath}': {ex.Message}");
            }
        }
    }

    void OnDestroy()
    {
        if (m_OwnsOutputTexture && outputTexture != null)
        {
            Destroy(outputTexture);
            outputTexture = null;
            m_OwnsOutputTexture = false;
        }
    }
}
