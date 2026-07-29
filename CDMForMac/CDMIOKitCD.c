#include "CDMIOKitCD.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <limits.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <IOKit/storage/IOCDMediaBSDClient.h>

static int CDMOpen(const char *path) {
    char blockPath[PATH_MAX];
    const char *openPath = path;
    const char *rawPrefix = "/dev/rdisk";
    if (strncmp(path, rawPrefix, strlen(rawPrefix)) == 0) {
        snprintf(blockPath, sizeof(blockPath), "/dev/disk%s", path + strlen(rawPrefix));
        openPath = blockPath;
    }
    int descriptor = open(openPath, O_RDONLY | O_NONBLOCK);
    return descriptor;
}

int CDMReadCD(const char *path, uint64_t lba, uint32_t sectorCount,
              uint8_t sectorArea, uint8_t sectorType,
              void *buffer, uint32_t *bufferLength) {
    if (!path || !buffer || !bufferLength || sectorCount == 0) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    dk_cd_read_t request;
    memset(&request, 0, sizeof(request));
    request.offset = lba * 2352ULL;
    request.sectorArea = sectorArea;
    request.sectorType = sectorType;
    request.bufferLength = *bufferLength;
    request.buffer = buffer;
    int result = ioctl(descriptor, DKIOCCDREAD, &request);
    int code = result == 0 ? 0 : errno;
    *bufferLength = request.bufferLength;
    close(descriptor);
    return code;
}

int CDMGetCDSpeed(const char *path, uint16_t *kilobytesPerSecond) {
    if (!path || !kilobytesPerSecond) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    int result = ioctl(descriptor, DKIOCCDGETSPEED, kilobytesPerSecond);
    int code = result == 0 ? 0 : errno;
    close(descriptor);
    return code;
}

int CDMSetCDSpeed(const char *path, uint16_t kilobytesPerSecond) {
    if (!path) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    int result = ioctl(descriptor, DKIOCCDSETSPEED, &kilobytesPerSecond);
    int code = result == 0 ? 0 : errno;
    close(descriptor);
    return code;
}

int CDMReadMCN(const char *path, char *output, uint32_t outputLength) {
    if (!path || !output || outputLength < 14) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    dk_cd_read_mcn_t request;
    memset(&request, 0, sizeof(request));
    int result = ioctl(descriptor, DKIOCCDREADMCN, &request);
    int code = result == 0 ? 0 : errno;
    if (code == 0) {
        memcpy(output, request.mcn, 14);
        output[outputLength - 1] = 0;
    }
    close(descriptor);
    return code;
}

int CDMReadISRC(const char *path, uint8_t track, char *output, uint32_t outputLength) {
    if (!path || !output || outputLength < 13) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    dk_cd_read_isrc_t request;
    memset(&request, 0, sizeof(request));
    request.track = track;
    int result = ioctl(descriptor, DKIOCCDREADISRC, &request);
    int code = result == 0 ? 0 : errno;
    if (code == 0) {
        memcpy(output, request.isrc, 13);
        output[outputLength - 1] = 0;
    }
    close(descriptor);
    return code;
}

int CDMReadTOCFormat(const char *path, uint8_t format, uint8_t formatAsTime,
                     uint8_t session, void *buffer, uint16_t *bufferLength) {
    if (!path || !buffer || !bufferLength || *bufferLength == 0) return EINVAL;
    int descriptor = CDMOpen(path);
    if (descriptor < 0) return errno;
    dk_cd_read_toc_t request;
    memset(&request, 0, sizeof(request));
    request.format = format;
    request.formatAsTime = formatAsTime;
    request.address.session = session;
    request.bufferLength = *bufferLength;
    request.buffer = buffer;
    int result = ioctl(descriptor, DKIOCCDREADTOC, &request);
    int code = result == 0 ? 0 : errno;
    *bufferLength = request.bufferLength;
    close(descriptor);
    return code;
}
