# 2-6xVideosCompressor
Lossless ~2-6x videos compressor for .mp4 &amp; .mov videos.
Was made for myself, but I want to share it for everyone.

---

This script utiziling GPU (tested on NVIDIA only). 

CPU version is also exist, but may be released later.

For now you can check the code about how to switch to CPU.

---

## How to use it
1. Download files from this repository to any folder, e.g. `2-6xVideoCompressor`
2. Create subfolder named `src` inside it
3. Put the videos inside it (in formats `.mp4` and/or `.mov`, letter-case of extensions is not matter) you want to compress
4. Run `!!! run_compress.bat` and just wait (or spectate the result)

- Converted videos will be placed to `out` folder near the `src` with preserving your structure
- No any file will break, you can corrupt the process any time you want, not finished videos will be removed from `out` folder in next run of the script and recompress again
- Successfully converted source videos will be kept inside `_success` subfolder inside `src`, so you should delete them manually (and compare if you want to check the quality of result). `_success` folder is not scannable inside `src` for gathering videos to compress
- Compressed files will have ` --` suffix in their name so you know those files were compressed
- Recompression of already compressed videos (advanced usage) is allowed with special flag, just check the scripts code and how it works, but in most cases this is not needed, so I have no time for instructions here about this one feature

---

Working only on Windows. `ffmpeg` must be installed (I was installed it via `winget`).
