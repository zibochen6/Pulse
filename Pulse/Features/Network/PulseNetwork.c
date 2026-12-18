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

// Only for a local Unix-domain controller. Never inherit an HTTP proxy, follow
// redirects or fall back to a TCP connection if the socket is unavailable.
struct LocalReply { char *data; size_t capacity, used; };
static size_t local_write(char *data, size_t size, size_t count, void *opaque) {
  struct LocalReply *reply = opaque;
  if (!size || count > (reply->capacity - reply->used) / size) return 0;
  memcpy(reply->data + reply->used, data, size * count);
  reply->used += size * count;
  return size * count;
}

long pn_local_request(const char *socket, const char *path, const char *method,
                      const char *payload, char *response, size_t capacity, size_t *length) {
  pthread_once(&once, initialize);
  if (initialized != CURLE_OK) return 0;
  CURL *handle = curl_easy_init();
  if (!handle) return 0;
  long status = 0;
  struct LocalReply reply = { response, capacity, 0 };
  struct curl_slist *headers = curl_slist_append(NULL, "Content-Type: application/json");
#define SET(key, value) if (curl_easy_setopt(handle, key, value) != CURLE_OK) goto done
  SET(CURLOPT_UNIX_SOCKET_PATH, socket);
  SET(CURLOPT_PROXY, "");
  SET(CURLOPT_URL, "http://localhost/");
  SET(CURLOPT_REQUEST_TARGET, path);
  SET(CURLOPT_NOSIGNAL, 1L);
  SET(CURLOPT_TIMEOUT_MS, 5500L);
  SET(CURLOPT_CONNECTTIMEOUT_MS, 500L);
  SET(CURLOPT_WRITEFUNCTION, local_write);
  SET(CURLOPT_WRITEDATA, &reply);
  if (payload && *payload) {
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_POSTFIELDS, payload);
  }
  SET(CURLOPT_CUSTOMREQUEST, method);
  if (curl_easy_perform(handle) == CURLE_OK)
    curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &status);
done:
#undef SET
  *length = reply.used;
  curl_slist_free_all(headers);
  curl_easy_cleanup(handle);
  return status;
}
