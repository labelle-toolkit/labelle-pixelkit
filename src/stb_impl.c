/* Single home for the stb implementations — the headers are vendored in
 * vendor/ and everything else includes them declaration-only. */
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#define STBI_NO_STDIO
#include "stb_image.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

/* The prototypes src/stb.zig declares by hand (Zig 0.17 has no @cImport).
 * Redeclaring them here makes the C compiler reject the build if a vendored
 * header update ever changes one of them. Keep in sync with src/stb.zig. */
unsigned char *stbi_load_from_memory(unsigned char const *buffer, int len, int *x, int *y, int *channels_in_file, int desired_channels);
void stbi_image_free(void *retval_from_stbi_load);
int stbi_write_png(char const *filename, int w, int h, int comp, const void *data, int stride_in_bytes);
