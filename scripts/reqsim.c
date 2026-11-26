// reqsim：模拟一个在线服务，测请求延迟。
// 请求按泊松过程到达（固定随机种子），每个请求消耗 work_us 微秒的 CPU 时间，由 workers 个线程处理。
// 延迟 = 完成时刻 - 计划到达时刻（避免"协调遗漏"：生成线程自己被卡住也算进延迟）。
// 用法：reqsim <workers> <每秒请求数> <每请求CPU微秒> <秒数>
// 编译：gcc -O2 -static -pthread -o reqsim reqsim.c -lm
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static long long now_ns(clockid_t c) {
  struct timespec t; clock_gettime(c, &t);
  return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static long long *q; static int qcap, qh, qt, done;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static double *lat; static int nlat; static long work_ns;

static void *worker(void *a) {
  (void)a;
  for (;;) {
    pthread_mutex_lock(&mu);
    while (qh == qt && !done) pthread_cond_wait(&cv, &mu);
    if (qh == qt && done) { pthread_mutex_unlock(&mu); return NULL; }
    long long arr = q[qh++ % qcap];
    pthread_mutex_unlock(&mu);
    long long c0 = now_ns(CLOCK_THREAD_CPUTIME_ID);
    volatile double x = 1.0;
    while (now_ns(CLOCK_THREAD_CPUTIME_ID) - c0 < work_ns)
      for (int i = 0; i < 200; i++) x = x * 1.0000001 + 0.0000001;
    double ms = (now_ns(CLOCK_MONOTONIC) - arr) / 1e6;
    pthread_mutex_lock(&mu); lat[nlat++] = ms; pthread_mutex_unlock(&mu);
  }
}

static int cmp(const void *a, const void *b) {
  double d = *(const double *)a - *(const double *)b; return (d > 0) - (d < 0);
}

static void cpustat(long long *p, long long *t, long long *us) {
  FILE *f = fopen("/sys/fs/cgroup/cpu.stat", "r"); char k[64]; long long v;
  *p = *t = *us = -1; if (!f) return;
  while (fscanf(f, "%63s %lld", k, &v) == 2) {
    if (!strcmp(k, "nr_periods")) *p = v;
    else if (!strcmp(k, "nr_throttled")) *t = v;
    else if (!strcmp(k, "throttled_usec")) *us = v;
  }
  fclose(f);
}

int main(int argc, char **argv) {
  if (argc < 5) { fprintf(stderr, "usage: reqsim workers rate work_us seconds\n"); return 1; }
  int W = atoi(argv[1]); double rate = atof(argv[2]); work_ns = atol(argv[3]) * 1000L; double secs = atof(argv[4]);
  int n = (int)(rate * secs);
  qcap = n + 16; q = calloc(qcap, sizeof *q); lat = calloc(qcap, sizeof *lat);

  cpu_set_t s; sched_getaffinity(0, sizeof s, &s);
  char cmax[64] = "n/a"; FILE *f = fopen("/sys/fs/cgroup/cpu.max", "r");
  if (f) { if (fgets(cmax, sizeof cmax, f)) cmax[strcspn(cmax, "\n")] = 0; fclose(f); }
  printf("nproc(online)=%ld  affinity_cpus=%d  cgroup cpu.max=\"%s\"\n",
         sysconf(_SC_NPROCESSORS_ONLN), CPU_COUNT(&s), cmax);
  printf("workers=%d rate=%.0f/s work=%ldus seconds=%.0f  => offered load %.2f CPU\n",
         W, rate, work_ns / 1000, secs, rate * work_ns / 1e9);

  long long p0, t0, u0; cpustat(&p0, &t0, &u0);
  pthread_t th[256]; for (int i = 0; i < W; i++) pthread_create(&th[i], NULL, worker, NULL);
  srand48(42);
  long long t = now_ns(CLOCK_MONOTONIC) + 100000000LL;
  for (int i = 0; i < n; i++) {
    t += (long long)(-log(1.0 - drand48()) / rate * 1e9);
    struct timespec ts = { t / 1000000000LL, t % 1000000000LL };
    clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &ts, NULL);
    pthread_mutex_lock(&mu); q[qt++ % qcap] = t; pthread_cond_signal(&cv); pthread_mutex_unlock(&mu);
  }
  pthread_mutex_lock(&mu); done = 1; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu);
  for (int i = 0; i < W; i++) pthread_join(th[i], NULL);
  long long p1, t1, u1; cpustat(&p1, &t1, &u1);

  qsort(lat, nlat, sizeof *lat, cmp);
  #define P(x) lat[(int)((nlat - 1) * (x))]
  printf("requests=%d  p50=%.2fms  p90=%.2fms  p99=%.2fms  p99.9=%.2fms  max=%.2fms\n",
         nlat, P(0.5), P(0.9), P(0.99), P(0.999), lat[nlat - 1]);
  if (p0 >= 0)
    printf("cgroup cpu.stat delta: nr_periods=%lld nr_throttled=%lld throttled=%.1fms\n",
           p1 - p0, t1 - t0, (u1 - u0) / 1000.0);
  return 0;
}
