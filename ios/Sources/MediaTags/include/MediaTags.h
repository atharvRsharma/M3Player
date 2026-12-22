#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
void m3_album_position(const char *path, int *disc, int *track);
bool m3_write_tags(const char *path, const char *title, const char *artist, bool movie,
                   const uint8_t *jpeg, unsigned int length, const char *keys, const char *values);
#ifdef __cplusplus
}
#endif
