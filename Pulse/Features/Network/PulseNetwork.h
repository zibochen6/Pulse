#ifndef PULSE_NETWORK_H
#define PULSE_NETWORK_H
#include <stdbool.h>
#include <stddef.h>

typedef struct PNCurlBatch PNCurlBatch;
PNCurlBatch *pn_create(void);
void pn_destroy(PNCurlBatch *batch);
void pn_cancel(PNCurlBatch *batch);
bool pn_add(PNCurlBatch *batch, int index, const char *url, const char *proxy, bool trace);
typedef struct {
  int index;
  int code;
  long status;
  double seconds;
  const char *body;
  size_t length;
} PNResult;
bool pn_next(PNCurlBatch *batch, PNResult *result);
#endif
