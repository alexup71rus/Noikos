#ifndef NOIKOS_VOICE_ARCHIVE_H
#define NOIKOS_VOICE_ARCHIVE_H

typedef struct NoikosVoiceArchive NoikosVoiceArchive;

NoikosVoiceArchive *NoikosVoiceArchiveOpen(const char *path);
// A negative result indicates a corrupt or unreadable stream; zero indicates EOF.
int NoikosVoiceArchiveRead(NoikosVoiceArchive *archive, void *buffer, int count);
void NoikosVoiceArchiveClose(NoikosVoiceArchive *archive);

#endif
