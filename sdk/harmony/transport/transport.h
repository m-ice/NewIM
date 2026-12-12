#ifndef NEWIM_HARMONY_TRANSPORT_H
#define NEWIM_HARMONY_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>

typedef struct newim_harmony_wss newim_harmony_wss;

enum newim_harmony_wss_event_kind {
    NEWIM_WSS_OPENED = 1,
    NEWIM_WSS_SUBSCRIBED = 2,
    NEWIM_WSS_TEXT = 3,
    NEWIM_WSS_CLOSED = 4,
    NEWIM_WSS_FAILED = 5
};

enum newim_harmony_wss_failure {
    NEWIM_WSS_TEMPORARY = 1,
    NEWIM_WSS_UNAUTHORIZED = 2,
    NEWIM_WSS_PROTOCOL = 3
};

typedef struct {
    uint32_t kind;
    uint32_t detail;
    size_t size;
} newim_harmony_wss_event;

/* Status codes follow newim_native_status. The caller owns the buffers and serializes its calls. */
int32_t newim_harmony_wss_open(const uint8_t *origin, size_t origin_len,
                             const uint8_t *bearer, size_t bearer_len,
                             const uint8_t *pem, size_t pem_len,
                             newim_harmony_wss **out);
int32_t newim_harmony_wss_subscribe(newim_harmony_wss *wss, const uint8_t *data, size_t size);
int32_t newim_harmony_wss_next(newim_harmony_wss *wss, newim_harmony_wss_event *event,
                             uint8_t *payload, size_t capacity);
/* Stops active I/O and consumes the native handle. */
int32_t newim_harmony_wss_close(newim_harmony_wss *wss);

#endif
