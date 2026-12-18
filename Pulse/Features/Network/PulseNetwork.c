#include "PulseNetwork.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { kSites = 6, kTraceLimit = 4096 };
struct PNCurlBatch {
  CURLM *multi;
  CURL *handles[kSites];
  atomic_bool cancelled;
  char body[kTraceLimit];
  size_t length;
};

static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode initialized;
static void initialize(void) { initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }

PNCurlBatch *pn_create(void) {
  pthread_once(&once, initialize);
  if (initialized != CURLE_OK) return NULL;
  PNCurlBatch *batch = calloc(1, sizeof(*batch));
  if (!batch) return NULL;
  atomic_init(&batch->cancelled, false);
  batch->multi = curl_multi_init();
  if (!batch->multi) {
    free(batch);
    return NULL;
  }
  return batch;
}

// Only wakeup may run concurrently. Swift retains the batch across both calls.
void pn_cancel(PNCurlBatch *batch) {
  atomic_store(&batch->cancelled, true);
  curl_multi_wakeup(batch->multi);
}

void pn_destroy(PNCurlBatch *batch) {
  for (int i = 0; i < kSites; i++) {
    if (!batch->handles[i]) continue;
    curl_multi_remove_handle(batch->multi, batch->handles[i]);
    curl_easy_cleanup(batch->handles[i]);
  }
  curl_multi_cleanup(batch->multi);
  free(batch);
}

static size_t collect(char *ptr, size_t size, size_t count, void *context) {
  PNCurlBatch *batch = context;
  if (!batch) return size * count;
  if (!size || count > (kTraceLimit - batch->length) / size) return 0;
  memcpy(batch->body + batch->length, ptr, size * count);
  batch->length += size * count;
  return size * count;
}

bool pn_add(PNCurlBatch *batch, int index, const char *url, const char *proxy, bool trace) {
  if (index < 0 || index >= kSites || batch->handles[index] || !proxy ||
      !url || strncmp(url, "https://", 8) != 0) return false;
  CURL *easy = curl_easy_init();
  if (!easy) return false;
  // Fail closed if any option fails, especially proxy or NO_PROXY overrides.
#define SET(key, value) if (curl_easy_setopt(easy, key, value) != CURLE_OK) goto failed
  SET(CURLOPT_URL, url);
  SET(CURLOPT_PROXY, proxy);
  SET(CURLOPT_NOPROXY, "");
  SET(CURLOPT_FOLLOWLOCATION, 0L);
  SET(CURLOPT_CONNECTTIMEOUT_MS, 5000L);
  SET(CURLOPT_TIMEOUT_MS, 7000L);
  SET(CURLOPT_NOSIGNAL, 1L);
  SET(CURLOPT_NOBODY, trace ? 0L : 1L);
  SET(CURLOPT_WRITEFUNCTION, collect);
  SET(CURLOPT_WRITEDATA, trace ? batch : NULL);
#undef SET
  if (curl_multi_add_handle(batch->multi, easy) != CURLM_OK) goto failed;
  batch->handles[index] = easy;
  return true;
failed:
  curl_easy_cleanup(easy);
  return false;
}

bool pn_next(PNCurlBatch *batch, PNResult *result) {
  while (!atomic_load(&batch->cancelled)) {
    int running, remaining;
    if (curl_multi_perform(batch->multi, &running) != CURLM_OK) return false;
    CURLMsg *message;
    while ((message = curl_multi_info_read(batch->multi, &remaining))) {
      if (message->msg != CURLMSG_DONE) continue;
      CURL *easy = message->easy_handle;
      for (int i = 0; i < kSites; i++) {
        if (batch->handles[i] != easy) continue;
        *result = (PNResult){.index = i, .code = message->data.result,
                            .body = batch->body, .length = batch->length};
        curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &result->status);
        curl_easy_getinfo(easy, CURLINFO_STARTTRANSFER_TIME, &result->seconds);
        return true;
      }
    }
    // libcurl shortens the wait for its own deadlines and socket activity.
    if (!running || curl_multi_poll(batch->multi, NULL, 0, 7000, NULL) != CURLM_OK) return false;
  }
  return false;
}
