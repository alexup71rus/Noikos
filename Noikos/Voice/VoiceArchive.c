#include "VoiceArchive.h"

#include <bzlib.h>
#include <stdio.h>
#include <stdlib.h>

struct NoikosVoiceArchive {
    FILE *file;
    BZFILE *stream;
    int ended;
};

NoikosVoiceArchive *NoikosVoiceArchiveOpen(const char *path) {
    NoikosVoiceArchive *archive = calloc(1, sizeof(*archive));
    if (!archive) return NULL;

    archive->file = fopen(path, "rb");
    if (!archive->file) {
        free(archive);
        return NULL;
    }

    int status;
    archive->stream = BZ2_bzReadOpen(&status, archive->file, 0, 0, NULL, 0);
    if (status != BZ_OK) {
        NoikosVoiceArchiveClose(archive);
        return NULL;
    }
    return archive;
}

int NoikosVoiceArchiveRead(NoikosVoiceArchive *archive, void *buffer, int count) {
    if (archive->ended) return 0;

    int status;
    int result = BZ2_bzRead(&status, archive->stream, buffer, count);
    if (status == BZ_STREAM_END) archive->ended = 1;
    if (status != BZ_OK && status != BZ_STREAM_END) return -1;
    return result;
}

void NoikosVoiceArchiveClose(NoikosVoiceArchive *archive) {
    if (archive->stream) {
        int status;
        BZ2_bzReadClose(&status, archive->stream);
    }
    fclose(archive->file);
    free(archive);
}
