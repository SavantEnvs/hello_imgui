// Fuzz HelloImGui::LoadImageDataFromEncodedData (public API, image_from_asset.h): the image
// decoder behind ImageFromAsset / window icons (bundled stb_image: PNG, JPEG, BMP, GIF, TGA, PSD,
// HDR, PNM). The first byte selects desired_channels (0, 1, 3 or 4, as the API documents).
// Mayhem run 3 (fuzz-image-decode/3) reports 8 defects, all in the bundled stb_image:
// - real UB: #3971625 memcpy(NULL, .., 0) in stbi__getn (zero-length first PNG IDAT);
//   #3973920 abs(INT_MIN) on the BMP height in stbi__bmp_load (stb_image.h:5543);
//   #3973842 out-of-range float -> unsigned char in stbi__psd_load's un-premultiply (:6301).
// - oversized allocations (CWE-789, 5 of the 8): stb_image allocates from the header's declared
//   size (it only rejects dimensions over STBI_MAX_DIMENSIONS, 1<<24, which hello_imgui keeps), so
//   a tiny file can ask for gigabytes: #3971650 / #3971633 (GIF: stbi__gif_load_next allocates
//   w*h*4), #3973054 (PSD: stbi__psd_load allocates from the declared w*h), #3973799
//   (stbi__convert_format allocates req_comp*w*h when converting channels) and #3971784 (same
//   class, no app frame). It is upstream behaviour that any app loading an untrusted image
//   inherits, so it is reported, not filtered here.
#include "hello_imgui/image_from_asset.h"

#include <cstddef>
#include <cstdint>

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    if (size < 1)
        return -1;
    static const int kChannels[4] = {0, 1, 3, 4};
    int channels = kChannels[data[0] & 3];
    HelloImGui::ImageData img = HelloImGui::LoadImageDataFromEncodedData(data + 1, size - 1, channels);
    if (img.data)
    {
        // touch every decoded byte, so a short buffer shows up under ASan
        int ch = channels ? channels : img.channels;
        size_t n = (size_t)img.width * (size_t)img.height * (size_t)ch;
        volatile unsigned sum = 0;
        for (size_t i = 0; i < n; ++i)
            sum += img.data[i];
        (void)sum;
    }
    img.Free();
    return 0;
}
