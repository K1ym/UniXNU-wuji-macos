/*
 * WUJI UFS SUPPORT - board externs for wuji_ufs.c (offline bring-up stage).
 * fbcon markers degrade to printf; sc536/debugger gates closed; minimal static
 * log ring for the flush path; owner/APFS-synth hooks are weak ENOTSUP stubs
 * replaced as those stages land (records/m3/STATUS.md).
 */
#include <sys/types.h>
#include <libkern/libkern.h>
#include <sys/errno.h>
#include <string.h>

void wuji_fbcon_mark(const char *s);
void
wuji_fbcon_mark(const char *s)
{
	if (s) {
		printf("wuji: %s", s);
	}
}

volatile int wuji_sc536_trace_active = 0;
volatile unsigned int wuji_debugger_sync_clean = 0;

#include <sys/msgbuf.h>

/* Strong board definition overriding static_if_common.c weak default (command line still wins). */
char PE_builtin_boot_args[] =
    "offline-legacy-register=1 offline-legacy-gop=1 offline-legacy-unit-scale=2 "
    "offline-legacy-pm=1 offline-legacy-validate=1 offline-legacy-transfer=1 "
    "offline-legacy-phase=4 dpu-scanout=2 dpu-vsync-irq=1 dpu-vblank=1 "
    "vsync=120 vsync-fixed=1 ca-triple-buffer=1 fb-gpu=1 fb-bgra=1 fb-half=2 "
    "pagani-gpu-speedbin=1 pagani-gpu-acd=1 pagani-gpu-dcvs-min=222 "
    "pagani-gpu-ddr-floor=3 ci-mps=0 ethernet=1 "
    "vmm-hide=adid,fairplayd,fairplaydeviceidentityd,akd,apsd,identityservicesd,cloudd,rapportd,AppStore,appstoreagent";

#define WUJI_LOG_RING_BYTES 65536U
static uint8_t wuji_log_ring[WUJI_LOG_RING_BYTES];
static volatile uint64_t wuji_log_ring_bytes;
static int wuji_log_msg_cursor;
static int wuji_log_msg_started;
static volatile int wuji_log_pull_busy;

static void
wuji_log_ring_append(const char *src, size_t n)
{
	if (!src || n == 0U) {
		return;
	}
	uint64_t total = wuji_log_ring_bytes;
	if (n >= WUJI_LOG_RING_BYTES) {
		src += (n - WUJI_LOG_RING_BYTES);
		n = WUJI_LOG_RING_BYTES;
		total += (uint64_t)(n);
		size_t pos = (size_t)(total % WUJI_LOG_RING_BYTES);
		size_t tail = WUJI_LOG_RING_BYTES - pos;
		memcpy(wuji_log_ring + pos, src, tail);
		if (pos > 0U) {
			memcpy(wuji_log_ring, src + tail, pos);
		}
		wuji_log_ring_bytes = total;
		return;
	}
	size_t pos = (size_t)(total % WUJI_LOG_RING_BYTES);
	size_t first = WUJI_LOG_RING_BYTES - pos;
	if (first > n) {
		first = n;
	}
	memcpy(wuji_log_ring + pos, src, first);
	if (n > first) {
		memcpy(wuji_log_ring, src + first, n - first);
	}
	wuji_log_ring_bytes = total + n;
}

static void
wuji_log_pull_msgbuf(void)
{
	if (__atomic_exchange_n(&wuji_log_pull_busy, 1, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	struct msgbuf *mb = msgbufp;
	if (mb && mb->msg_magic == MSG_MAGIC && mb->msg_bufc &&
	    mb->msg_size > 0 && mb->msg_size <= MAX_MSG_BSIZE) {
		int sz = mb->msg_size;
		int wr = __atomic_load_n(&mb->msg_bufx, __ATOMIC_ACQUIRE);
		if (wr >= 0 && wr < sz) {
			if (!wuji_log_msg_started) {
				int start = (wr > 49152) ? (wr - 49152) : 0;
				if (wr > start) {
					wuji_log_ring_append(mb->msg_bufc + start, (size_t)(wr - start));
				}
				wuji_log_msg_cursor = wr;
				wuji_log_msg_started = 1;
			} else {
				int rd = wuji_log_msg_cursor;
				if (rd < 0 || rd >= sz) {
					wuji_log_msg_cursor = wr;
				} else if (wr > rd) {
					wuji_log_ring_append(mb->msg_bufc + rd, (size_t)(wr - rd));
					wuji_log_msg_cursor = wr;
				} else if (wr < rd) {
					wuji_log_ring_append(mb->msg_bufc + rd, (size_t)(sz - rd));
					if (wr > 0) {
						wuji_log_ring_append(mb->msg_bufc, (size_t)wr);
					}
					wuji_log_msg_cursor = wr;
				}
			}
		}
	}
	__atomic_store_n(&wuji_log_pull_busy, 0, __ATOMIC_RELEASE);
}

uint64_t wuji_log_bytes(void);
uint64_t
wuji_log_bytes(void)
{
	wuji_log_pull_msgbuf();
	return wuji_log_ring_bytes;
}

uint32_t wuji_log_ring_size(void);
uint32_t
wuji_log_ring_size(void)
{
	return WUJI_LOG_RING_BYTES;
}

void wuji_log_copy(uint64_t offset, void *dst, size_t len);
void
wuji_log_copy(uint64_t offset, void *dst, size_t len)
{
	if (!dst || offset >= WUJI_LOG_RING_BYTES) {
		return;
	}
	if (len > WUJI_LOG_RING_BYTES - (size_t)offset) {
		len = WUJI_LOG_RING_BYTES - (size_t)offset;
	}
	memcpy(dst, wuji_log_ring + offset, len);
}

__attribute__((weak)) void wuji_panic_snapshot_append_to_log(void) {}
/*
 * Real readiness of the libkern crypto bridge that wuji_vr uses.
 * SHA256_Init/Update/Final and SHA384_Init/Update/Final (corecrypto_sha2.c), rsa_make_pub /
 * rsa_verify_pkcs1v15 (corecrypto_rsa.c) all dispatch through g_crypto_funcs,
 * which com.apple.kec.corecrypto installs with register_crypto_functions() when it
 * starts. Every pointer those wrappers dereference must be non-NULL, otherwise the
 * verifier would fault instead of failing closed. Strong definition on purpose
 * (a weak definition becomes a chained-fixups import XnuPrelink rejects).
 */
#include <libkern/crypto/register_crypto.h>
extern crypto_functions_t g_crypto_funcs;

int wuji_owner_crypto_ready(void);
int
wuji_owner_crypto_ready(void)
{
	static int reported;
	const char *missing = NULL;
	crypto_functions_t f = g_crypto_funcs;

	if (f == NULL) {
		missing = "g_crypto_funcs";
	} else if (f->ccdigest_init_fn == NULL || f->ccdigest_update_fn == NULL) {
		missing = "ccdigest_init/update";
	} else if (f->ccsha256_di == NULL) {
		missing = "ccsha256_di";
	} else if (f->ccsha384_di == NULL) {
		missing = "ccsha384_di";
	} else if (f->ccrsa_make_pub_fn == NULL) {
		missing = "ccrsa_make_pub_fn";
	} else if (f->ccrsa_verify_pkcs1v15_fn == NULL) {
		missing = "ccrsa_verify_pkcs1v15_fn";
	}
	if (missing != NULL) {
		if (!reported) {
			reported = 1;
			wuji_fbcon_mark("vr: crypto missing ");
			wuji_fbcon_mark(missing);
			wuji_fbcon_mark("\n");
		}
		return 0;
	}
	if (reported != 2) {
		reported = 2;
		wuji_fbcon_mark("vr: crypto ready (g_crypto_funcs)\n");
	}
	return 1;
}
__attribute__((weak)) int wuji_owner_publish_mounted_boot_manifest(const char *path)
{
	(void)path;
	return ENOTSUP;
}
__attribute__((weak)) int apfs_synth_mkdir(const char *path)
{
	(void)path;
	return ENOTSUP;
}
__attribute__((weak)) int apfs_synth_alias(const char *path, const char *target)
{
	(void)path;
	(void)target;
	return ENOTSUP;
}
