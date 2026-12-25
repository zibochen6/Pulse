#include "ResourceNative.h"

#include <errno.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

PRHost pr_host(void) {
  PRHost result = {0};
  host_t host = mach_host_self();
  host_cpu_load_info_data_t cpu;
  mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
  if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count) == KERN_SUCCESS) {
    result.busyTicks = (uint64_t)cpu.cpu_ticks[CPU_STATE_USER] + cpu.cpu_ticks[CPU_STATE_SYSTEM]
                     + cpu.cpu_ticks[CPU_STATE_NICE];
    result.totalTicks = result.busyTicks + cpu.cpu_ticks[CPU_STATE_IDLE];
  }

  vm_statistics64_data_t vm;
  count = HOST_VM_INFO64_COUNT;
  if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
    // In-use anonymous, wired and compressed pages, excluding reclaimable cache.
    uint64_t used = (uint64_t)vm.internal_page_count + vm.wire_count + vm.compressor_page_count;
    if (used > vm.purgeable_count) result.memory = (used - vm.purgeable_count) * vm_kernel_page_size;
  }
  mach_port_deallocate(mach_task_self(), host);
  size_t size = sizeof(result.pressure);
  if (sysctlbyname("kern.memorystatus_vm_pressure_level", &result.pressure, &size, NULL, 0) != 0)
    result.pressure = 0;
  return result;
}

static uint64_t launched(const struct kinfo_proc *info) {
  return (uint64_t)info->kp_proc.p_starttime.tv_sec * 1000000 + info->kp_proc.p_starttime.tv_usec;
}

static bool lookup(pid_t pid, struct kinfo_proc *info) {
  int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  size_t bytes = sizeof(*info);
  return pid > 0 && sysctl(mib, 4, info, &bytes, NULL, 0) == 0 && bytes == sizeof(*info)
      && info->kp_proc.p_pid == pid && info->kp_proc.p_stat != SZOMB && launched(info) != 0;
}

static void emit(const struct kinfo_proc *info, double secondsPerTick, void (^visit)(PRProcess)) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  int pid = info->kp_proc.p_pid;
  if (proc_pidpath(pid, path, sizeof(path)) <= 0) path[0] = '\0';
  PRProcess row = {
    .pid = pid, .parent = info->kp_eproc.e_ppid, .uid = info->kp_eproc.e_ucred.cr_uid,
    .start = launched(info), .name = info->kp_proc.p_comm, .path = path
  };
  struct rusage_info_v2 usage = {0};
  if (secondsPerTick > 0 && proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0) {
    row.hasUsage = true;
    row.cpuSeconds = (usage.ri_user_time + usage.ri_system_time) * secondsPerTick;
    row.memory = usage.ri_phys_footprint;
    row.read = usage.ri_diskio_bytesread;
    row.written = usage.ri_diskio_byteswritten;
  }
  visit(row);
}

void pr_enumerate(void (^visit)(PRProcess)) {
  // The BSD table also includes processes whose individual usage counters are protected.
  int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
  size_t bytes = 0;
  if (sysctl(mib, 4, NULL, &bytes, NULL, 0) != 0) return;
  bytes += 64 * sizeof(struct kinfo_proc);
  struct kinfo_proc *items = malloc(bytes);
  if (!items) return;
  if (sysctl(mib, 4, items, &bytes, NULL, 0) == 0) {
    mach_timebase_info_data_t scale;
    double seconds = mach_timebase_info(&scale) == KERN_SUCCESS
      ? ((double)scale.numer / scale.denom) * 1e-9 : 0;
    for (size_t i = 0; i < bytes / sizeof(*items); ++i) {
      if (items[i].kp_proc.p_stat != SZOMB) emit(&items[i], seconds, visit);
    }
  }
  free(items);
}

bool pr_inspect(int32_t pid, void (^visit)(PRProcess)) {
  struct kinfo_proc info;
  if (!lookup(pid, &info)) return false;
  emit(&info, 0, visit);
  return true;
}

bool pr_has_exited(int32_t pid, uint64_t start) {
  if (pid <= 0 || start == 0) return false;
  struct kinfo_proc info;
  size_t bytes = sizeof(info);
  int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  if (sysctl(mib, 4, &info, &bytes, NULL, 0) != 0) return errno == ESRCH;
  if (bytes == 0) return true;
  if (bytes != sizeof(info) || info.kp_proc.p_pid != pid) return false;
  return info.kp_proc.p_stat == SZOMB || (launched(&info) && launched(&info) != start);
}

// Weak-link the instance-bound operation. Never fall back to signalling a bare PID.
extern int proc_signal_with_audittoken(audit_token_t *, int) __attribute__((weak_import));

int pr_signal(int32_t pid, uint64_t start, const char *path, bool force) {
  if (pid <= 1 || pid == getpid() || !*path || !proc_signal_with_audittoken) return EPERM;
  mach_port_t name = MACH_PORT_NULL;
  if (task_name_for_pid(mach_task_self(), pid, &name) != KERN_SUCCESS) return EPERM;
  audit_token_t token;
  mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
  kern_return_t kr = task_info(name, TASK_AUDIT_TOKEN, (task_info_t)&token, &count);
  mach_port_deallocate(mach_task_self(), name);
  if (kr != KERN_SUCCESS || count != TASK_AUDIT_TOKEN_COUNT) return EPERM;

  // Get the kernel token first. If this PID is reused during or after revalidation,
  // the kernel rejects the stale token instead of signalling the replacement.
  struct kinfo_proc info;
  char livePath[PROC_PIDPATHINFO_MAXSIZE];
  if (!lookup(pid, &info) || launched(&info) != start ||
      proc_pidpath_audittoken(&token, livePath, sizeof(livePath)) <= 0 ||
      strcmp(path, livePath) != 0) return ESRCH;
  if (info.kp_eproc.e_ucred.cr_uid != getuid() || info.kp_eproc.e_pcred.p_ruid != getuid()) return EPERM;
  return proc_signal_with_audittoken(&token, force ? SIGKILL : SIGTERM) == 0 ? 0 : errno;
}
