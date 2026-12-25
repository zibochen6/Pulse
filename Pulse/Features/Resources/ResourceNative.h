#ifndef PULSE_RESOURCE_NATIVE_H
#define PULSE_RESOURCE_NATIVE_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
  uint64_t busyTicks, totalTicks, memory;
  int pressure;
} PRHost;

typedef struct {
  int32_t pid, parent;
  uint32_t uid;
  uint64_t start;
  const char * _Nonnull name;
  const char * _Nonnull path;
  bool hasUsage;
  double cpuSeconds;
  uint64_t memory, read, written;
} PRProcess;

PRHost pr_host(void);
void pr_enumerate(void (^ _Nonnull __attribute__((noescape)) visit)(PRProcess));
bool pr_inspect(int32_t pid, void (^ _Nonnull __attribute__((noescape)) visit)(PRProcess));
bool pr_has_exited(int32_t pid, uint64_t start);
int pr_signal(int32_t pid, uint64_t start, const char * _Nonnull path, bool force);

#endif
