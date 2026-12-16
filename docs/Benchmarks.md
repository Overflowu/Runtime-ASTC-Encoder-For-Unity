# Runtime ASTC Encoder — Performance Benchmarks & Regression Baseline

- **Updated**: `2026-12-16 11:11 UTC` | **Commit**: `af2a54f` | [GitHub Actions Run](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/runs/49782387398)
- **Baseline Comparison**: Deltas (`Δ vs Baseline`) compare each benchmark's median latency against the previous saved snapshot in `docs/benchmarks/baseline.json` (`🚀` ≥ 5% faster, `⚠️` ≥ 15% slower).

## 2. Cross-Platform Native CPU (`astc-encoder v5.7.1`)

| Platform / CPU | Benchmark | ISA | Threads | Min (ms) | Median (ms) | P95 (ms) | MP/s | Δ vs Baseline |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_4x4_Fast_4T` | `AVX2` | 4 | 58.80 | **58.98** | 69.75 | 4.45 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_4x4_Medium_4T` | `AVX2` | 4 | 179.39 | **190.60** | 194.82 | 1.38 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_6x6_Fast_4T` | `AVX2` | 4 | 39.94 | **40.03** | 40.10 | 6.55 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_6x6_Medium_4T` | `AVX2` | 4 | 172.75 | **173.31** | 183.90 | 1.51 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_8x8_Fast_4T` | `AVX2` | 4 | 31.51 | **33.98** | 39.06 | 7.71 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_8x8_Medium_4T` | `AVX2` | 4 | 87.28 | **87.49** | 98.31 | 3.00 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_12x12_Fast_4T` | `AVX2` | 4 | 69.69 | **69.86** | 80.37 | 3.75 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_12x12_Medium_4T` | `AVX2` | 4 | 298.41 | **309.08** | 309.27 | 0.85 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_Decompress_512_ASTC_6x6_4T` | `AVX2` | 4 | 1.26 | **1.28** | 1.34 | 204.99 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_4x4_Fast_4T` | `SSE4.1` | 4 | 64.33 | **64.46** | 74.78 | 4.07 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_4x4_Medium_4T` | `SSE4.1` | 4 | 193.31 | **193.78** | 204.32 | 1.35 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_6x6_Fast_4T` | `SSE4.1` | 4 | 43.73 | **43.81** | 48.44 | 5.98 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_6x6_Medium_4T` | `SSE4.1` | 4 | 180.13 | **184.24** | 188.22 | 1.42 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_8x8_Fast_4T` | `SSE4.1` | 4 | 34.01 | **34.02** | 34.10 | 7.71 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_8x8_Medium_4T` | `SSE4.1` | 4 | 91.99 | **92.61** | 103.67 | 2.83 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_12x12_Fast_4T` | `SSE4.1` | 4 | 69.60 | **69.67** | 83.07 | 3.76 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_12x12_Medium_4T` | `SSE4.1` | 4 | 283.04 | **294.04** | 298.15 | 0.89 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_Decompress_512_ASTC_6x6_4T` | `SSE4.1` | 4 | 1.83 | **1.86** | 1.91 | 141.16 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_4x4_Fast_3T` | `ARM64_NEON` | 3 | 57.77 | **68.24** | 71.14 | 3.84 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_4x4_Medium_3T` | `ARM64_NEON` | 3 | 162.03 | **179.13** | 195.73 | 1.46 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_6x6_Fast_3T` | `ARM64_NEON` | 3 | 39.19 | **40.33** | 48.51 | 6.50 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_6x6_Medium_3T` | `ARM64_NEON` | 3 | 157.62 | **171.45** | 176.46 | 1.53 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_8x8_Fast_3T` | `ARM64_NEON` | 3 | 28.21 | **33.39** | 40.22 | 7.85 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_8x8_Medium_3T` | `ARM64_NEON` | 3 | 74.89 | **79.20** | 82.77 | 3.31 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_12x12_Fast_3T` | `ARM64_NEON` | 3 | 58.36 | **64.52** | 69.04 | 4.06 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_12x12_Medium_3T` | `ARM64_NEON` | 3 | 226.99 | **261.18** | 284.12 | 1.00 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_Decompress_512_ASTC_6x6_3T` | `ARM64_NEON` | 3 | 1.81 | **2.05** | 2.79 | 128.03 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_4x4_Fast_4T` | `SSE4.1` | 4 | 55.94 | **56.12** | 56.20 | 4.67 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_4x4_Medium_4T` | `SSE4.1` | 4 | 175.16 | **175.42** | 175.88 | 1.49 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_6x6_Fast_4T` | `SSE4.1` | 4 | 40.89 | **41.06** | 41.13 | 6.38 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_6x6_Medium_4T` | `SSE4.1` | 4 | 161.87 | **162.31** | 162.55 | 1.61 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_8x8_Fast_4T` | `SSE4.1` | 4 | 30.65 | **30.69** | 34.12 | 8.54 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_8x8_Medium_4T` | `SSE4.1` | 4 | 78.95 | **79.03** | 79.73 | 3.32 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_12x12_Fast_4T` | `SSE4.1` | 4 | 57.71 | **57.83** | 58.42 | 4.53 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_12x12_Medium_4T` | `SSE4.1` | 4 | 230.80 | **232.32** | 232.82 | 1.13 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_Decompress_512_ASTC_6x6_4T` | `SSE4.1` | 4 | 1.78 | **1.80** | 1.82 | 145.50 | new |
