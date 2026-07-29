#ifndef CDM_IOKIT_CD_H
#define CDM_IOKIT_CD_H

#include <stdint.h>

int CDMReadCD(const char *path, uint64_t lba, uint32_t sectorCount,
              uint8_t sectorArea, uint8_t sectorType,
              void *buffer, uint32_t *bufferLength);
int CDMGetCDSpeed(const char *path, uint16_t *kilobytesPerSecond);
int CDMSetCDSpeed(const char *path, uint16_t kilobytesPerSecond);
int CDMReadMCN(const char *path, char *output, uint32_t outputLength);
int CDMReadISRC(const char *path, uint8_t track, char *output, uint32_t outputLength);
int CDMReadTOCFormat(const char *path, uint8_t format, uint8_t formatAsTime,
                     uint8_t session, void *buffer, uint16_t *bufferLength);

#endif
