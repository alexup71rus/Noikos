#ifndef NOIKOS_SILERO_RUNTIME_H
#define NOIKOS_SILERO_RUNTIME_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NoikosSilero NoikosSilero;
// The synthesis actor serializes access. Output is borrowed until the next call.
typedef struct {
    const float *data;
    size_t count;
} SileroFloats;

NoikosSilero *NoikosSileroCreate(const char *path);
void NoikosSileroDestroy(NoikosSilero *runtime);
bool NoikosSileroStress(NoikosSilero *, const int64_t *ids, size_t count,
                        const int64_t *offsets, size_t words, SileroFloats *stress, SileroFloats *yo);
bool NoikosSileroHomographs(NoikosSilero *, const int64_t *ids, size_t width,
                            const int64_t *starts, const int64_t *ends, size_t rows, SileroFloats *scores);
bool NoikosSileroSpeak(NoikosSilero *, const int64_t *ids, size_t count, int64_t speaker, float speed,
                       bool (*cancelled)(void), SileroFloats *samples);
#ifdef __cplusplus
}
#endif
#endif
