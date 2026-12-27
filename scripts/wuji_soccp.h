/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* SM8850 (TB324ZC / qcom,canoe) SOCCP SMEM/SMP2P/GLINK transport for PMIC_RTR_SOCCP_APPS. */
#ifndef WUJI_SOCCP_H
#define WUJI_SOCCP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WUJI_SOCCP_MAX_MESSAGE 512U

typedef struct WujiSoccpChannel WujiSoccpChannel;

typedef struct WujiSoccpClient {
	void (*state)(void *ctx, int up);
	void (*receive)(void *ctx, const uint8_t *data, uint32_t length);
} WujiSoccpClient;

/* mode: 0=off, 1=survey-only, 2=attach to bootloader-started SOCCP (default). */
void wuji_soccp_probe(unsigned mode);
WujiSoccpChannel *wuji_soccp_channel(const char *name, uint32_t intent_size,
                                     uint32_t intent_count, int initiator,
                                     const WujiSoccpClient *client, void *ctx);
int wuji_soccp_send(WujiSoccpChannel *c, const void *data, uint32_t length);
size_t wuji_soccp_format_diag(char *buf, size_t cap);

#ifdef __cplusplus
}
#endif
#endif /* WUJI_SOCCP_H */
